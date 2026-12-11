use std::collections::{BTreeSet, HashMap, HashSet};
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::thread::{self, JoinHandle};

use agent_core::actions::CommandLine;

use agent_core::activity::{Activity, AgentId, Hold, Standing, TaskId, TranscriptRef};
use agent_core::config::Sources;
use agent_core::discover;
use agent_core::model::{Removable, Running, Snapshot, Startable};
use agent_core::names::{AgentName, BranchName, Prompt, PullRequest, SessionName};
use agent_core::ops::{
    self, Approved, Backend, Fleet, Launch, RemovalPlan, Removed, Restart, RestartApproval,
};
use agent_core::paths::RepoRoot;
use agent_core::ports::{
    ActivityDetail, BranchPullRequest, ClientId, CommandOutput, Extent, FileDiff, HarnessId, Hint,
    HostError, Log, Observation, Place, Probe, PullRequestHead, Rendering, TranscriptStamp, Window,
};
use crossterm::event::{KeyEvent, MouseEvent};

use crate::cause::Cause;
use crate::document::{Doc, Key, assemble};
use crate::model::{
    CheckoutNaming, Company, Finish, Found, Inspected, Launchable, Look, Need, PromptEdit,
    RepoChoice, Ticket,
};
use crate::switcher::{PullAsk, Unavailable};

/// How much of a failed action's stderr is read for its last line.
const STDERR_TAIL: u64 = 64 * 1024;

/// Threads reading git facts, so a slow repo holds up only its own agents.
const INSPECTORS: usize = 2;

/// Threads reading subagent transcripts.
const SUBAGENT_READERS: NonZeroUsize = NonZeroUsize::MIN;

/// Threads checking transcripts for interrupts.
const PROBERS: NonZeroUsize = NonZeroUsize::MIN.saturating_add(1);

/// Threads reading diffs and branch logs.
const DOCUMENT_READERS: usize = 2;

/// How often the refresh thread checks what agents reported through hooks.
const ACTIVITY_POLL: std::time::Duration = std::time::Duration::from_millis(500);

pub enum Msg {
    Key(KeyEvent),
    Mouse(MouseEvent),
    Paste(String),
    Resize,
    Snapshot(Result<(Snapshot, Vec<String>), Cause>),
    Launched {
        ticket: Ticket,
        result: Result<Launch, Cause>,
    },
    /// The text of a session's terminal, as `Job::ReadScrollback` asked.
    ScrollbackRead(ScrollbackRead),
    /// A session can be observed at this size, or why it can't.
    Observed {
        ticket: Ticket,
        result: Result<Observation, Cause>,
    },
    RemovalPlanned {
        ticket: Ticket,
        result: Result<RemovalPlan, Cause>,
    },
    RestartPlanned {
        ticket: Ticket,
        result: Result<RestartApproval, Cause>,
    },
    FleetPlanned {
        ticket: Ticket,
        result: Result<Fleet, Cause>,
    },
    /// The restart thread finished with `name`. It sends a snapshot first, so
    /// the one this arrives behind already shows the session it started.
    Restarted {
        name: SessionName,
        finish: Finish,
    },
    Done(Result<Outcome, Cause>),
    /// The message sent under `ticket` was typed into `to`, or wasn't.
    Sent {
        to: SessionName,
        ticket: Ticket,
        result: Result<(), SendError>,
    },
    /// `to` was asked to attach the clipboard's image, and did or didn't.
    ImagePasted {
        to: SessionName,
        result: Result<(), ImageError>,
    },
    /// The windows besides this TUI's showing each session that has any,
    /// for the look `ticket` asked for, or why that couldn't be told.
    Elsewhere {
        ticket: Ticket,
        found: Sightings,
    },
    /// GitHub said which branch the pull request the lookup `ticket` asked
    /// about is from, or why it couldn't.
    PullRequestBranch {
        ticket: Ticket,
        result: Result<PullRequestHead, Cause>,
    },
    /// The pull requests of the agents' branches in the repo at `repo`, or
    /// why they couldn't be asked for.
    PullRequests {
        repo: RepoRoot,
        result: Result<Vec<BranchPullRequest>, Unavailable>,
    },
    /// The harness's model named the prompt as of `edit` (or couldn't).
    NameSuggested {
        edit: PromptEdit,
        name: Option<AgentName>,
    },
    /// Other windows showing `name` were closed, or couldn't be.
    ClosedElsewhere {
        name: SessionName,
        closed: Result<usize, Cause>,
    },
    /// What is at `path`.
    DirChecked {
        path: PathBuf,
        found: Found,
    },
    /// The terminal gained or lost focus.
    Focus(crate::model::TerminalFocus),
    /// What every agent's harness last reported, when it changed.
    Activities(HashMap<SessionName, Activity>),
    /// The repos under `[repos] dirs` and what couldn't be read there, when
    /// either changed.
    Catalogue {
        repos: Vec<RepoRoot>,
        warnings: Vec<String>,
    },
    /// Git facts about an agent's worktree.
    Inspected {
        name: SessionName,
        read: Result<Inspected, Cause>,
    },
    /// A document, read for `key`.
    Document {
        key: Key,
        result: Result<Doc, Cause>,
    },
    /// What a subagent was told and has done, or `None` when its harness
    /// has no record of it yet.
    Subagent {
        name: SessionName,
        id: AgentId,
        detail: Result<Option<Log>, Cause>,
    },
    /// An agent's current activity, or `None` when its harness has no record of
    /// one.
    Activity {
        name: SessionName,
        detail: Result<Option<ActivityDetail>, Cause>,
    },
    /// What a background command of an agent has printed, read for the request
    /// `ticket` made.
    CommandOutput(OutputRead),
    /// What reading an agent's transcript found, for the activity `standing`
    /// proves. What moved the activity is already recorded.
    Probed {
        name: SessionName,
        standing: Standing,
        result: Result<Probe, Cause>,
    },
}

/// A request for the end of a background command's output.
pub struct OutputRequest {
    pub name: SessionName,
    pub id: TaskId,
    pub ticket: Ticket,
    pub workdir: PathBuf,
    /// Where its agent's hooks last said the transcript is.
    pub at: Option<TranscriptRef>,
}

/// The answer to the [`OutputRequest`] made under `ticket`.
pub struct OutputRead {
    pub name: SessionName,
    pub id: TaskId,
    pub ticket: Ticket,
    pub result: Result<CommandOutput, Cause>,
}

pub enum Outcome {
    Killed(SessionName),
    Removed {
        name: SessionName,
        warnings: Vec<String>,
    },
    Pinned(SessionName),
    Unpinned(SessionName),
    /// A repo was asked into the list.
    Listed(ops::Listed),
    /// A configured action's process started.
    Started(String),
    /// It exited successfully.
    Finished(String),
}

/// Why a message wasn't typed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SendError {
    /// The store says typing would reach a menu or a session that isn't
    /// ready.
    Held(Hold),
    Failed(Cause),
}

/// Why an image wasn't pasted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImageError {
    /// The store says typing would reach a menu or a session that isn't
    /// ready.
    Held(Hold),
    /// The agent's harness has no key for pasting an image.
    NoKey,
    Failed(Cause),
}

pub enum Job {
    /// Type a message into an agent and submit it, if the store still says
    /// nothing holds it.
    Reply {
        to: SessionName,
        prompt: Prompt,
        ticket: Ticket,
    },
    /// Have an agent attach the clipboard's image, if the store still says
    /// nothing holds it. Runs in order with [`Job::Reply`], so the image's
    /// key is written before a message queued after it.
    PasteImage {
        to: SessionName,
    },
    /// Resurrect an exited session the host replays, marking the launch first.
    Resurrect {
        name: SessionName,
        ticket: Ticket,
    },
    Start {
        at: Startable,
        harness: HarnessId,
        ticket: Ticket,
    },
    /// What the new-agent form decided, carried out as decided.
    Launch {
        launch: Launchable,
        harness: HarnessId,
        ticket: Ticket,
    },
    /// Find the size to observe `name` at.
    Observe {
        name: SessionName,
        ticket: Ticket,
    },
    /// Read everything a session's terminal shows and has scrolled off, as
    /// plain text.
    ReadScrollback {
        name: SessionName,
        root: PathBuf,
        ticket: Ticket,
    },
    Kill(Running),
    PlanRemoval {
        target: Removable,
        ticket: Ticket,
    },
    Remove(Approved),
    PlanRestart {
        at: Startable,
        ticket: Ticket,
    },
    PlanRestarts {
        ticket: Ticket,
    },
    Pin(SessionName),
    Unpin(SessionName),
    /// List the repo holding this directory.
    ListRepo(PathBuf),
    /// Remember the selection for the next start.
    Select(SessionName),
    /// Record that a one-time hint was shown.
    MarkHint(Hint),
    /// Look at the filesystem for a typed repo path.
    CheckDir(PathBuf),
    /// Close the other windows showing `name`, which moves it here.
    CloseElsewhere {
        name: SessionName,
        own: Option<ClientId>,
    },
    /// The user saw an agent's finished activity.
    Acknowledge(SessionName),
    /// Start a configured action's process. A failure is reported when it exits.
    Run {
        label: String,
        launch: CommandLine,
    },
}

impl Job {
    /// Whether the snapshot should be refreshed after this job.
    fn mutates(&self) -> bool {
        match self {
            Self::Start { .. }
            | Self::Resurrect { .. }
            | Self::Launch { .. }
            | Self::Kill(_)
            | Self::Remove(_)
            | Self::Pin(_)
            | Self::Unpin(_)
            | Self::ListRepo(_) => true,
            Self::PlanRemoval { .. }
            | Self::PlanRestart { .. }
            | Self::PlanRestarts { .. }
            | Self::Select(_)
            | Self::MarkHint(_)
            | Self::CheckDir(_)
            | Self::CloseElsewhere { .. }
            | Self::Observe { .. }
            | Self::ReadScrollback { .. }
            | Self::Acknowledge(_)
            | Self::Reply { .. }
            | Self::PasteImage { .. }
            | Self::Run { .. } => false,
        }
    }
}

/// What `Job::ReadScrollback` found, with what the editor needs to open it.
pub struct ScrollbackRead {
    pub ticket: Ticket,
    pub name: SessionName,
    pub root: PathBuf,
    pub result: Result<String, Cause>,
}

fn read_scrollback(
    svc: agent_core::ops::Services<'_>,
    name: SessionName,
    root: PathBuf,
    ticket: Ticket,
) -> Msg {
    let result = svc
        .host
        .screen(&name, Extent::Scrollback, Rendering::Plain)
        .map_err(|e| Cause::of(&e));
    Msg::ScrollbackRead(ScrollbackRead {
        ticket,
        name,
        root,
        result,
    })
}

pub struct Workers {
    pub jobs: Sender<Job>,
    /// Restarts run one at a time, in the order sent, on a thread of their
    /// own because stopping a harness can take seconds.
    pub restarts: Sender<Restart>,
    stopping: Arc<AtomicBool>,
    restarter: Option<JoinHandle<()>>,
    inspector: Arc<Inspector>,
    subagents: Arc<SubagentReader>,
    activities: Arc<ActivityReader>,
    outputs: Arc<OutputReader>,
    probers: Arc<Prober>,
    documents: Arc<DocumentReader>,
    namer: Arc<Namer>,
    heads: Arc<HeadLookups>,
    pulls: Arc<PullLists>,
    lookouts: Lookouts,
    pub refresh: Sender<()>,
    worker: Option<JoinHandle<()>>,
}

impl Workers {
    /// Asks for git facts about an agent's worktree.
    /// `events` is how many the agent has reported, which the answer carries.
    pub fn inspect(&self, name: SessionName, worktree: PathBuf, events: Option<u64>) {
        self.inspector.request(name, (worktree, events));
    }

    /// Asks for a document about the agent's `worktree`.
    /// `reuse` holds diffs already read, for a folder's to take.
    pub fn read_document(&self, key: Key, worktree: PathBuf, reuse: Vec<(PathBuf, FileDiff)>) {
        let at = key.slot().1;
        self.documents
            .request((key.name().clone(), at), (worktree, key, reuse));
    }

    /// Asks for what subagent `id` of an agent working in `workdir` has done.
    pub fn read_subagent(&self, name: SessionName, id: AgentId, workdir: PathBuf) {
        self.subagents.request((name, id), workdir);
    }

    /// Asks for what the agent working in `workdir` has done this activity, from
    /// the transcript its hooks named.
    pub fn read_activity(&self, name: SessionName, workdir: PathBuf, at: Option<TranscriptRef>) {
        self.activities.request(name, (workdir, at));
    }

    /// Asks what background command `id` of the agent working in `workdir` has
    /// printed. A request for it still waiting is replaced and never answered.
    pub fn read_command_output(&self, request: OutputRequest) {
        let OutputRequest {
            name,
            id,
            ticket,
            workdir,
            at,
        } = request;
        self.outputs.request((name, id), (workdir, at, ticket));
    }

    /// Asks what the transcript at `at` says of the activity `standing` proves,
    /// and records it if it moved. Nothing is read while `seen` still
    /// describes the file.
    pub fn probe(
        &self,
        name: SessionName,
        at: TranscriptRef,
        standing: Standing,
        seen: Option<TranscriptStamp>,
    ) {
        self.probers.request(name, Probing { at, standing, seen });
    }

    /// Asks which windows besides this TUI's show any session, on threads of
    /// their own so no slow job delays the answer. A decision's ask has a thread
    /// to itself, so a refresh scan still running can't make it late. Only
    /// the latest ask of each kind is answered.
    pub fn look_elsewhere(&self, look: Look) {
        self.lookouts.request(look);
    }

    /// Asks the harness's model to name `prompt`. A request still waiting
    /// when a newer one comes is dropped, so only the latest is answered.
    pub fn suggest_name(&self, prompt: Prompt, harness: HarnessId, edit: PromptEdit) {
        self.namer.request((), (prompt, harness, edit));
    }

    /// Asks GitHub which branch `pr` is from. Only the latest waiting
    /// lookup is answered.
    pub fn look_up_branch(&self, pr: PullRequest, ticket: Ticket) {
        self.heads.request((), (pr, ticket));
    }

    /// Asks the forge for the pull requests of the agents' branches in a
    /// repo.
    pub fn list_pull_requests(&self, ask: PullAsk) {
        self.pulls.request(ask.repo, ask.branches);
    }
}

impl Drop for Workers {
    /// Stops taking jobs and waits for the one in flight, however the TUI
    /// exits, so quitting can't interrupt a removal halfway. Restarts still
    /// waiting are dropped, and the one in flight finishes.
    fn drop(&mut self) {
        self.stopping.store(true, Ordering::SeqCst);
        let (closed, _) = mpsc::channel();
        drop(std::mem::replace(&mut self.jobs, closed));
        let (closed, _) = mpsc::channel();
        drop(std::mem::replace(&mut self.restarts, closed));
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        if let Some(restarter) = self.restarter.take() {
            let _ = restarter.join();
        }
    }
}

/// Requests keyed by `K`, served by several threads, one request per key at
/// a time. A request for a key already being served waits its turn, and one
/// waiting is replaced by a newer one, so the answer reflects the latest.
struct Queue<K, V> {
    queue: Mutex<Requests<K, V>>,
    ready: Condvar,
}

struct Requests<K, V> {
    waiting: Vec<(K, V)>,
    serving: HashSet<K>,
}

impl<K: Clone + Eq + std::hash::Hash, V> Queue<K, V> {
    fn new() -> Self {
        Self {
            queue: Mutex::new(Requests {
                waiting: Vec::new(),
                serving: HashSet::new(),
            }),
            ready: Condvar::new(),
        }
    }

    /// A request still waiting for `key` is replaced and never answered.
    /// `Documents` relies on it: its answer to the newer request drops the
    /// older ones for the same slot from `requested`, which would
    /// otherwise wait forever.
    fn request(&self, key: K, value: V) {
        let mut queue = self.queue.lock().unwrap_or_else(PoisonError::into_inner);
        match queue.waiting.iter_mut().find(|(k, _)| *k == key) {
            Some(waiting) => waiting.1 = value,
            None => queue.waiting.push((key, value)),
        }
        self.ready.notify_one();
    }

    /// The oldest request for a key that isn't being served.
    fn next(&self) -> (K, V) {
        let mut queue = self.queue.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            let free = queue
                .waiting
                .iter()
                .position(|(key, _)| !queue.serving.contains(key));
            if let Some(at) = free {
                let (key, value) = queue.waiting.remove(at);
                queue.serving.insert(key.clone());
                return (key, value);
            }
            queue = self
                .ready
                .wait(queue)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }

    fn done(&self, key: &K) {
        self.queue
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .serving
            .remove(key);
        self.ready.notify_all();
    }
}

/// Reads git facts on [`INSPECTORS`] threads.
type Inspector = Queue<SessionName, (PathBuf, Option<u64>)>;

fn spawn_inspectors(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<Inspector> {
    let inspector = Arc::new(Inspector::new());
    for _ in 0..INSPECTORS {
        let inspector = Arc::clone(&inspector);
        let backend = Arc::clone(backend);
        let msgs = msgs.clone();
        thread::spawn(move || {
            loop {
                let (name, (worktree, asked_events)) = inspector.next();
                let read = backend
                    .vcs
                    .facts(&worktree)
                    .map(|facts| Inspected {
                        facts,
                        real_root: std::fs::canonicalize(&worktree).ok(),
                        asked_events,
                    })
                    .map_err(|e| Cause::of(&e));
                inspector.done(&name);
                if msgs.send(Msg::Inspected { name, read }).is_err() {
                    return;
                }
            }
        });
    }
    inspector
}

/// Reads documents (diffs and branch logs) on [`DOCUMENT_READERS`] threads,
/// one per agent and file at a time.
type DocumentReader =
    Queue<(SessionName, Option<PathBuf>), (PathBuf, Key, Vec<(PathBuf, FileDiff)>)>;

fn spawn_document_readers(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<DocumentReader> {
    let reader = Arc::new(DocumentReader::new());
    for _ in 0..DOCUMENT_READERS {
        let reader = Arc::clone(&reader);
        let backend = Arc::clone(backend);
        let msgs = msgs.clone();
        thread::spawn(move || {
            loop {
                let (at, (worktree, key, reuse)) = reader.next();
                let result = match &key {
                    Key::Diff(diff) => backend
                        .vcs
                        .file_diff(&worktree, &diff.change, diff.base)
                        .map(Doc::Diff),
                    Key::Branch(_) => backend.vcs.branch_log(&worktree).map(Doc::Branch),
                    Key::Commit(commit) => {
                        backend
                            .vcs
                            .commit_diff(&worktree, &commit.sha)
                            .map(|files| {
                                let changes: Vec<_> =
                                    files.iter().map(|(c, _)| c.clone()).collect();
                                let diffs = files.into_iter().map(|(c, d)| (c.path, d)).collect();
                                Doc::Folder(assemble(&changes, diffs, |_| {
                                    Err(Cause::message("not read".into()))
                                }))
                            })
                    }
                    Key::Folder(folder) => Ok(Doc::Folder(assemble(&folder.files, reuse, |c| {
                        backend
                            .vcs
                            .file_diff(&worktree, c, folder.base)
                            .map_err(|e| Cause::of(&e))
                    }))),
                }
                .map_err(|e| Cause::of(&e));
                reader.done(&at);
                if msgs.send(Msg::Document { key, result }).is_err() {
                    return;
                }
            }
        });
    }
    reader
}

/// Reads subagent transcripts.
type SubagentReader = Queue<(SessionName, AgentId), PathBuf>;

/// Reads agents' current activities.
type ActivityReader = Queue<SessionName, (PathBuf, Option<TranscriptRef>)>;

/// Serves a queue of reads on `threads` threads. `read` does one and says
/// what came back. The answer goes out before the key is free again, so a
/// newer read of the same key can't be answered first and then overwritten
/// by this one.
fn spawn_readers<K, V>(
    backend: &Arc<Backend>,
    msgs: &Sender<Msg>,
    threads: NonZeroUsize,
    read: fn(&Backend, &K, V) -> Vec<Msg>,
) -> Arc<Queue<K, V>>
where
    K: Clone + Eq + std::hash::Hash + Send + 'static,
    V: Send + 'static,
{
    let reader = Arc::new(Queue::<K, V>::new());
    for _ in 0..threads.get() {
        let reader = Arc::clone(&reader);
        let backend = Arc::clone(backend);
        let msgs = msgs.clone();
        thread::spawn(move || {
            loop {
                let (key, value) = reader.next();
                let alive = read(&backend, &key, value)
                    .into_iter()
                    .all(|msg| msgs.send(msg).is_ok());
                reader.done(&key);
                if !alive {
                    return;
                }
            }
        });
    }
    reader
}

fn spawn_subagent_readers(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<SubagentReader> {
    spawn_readers(
        backend,
        msgs,
        SUBAGENT_READERS,
        |backend, (name, id), workdir| {
            vec![Msg::Subagent {
                name: name.clone(),
                id: id.clone(),
                detail: ops::harness_for(backend.services(), name)
                    .and_then(|harness| Ok(harness.subagent(&workdir, id)?))
                    .map_err(|e| Cause::of(&e)),
            }]
        },
    )
}

/// Reads what the transcripts and the files they name say.
fn spawn_transcript_readers(
    backend: &Arc<Backend>,
    msgs: &Sender<Msg>,
) -> (Arc<ActivityReader>, Arc<OutputReader>) {
    (
        spawn_activity_readers(backend, msgs),
        spawn_output_readers(backend, msgs),
    )
}

fn spawn_activity_readers(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<ActivityReader> {
    spawn_readers(
        backend,
        msgs,
        SUBAGENT_READERS,
        |backend, name, (workdir, at)| {
            vec![Msg::Activity {
                name: name.clone(),
                detail: ops::harness_for(backend.services(), name)
                    .and_then(|harness| Ok(harness.activity_detail(&workdir, at.as_ref())?))
                    .map_err(|e| Cause::of(&e)),
            }]
        },
    )
}

/// Reads what background commands have printed.
type OutputReader = Queue<(SessionName, TaskId), (PathBuf, Option<TranscriptRef>, Ticket)>;

fn spawn_output_readers(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<OutputReader> {
    spawn_readers(
        backend,
        msgs,
        SUBAGENT_READERS,
        |backend, (name, id), (workdir, at, ticket)| {
            vec![Msg::CommandOutput(OutputRead {
                name: name.clone(),
                id: id.clone(),
                ticket,
                result: ops::harness_for(backend.services(), name)
                    .and_then(|harness| Ok(harness.command_output(&workdir, at.as_ref(), id)?))
                    .map_err(|e| Cause::of(&e)),
            })]
        },
    )
}

struct Probing {
    at: TranscriptRef,
    standing: Standing,
    seen: Option<TranscriptStamp>,
}

type Prober = Queue<SessionName, Probing>;

/// Reads a transcript for what `probing` asks. An answer that moved the
/// activity is followed by every agent's activity as the store now has it,
/// so the change shows without waiting for the next poll.
fn probe(backend: &Backend, name: &SessionName, probing: &Probing) -> Vec<Msg> {
    let result = ops::probe_interrupt(
        backend.services(),
        name,
        &probing.at,
        probing.standing,
        probing.seen.as_ref(),
    );
    let moved = matches!(result, Ok((_, Some(_))));
    let mut msgs = vec![Msg::Probed {
        name: name.clone(),
        standing: probing.standing,
        result: result.map(|(probe, _)| probe).map_err(|e| Cause::of(&e)),
    }];
    if moved {
        match backend.store.activities() {
            Ok(activities) => msgs.push(Msg::Activities(activities)),
            Err(e) => msgs.push(Msg::Done(Err(Cause::of(&e)))),
        }
    }
    msgs
}

/// Asks the model to name prompts on one thread, one at a time. A model
/// call takes seconds, so the form's typing pauses must not each start one.
type Namer = Queue<(), (Prompt, HarnessId, PromptEdit)>;

fn spawn_namer(
    ask: impl Fn(&Prompt, &HarnessId) -> Option<AgentName> + Send + 'static,
    msgs: &Sender<Msg>,
) -> Arc<Namer> {
    spawn_one_at_a_time(
        move |(prompt, harness, edit)| Msg::NameSuggested {
            edit,
            name: ask(&prompt, &harness),
        },
        msgs,
    )
}

/// Asks GitHub for pull requests' branches on one thread, one at a time.
type HeadLookups = Queue<(), (PullRequest, Ticket)>;

fn spawn_head_lookups(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<HeadLookups> {
    let backend = Arc::clone(backend);
    spawn_one_at_a_time(
        move |(pr, ticket)| Msg::PullRequestBranch {
            ticket,
            result: backend
                .forge
                .pull_request_head(&pr)
                .map_err(|e| Cause::of(&e)),
        },
        msgs,
    )
}

/// Asks for the pull requests of repos' agent branches, one thread per slow
/// repo at most.
type PullLists = Queue<RepoRoot, BTreeSet<BranchName>>;

/// Threads listing pull requests.
const PULL_LISTERS: NonZeroUsize = NonZeroUsize::MIN.saturating_add(1);

fn spawn_pull_listers(backend: &Arc<Backend>, msgs: &Sender<Msg>) -> Arc<PullLists> {
    spawn_readers(backend, msgs, PULL_LISTERS, |backend, root, branches| {
        vec![Msg::PullRequests {
            repo: root.clone(),
            result: ops::branch_pull_requests(backend.services(), root, &branches).map_err(|e| {
                Unavailable {
                    kind: e.kind,
                    cause: Cause::of(&e),
                }
            }),
        }]
    })
}

/// Answers requests on one thread of its own. A request still waiting when
/// a newer one comes is dropped, so only the latest is answered.
fn spawn_one_at_a_time<V: Send + 'static>(
    answer: impl Fn(V) -> Msg + Send + 'static,
    msgs: &Sender<Msg>,
) -> Arc<Queue<(), V>> {
    let queue = Arc::new(Queue::new());
    let serving = Arc::clone(&queue);
    let msgs = msgs.clone();
    thread::spawn(move || {
        loop {
            let ((), request) = serving.next();
            let msg = answer(request);
            serving.done(&());
            if msgs.send(msg).is_err() {
                return;
            }
        }
    });
    queue
}

type Lookout = Queue<(), Look>;

/// What a scan for windows found, by session, or why it couldn't.
type Sightings = Result<HashMap<SessionName, Company>, Cause>;
type Scan = Arc<dyn Fn(Option<ClientId>) -> Sightings + Send + Sync>;

/// Looks for other windows on a thread each for the refresh's looks and for
/// the ones a decision waits on, the newest ask replacing
/// a waiting one.
struct Lookouts {
    refresh: Arc<Lookout>,
    decision: Arc<Lookout>,
}

impl Lookouts {
    fn request(&self, look: Look) {
        let queue = match look.need {
            Need::Refresh => &self.refresh,
            Need::Decision => &self.decision,
        };
        queue.request((), look);
    }
}

/// The company of every session with a window, from the host's windows.
fn companies(windows: Vec<Window>) -> HashMap<SessionName, Company> {
    let mut places: HashMap<SessionName, Vec<Place>> = HashMap::new();
    for window in windows {
        places.entry(window.session).or_default().push(window.place);
    }
    places
        .into_iter()
        .map(|(name, mut places)| {
            places.sort();
            (name, Company::of(places))
        })
        .collect()
}

fn host_scan(backend: &Arc<Backend>) -> Scan {
    let backend = Arc::clone(backend);
    Arc::new(move |own| {
        backend
            .services()
            .host
            .clients()
            .map_or(Ok(Vec::new()), |c| c.windows(own))
            .map(companies)
            .map_err(|e| Cause::of(&e))
    })
}

fn spawn_lookouts(scan: &Scan, msgs: &Sender<Msg>) -> Lookouts {
    Lookouts {
        refresh: spawn_lookout(scan, msgs),
        decision: spawn_lookout(scan, msgs),
    }
}

fn spawn_lookout(scan: &Scan, msgs: &Sender<Msg>) -> Arc<Lookout> {
    let lookout = Arc::new(Lookout::new());
    let queue = Arc::clone(&lookout);
    let scan = Arc::clone(scan);
    let msgs = msgs.clone();
    thread::spawn(move || {
        loop {
            let ((), Look { own, ticket, .. }) = queue.next();
            let found = scan(own);
            queue.done(&());
            if msgs.send(Msg::Elsewhere { ticket, found }).is_err() {
                return;
            }
        }
    });
    lookout
}

/// Two threads: one refreshes the snapshot, coalescing requests. The other
/// runs user actions in order. A slow refresh never delays an action.
pub fn spawn(backend: Arc<Backend>, sources: Sources, msgs: Sender<Msg>) -> Workers {
    let (refresh, refresh_rx) = mpsc::channel::<()>();
    {
        let backend = Arc::clone(&backend);
        let msgs = msgs.clone();
        thread::spawn(move || {
            let mut heard = HashMap::new();
            let mut offered = (Vec::new(), Vec::new());
            loop {
                let msg = match refresh_rx.recv_timeout(ACTIVITY_POLL) {
                    Ok(()) => {
                        refresh_rx.try_iter().for_each(drop);
                        let catalogue = discover::catalogue(sources.dirs());
                        let warnings: Vec<String> =
                            catalogue.warnings.iter().map(ToString::to_string).collect();
                        if (&catalogue.repos, &warnings) != (&offered.0, &offered.1) {
                            offered = (catalogue.repos.clone(), warnings.clone());
                            let msg = Msg::Catalogue {
                                repos: catalogue.repos.clone(),
                                warnings,
                            };
                            if msgs.send(msg).is_err() {
                                return;
                            }
                        }
                        refreshed_snapshot(&backend, &catalogue)
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => match backend.store.activities() {
                        Ok(activities) if activities != heard => {
                            heard.clone_from(&activities);
                            Msg::Activities(activities)
                        }
                        Ok(_) => continue,
                        Err(e) => Msg::Done(Err(Cause::of(&e))),
                    },
                    Err(mpsc::RecvTimeoutError::Disconnected) => return,
                };
                if msgs.send(msg).is_err() {
                    return;
                }
            }
        });
    }

    let inspector = spawn_inspectors(&backend, &msgs);
    let subagents = spawn_subagent_readers(&backend, &msgs);
    let (activities, outputs) = spawn_transcript_readers(&backend, &msgs);
    let probers = spawn_readers(&backend, &msgs, PROBERS, |backend, name, probing| {
        probe(backend, name, &probing)
    });
    let documents = spawn_document_readers(&backend, &msgs);
    let lookouts = spawn_lookouts(&host_scan(&backend), &msgs);
    let namer = {
        let backend = Arc::clone(&backend);
        spawn_namer(
            move |prompt, harness| {
                let limit = backend.host.name_limit();
                let question = agent_core::naming::question(prompt, limit);
                backend
                    .harnesses
                    .get(harness)
                    .and_then(|h| h.ask(&question).ok().flatten())
                    .as_deref()
                    .and_then(|reply| agent_core::naming::from_model(reply, limit))
            },
            &msgs,
        )
    };
    let heads = spawn_head_lookups(&backend, &msgs);
    let pulls = spawn_pull_listers(&backend, &msgs);
    let (restarts, restarts_rx) = mpsc::channel::<Restart>();
    let stopping = Arc::new(AtomicBool::new(false));
    let restarter = spawn_restarter(Arc::clone(&backend), msgs.clone(), restarts_rx, &stopping);
    let (jobs, worker) = spawn_job_queue(backend, msgs, refresh.clone());
    Workers {
        jobs,
        restarts,
        stopping,
        restarter: Some(restarter),
        inspector,
        subagents,
        activities,
        outputs,
        probers,
        documents,
        namer,
        heads,
        pulls,
        lookouts,
        refresh,
        worker: Some(worker),
    }
}

/// The one queue every [`Job`] goes through: they run one at a time in the
/// order sent, so what the user did first reaches an agent first.
fn spawn_job_queue(
    backend: Arc<Backend>,
    msgs: Sender<Msg>,
    after: Sender<()>,
) -> (Sender<Job>, JoinHandle<()>) {
    let (jobs, rx) = mpsc::channel::<Job>();
    let worker = thread::spawn(move || {
        for job in rx {
            let mutates = job.mutates();
            if let Some(msg) = run(&backend, job, &msgs)
                && msgs.send(msg).is_err()
            {
                return;
            }
            if mutates {
                let _ = after.send(());
            }
        }
    });
    (jobs, worker)
}

/// Runs restarts in the order they come, each answered with a snapshot and
/// then its own message. Once `stopping`, the ones still waiting are dropped.
/// A flag does that because a receiver goes on yielding what was sent
/// before its sender dropped.
fn spawn_restarter(
    backend: Arc<Backend>,
    msgs: Sender<Msg>,
    restarts: mpsc::Receiver<Restart>,
    stopping: &Arc<AtomicBool>,
) -> JoinHandle<()> {
    let stopping = Arc::clone(stopping);
    thread::spawn(move || {
        for go in restarts {
            if stopping.load(Ordering::SeqCst) {
                return;
            }
            let name = go.name();
            let finish = match ops::restart(backend.services(), go) {
                Ok(restarted) => Finish::Restarted {
                    end: restarted.end,
                    label: restarted.label,
                },
                Err(ops::Error::WouldStop { stops, .. }) => Finish::Skipped(*stops),
                Err(e) => Finish::Failed(Cause::of(&e)),
            };
            let restarted = Msg::Restarted { name, finish };
            if msgs.send(snapshot(&backend)).is_err() || msgs.send(restarted).is_err() {
                return;
            }
        }
    })
}

/// Starts the action detached from the TUI's terminal, reports that it
/// started, then waits for it alone (not for anything it backgrounds). A
/// failure comes back with its last line of stderr. Stderr goes to an
/// unlinked file rather than a pipe so the action never depends on the TUI
/// reading it, or dies writing to it after the TUI quits.
fn run_action(label: &str, launch: &CommandLine, msgs: &Sender<Msg>) -> Result<Outcome, Cause> {
    use std::io::{Read, Seek};
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    let failed = |e: std::io::Error| Cause::message(format!("{label}: {e}"));
    if let Some(cwd) = launch.cwd.as_deref().filter(|cwd| !cwd.is_dir()) {
        return Err(Cause::message(format!(
            "{label}: {} is gone",
            cwd.display()
        )));
    }
    let mut log = tempfile::tempfile().map_err(failed)?;
    let mut command = Command::new(&launch.program);
    command.args(&launch.args);
    if let Some(cwd) = &launch.cwd {
        command.current_dir(cwd);
    }
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(log.try_clone().map_err(failed)?)
        .process_group(0)
        .spawn()
        .map_err(|e| {
            Cause::message(format!(
                "{label}: starting {}: {e}",
                launch.program.display()
            ))
        })?;
    let _ = msgs.send(Msg::Done(Ok(Outcome::Started(label.to_string()))));
    let status = child.wait().map_err(failed)?;
    if status.success() {
        return Ok(Outcome::Finished(label.to_string()));
    }
    let mut stderr = String::new();
    let _ = log
        .rewind()
        .and_then(|()| log.take(STDERR_TAIL).read_to_string(&mut stderr));
    let last = stderr
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .unwrap_or_default();
    Err(Cause::message(format!(
        "{label} failed ({status}){}",
        if last.is_empty() {
            String::new()
        } else {
            format!(": {last}")
        }
    )))
}

fn refreshed_snapshot(backend: &Backend, catalogue: &discover::Catalogue) -> Msg {
    let svc = backend.services();
    match ops::refresh(svc, catalogue) {
        Ok(refreshed) => {
            ops::unpin_vanished(svc, &refreshed.vanished);
            Msg::Snapshot(Ok((
                refreshed.snapshot,
                refreshed.warnings.iter().map(ToString::to_string).collect(),
            )))
        }
        Err(e) => Msg::Snapshot(Err(Cause::of(&e))),
    }
}

fn snapshot(backend: &Backend) -> Msg {
    Msg::Snapshot(
        ops::snapshot(backend.services())
            .map(|(snapshot, warnings)| {
                (snapshot, warnings.iter().map(ToString::to_string).collect())
            })
            .map_err(|e| Cause::of(&e)),
    )
}

fn image_error(result: ops::Result<()>) -> Result<(), ImageError> {
    result.map_err(|e| match e {
        ops::Error::Held { hold, .. } => ImageError::Held(hold),
        ops::Error::NoImagePaste(_) => ImageError::NoKey,
        e => ImageError::Failed(Cause::of(&e)),
    })
}

fn send_error(result: ops::Result<()>) -> Result<(), SendError> {
    result.map_err(|e| match e {
        ops::Error::Held { hold, .. } => SendError::Held(hold),
        e => SendError::Failed(Cause::of(&e)),
    })
}

/// Runs `job`, returning its reply. An action replies later from its own
/// thread instead.
fn run(backend: &Arc<Backend>, job: Job, msgs: &Sender<Msg>) -> Option<Msg> {
    let svc = backend.services();
    let err = |e: ops::Error| Cause::of(&e);
    Some(match job {
        Job::CheckDir(path) => {
            let found = if path.is_dir() {
                Found::Dir
            } else {
                Found::Nothing
            };
            Msg::DirChecked { path, found }
        }
        Job::Run { label, launch } => {
            let msgs = msgs.clone();
            thread::spawn(move || {
                let _ = msgs.send(Msg::Done(run_action(&label, &launch, &msgs)));
            });
            return None;
        }
        Job::Start {
            at,
            harness,
            ticket,
        } => {
            let result = svc
                .harness(&harness)
                .and_then(|h| ops::start(svc, &at, h, None))
                .map_err(err);
            Msg::Launched { ticket, result }
        }
        Job::Resurrect { name, ticket } => Msg::Launched {
            ticket,
            result: ops::resurrect(svc, &name).map_err(err),
        },
        Job::Launch {
            launch,
            harness,
            ticket,
        } => Msg::Launched {
            ticket,
            result: launch_session(svc, launch, &harness).map_err(err),
        },
        Job::Reply { to, prompt, ticket } => {
            let result = send_error(ops::inject(svc, &to, ops::Injection::Message(&prompt)));
            Msg::Sent { to, ticket, result }
        }
        Job::PasteImage { to } => {
            let result = image_error(ops::inject(svc, &to, ops::Injection::ImagePaste));
            Msg::ImagePasted { to, result }
        }
        Job::Observe { name, ticket } => Msg::Observed {
            ticket,
            result: svc.host.observe(&name).map_err(|e| Cause::of(&e)),
        },
        Job::ReadScrollback { name, root, ticket } => read_scrollback(svc, name, root, ticket),
        Job::Kill(running) => Msg::Done(
            ops::kill(svc, &running)
                .map(|()| Outcome::Killed(running.name().clone()))
                .map_err(err),
        ),
        Job::PlanRemoval { target, ticket } => Msg::RemovalPlanned {
            ticket,
            result: ops::plan_removal(svc, target)
                .and_then(ops::Planned::elsewhere)
                .map_err(err),
        },
        Job::Remove(approved) => Msg::Done(remove(svc, approved)),
        Job::PlanRestart { at, ticket } => Msg::RestartPlanned {
            ticket,
            result: ops::plan_restart(svc, at)
                .and_then(ops::Planned::elsewhere)
                .map_err(err),
        },
        Job::PlanRestarts { ticket } => Msg::FleetPlanned {
            ticket,
            result: ops::plan_restarts(svc).map_err(err),
        },
        Job::CloseElsewhere { name, own } => Msg::ClosedElsewhere {
            closed: close_elsewhere(svc, &name, own).map_err(|e| Cause::of(&e)),
            name,
        },
        Job::Acknowledge(name) => return report_failure(svc.store.acknowledge(&name)),
        Job::Select(name) => return report_failure(svc.store.set_last_selected(&name)),
        Job::MarkHint(hint) => return report_failure(svc.store.mark_hint_shown(hint)),
        Job::Pin(name) => Msg::Done(
            svc.store
                .pin(&name)
                .map(|()| Outcome::Pinned(name))
                .map_err(|e| Cause::of(&e)),
        ),
        Job::Unpin(name) => Msg::Done(
            svc.store
                .unpin(&name)
                .map(|()| Outcome::Unpinned(name))
                .map_err(|e| Cause::of(&e)),
        ),
        Job::ListRepo(dir) => {
            Msg::Done(ops::list_repo(svc, &dir).map(Outcome::Listed).map_err(err))
        }
    })
}

/// What a job with nothing to report unless it failed replies.
fn report_failure<E: std::error::Error + 'static>(result: Result<(), E>) -> Option<Msg> {
    result.err().map(|e| Msg::Done(Err(Cause::of(&e))))
}

fn launch_session(
    svc: ops::Services<'_>,
    launch: Launchable,
    harness: &HarnessId,
) -> Result<ops::Launch, ops::Error> {
    let repo_of = |choice: RepoChoice| match choice {
        RepoChoice::Known(root) => Ok(root),
        RepoChoice::Path(path) => ops::repo_for(svc, &path)?.ok_or(ops::Error::NotARepo(path)),
    };
    match launch {
        Launchable::Create { name, repo, task } => ops::create(
            svc,
            &name,
            &repo_of(repo)?,
            task.as_ref(),
            svc.harness(harness)?,
        ),
        Launchable::Attach { name, task } => ops::join(svc, &name.session(), task.as_ref()),
        Launchable::Checkout {
            name,
            naming,
            repo,
            target,
        } => ops::checkout_launch(
            svc,
            &repo_of(repo)?,
            &target,
            match naming {
                CheckoutNaming::Form => Some(name),
                CheckoutNaming::Branch => None,
            },
            svc.harness(harness)?,
        ),
        Launchable::Resurrect(name) => ops::resurrect(svc, &name.session()),
        Launchable::Start { at, task } => ops::start(svc, &at, svc.harness(harness)?, task),
    }
}

fn remove(svc: ops::Services<'_>, approved: Approved) -> Result<Outcome, Cause> {
    match ops::remove(svc, approved).map_err(|e| Cause::of(&e))? {
        Removed::Session(name) => Ok(Outcome::Removed {
            name,
            warnings: Vec::new(),
        }),
        Removed::Agent {
            worktree,
            mut warnings,
            ..
        } => {
            let name = worktree.name().session();
            if let Err(e) = ops::spawn_sweep(svc, &[worktree]) {
                warnings.push(Cause::of(&e).to_string());
            }
            Ok(Outcome::Removed { name, warnings })
        }
    }
}

fn close_elsewhere(
    svc: ops::Services<'_>,
    name: &SessionName,
    own: Option<ClientId>,
) -> Result<usize, HostError> {
    let Some(clients) = svc.host.clients() else {
        return Ok(0);
    };
    let others: Vec<Window> = clients
        .windows(own)?
        .into_iter()
        .filter(|w| w.session == *name)
        .collect();
    clients.detach(&others)?;
    Ok(others.len())
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{Duration, Instant};

    use super::*;

    const PATIENCE: Duration = Duration::from_secs(5);

    fn ticket_of(reply: &Msg) -> Ticket {
        match reply {
            Msg::Elsewhere { ticket, .. } => *ticket,
            _ => panic!("a look's answer"),
        }
    }

    #[test]
    fn a_prompt_look_is_answered_while_a_refresh_scan_is_still_running() {
        let (msgs, replies) = mpsc::channel();
        let (release, gate) = mpsc::channel::<()>();
        let gate = Mutex::new(gate);
        let calls = Arc::new(AtomicUsize::new(0));
        let scan: Scan = {
            let calls = Arc::clone(&calls);
            Arc::new(move |_| {
                if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                    let _ = gate.lock().expect("gate").recv_timeout(PATIENCE);
                }
                Ok(HashMap::new())
            })
        };
        let lookouts = spawn_lookouts(&scan, &msgs);
        let mut m = crate::fixtures::fleet(1);
        let (slow, quick) = (m.start_look(), m.start_look());
        let look = |ticket, need| Look {
            own: None,
            ticket,
            need,
        };
        lookouts.request(look(slow, Need::Refresh));
        let started = Instant::now();
        while calls.load(Ordering::SeqCst) == 0 {
            assert!(started.elapsed() < PATIENCE, "the refresh scan never began");
            thread::sleep(Duration::from_millis(1));
        }
        lookouts.request(look(quick, Need::Decision));
        let first = replies.recv_timeout(PATIENCE).expect("an answer");
        assert_eq!(
            ticket_of(&first),
            quick,
            "the refresh scan is still blocked"
        );
        release.send(()).expect("released");
        let second = replies.recv_timeout(PATIENCE).expect("the refresh answer");
        assert_eq!(ticket_of(&second), slow);
    }

    struct SharedHost(Arc<agent_core::testing::FakeHost>);

    impl agent_core::ports::SessionHost for SharedHost {
        fn name_limit(&self) -> agent_core::names::NameLimit {
            self.0.name_limit()
        }
        fn sessions(
            &self,
        ) -> Result<Vec<agent_core::ports::SessionInfo>, agent_core::ports::HostError> {
            self.0.sessions()
        }
        fn liveness(
            &self,
            within: std::time::Duration,
        ) -> Result<Vec<(SessionName, agent_core::ports::Liveness)>, agent_core::ports::HostError>
        {
            self.0.liveness(within)
        }
        fn attach(
            &self,
            name: &SessionName,
            how: agent_core::ports::Attachment,
        ) -> agent_core::process::LaunchSpec {
            self.0.attach(name, how)
        }
        fn observe(
            &self,
            name: &SessionName,
        ) -> Result<agent_core::ports::Observation, agent_core::ports::HostError> {
            self.0.observe(name)
        }
        fn create(
            &self,
            name: &agent_core::names::HostName,
            pane: &agent_core::ports::PaneCommand,
            how: agent_core::ports::Attachment,
        ) -> Result<agent_core::process::LaunchSpec, agent_core::ports::HostError> {
            self.0.create(name, pane, how)
        }
        fn start_detached(&self, name: &SessionName) -> Result<(), agent_core::ports::HostError> {
            self.0.start_detached(name)
        }
        fn kill(&self, session: &Running) -> Result<(), agent_core::ports::HostError> {
            self.0.kill(session)
        }
        fn delete(&self, name: &SessionName) -> Result<(), agent_core::ports::HostError> {
            self.0.delete(name)
        }
        fn write(
            &self,
            name: &SessionName,
            bytes: &[u8],
        ) -> Result<(), agent_core::ports::HostError> {
            self.0.write(name, bytes)
        }
        fn screen(
            &self,
            name: &SessionName,
            extent: agent_core::ports::Extent,
            rendering: agent_core::ports::Rendering,
        ) -> Result<String, agent_core::ports::HostError> {
            self.0.screen(name, extent, rendering)
        }
        fn clients(&self) -> Option<&dyn agent_core::ports::ClientControl> {
            self.0.clients()
        }
        fn own_session(&self, var: &dyn Fn(&str) -> Option<String>) -> Option<SessionName> {
            self.0.own_session(var)
        }
        fn nesting_env(&self) -> Vec<&'static str> {
            self.0.nesting_env()
        }
    }

    #[test]
    fn an_image_paste_and_a_message_run_on_one_queue_in_the_order_they_were_sent() {
        use agent_core::ports::SessionHost;
        use agent_core::testing::{
            FakeForge, FakeHarness, FakeHarnesses, FakeHost, FakeVcs, Journal, MemStore,
        };
        let dir = tempfile::tempdir().expect("a temp dir");
        let root = dir.path().join("src/api");
        std::fs::create_dir_all(&root).expect("creates");
        let host = Arc::new(FakeHost::with(Journal::default()));
        let backend = Arc::new(Backend {
            vcs: Box::new(FakeVcs::new(&root)),
            forge: Box::new(FakeForge::default()),
            host: Box::new(SharedHost(Arc::clone(&host))),
            store: Box::new(MemStore::default()),
            harnesses: Box::new(FakeHarnesses(FakeHarness::default())),
            layout: agent_core::paths::Layout::new(dir.path().join("w")).expect("absolute"),
            exe: "/bin/agent".into(),
            own: None,
            attachment: agent_core::ports::Attachment::Window,
        });
        let (msgs, replies) = mpsc::channel();
        let (refresh, _) = mpsc::channel();
        let (jobs, worker) = spawn_job_queue(backend, msgs, refresh);
        let to: SessionName = "fix".parse().expect("parses");
        let mut m = crate::fixtures::fleet(1);
        jobs.send(Job::PasteImage { to: to.clone() }).expect("sent");
        jobs.send(Job::Reply {
            to: to.clone(),
            prompt: "hi".parse().expect("a prompt"),
            ticket: m.ticket(),
        })
        .expect("sent");
        drop(jobs);
        worker.join().expect("the queue drains");
        let answers: Vec<&str> = replies
            .try_iter()
            .map(|msg| match msg {
                Msg::ImagePasted { .. } => "image",
                Msg::Sent { .. } => "message",
                _ => "other",
            })
            .collect();
        assert_eq!(answers, ["image", "message"]);
        let written: Vec<Vec<u8>> = host
            .written
            .lock()
            .expect("lock")
            .iter()
            .map(|(_, bytes)| bytes.clone())
            .collect();
        assert_eq!(written, [b"<image>".to_vec(), b"hi\r".to_vec()]);
        let _ = host.name_limit();
    }

    #[test]
    fn windows_are_grouped_by_session_with_their_places_sorted() {
        let window = |client, session: &str, place| Window {
            client: ClientId::new(client),
            session: session.parse().expect("a name"),
            place,
            handle: agent_core::ports::WindowHandle::new(
                agent_core::config::HostKind::Zellij,
                client,
            ),
        };
        let found = companies(vec![
            window(3, "fix", Place::Ssh),
            window(1, "fix", Place::Nvim),
            window(2, "other", Place::Tmux),
        ]);
        let of = |name: &str| found.get(&name.parse::<SessionName>().expect("a name"));
        assert_eq!(of("fix"), Some(&Company::of(vec![Place::Nvim, Place::Ssh])));
        assert_eq!(of("other"), Some(&Company::of(vec![Place::Tmux])));
        assert_eq!(of("idle"), None);
    }

    #[test]
    fn at_most_one_name_is_asked_for_at_a_time_and_only_the_latest_waiting_prompt_is() {
        let (msgs, replies) = mpsc::channel();
        let (started, running) = mpsc::channel::<u64>();
        let (release, gate) = mpsc::channel::<()>();
        let gate = Mutex::new(gate);
        let asking = Arc::new(AtomicUsize::new(0));
        let most = Arc::new(AtomicUsize::new(0));
        let namer = {
            let (asking, most) = (Arc::clone(&asking), Arc::clone(&most));
            spawn_namer(
                move |prompt, _| {
                    let now = asking.fetch_add(1, Ordering::SeqCst) + 1;
                    most.fetch_max(now, Ordering::SeqCst);
                    let _ = started.send(prompt.as_str().len() as u64);
                    gate.lock()
                        .expect("gate lock")
                        .recv_timeout(PATIENCE)
                        .expect("released");
                    asking.fetch_sub(1, Ordering::SeqCst);
                    None
                },
                &msgs,
            )
        };
        let harness: HarnessId = "claude".parse().expect("parses");
        let ask = |edit: PromptEdit, text: &str| {
            namer.request((), (text.parse().expect("a prompt"), harness.clone(), edit));
        };

        let (first, second, third) = {
            let first = PromptEdit::default().next();
            (first, first.next(), first.next().next())
        };
        ask(first, "first");
        running.recv_timeout(PATIENCE).expect("the first is asked");
        ask(second, "second one");
        ask(third, "third one here");
        assert!(
            running.recv_timeout(Duration::from_millis(100)).is_err(),
            "nothing else is asked while one is in flight"
        );

        release.send(()).expect("open");
        assert_eq!(
            running.recv_timeout(PATIENCE).expect("the latest is asked"),
            "third one here".len() as u64,
            "the prompt that was replaced is never asked"
        );
        release.send(()).expect("open");

        let edits: Vec<PromptEdit> = (0..2)
            .map(|_| match replies.recv_timeout(PATIENCE).expect("replies") {
                Msg::NameSuggested { edit, .. } => edit,
                _ => panic!("a name was expected"),
            })
            .collect();
        assert_eq!(edits, [first, third]);
        assert_eq!(most.load(Ordering::SeqCst), 1, "never two at once");
    }
}
