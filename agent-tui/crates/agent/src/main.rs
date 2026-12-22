use std::ffi::OsStr;
use std::io::{BufRead, IsTerminal, Read, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;

use agent_core::config::Config;
use agent_core::editor::{Editor, EditorError, Target};
use agent_core::model::Presence;
use agent_core::names::{AgentName, BranchName, Checkout, Prompt, SessionName};
use agent_core::ops::{
    self, Backend, Consent, Deletes, Delivery, DoomedBranch, Launch, Planned, RemovalPlan, Removed,
    Services,
};
use agent_core::paths::{self, Layout, RepoRoot, WorktreeState};
use agent_core::ports::{
    Attachment, Extent, Harness, HarnessId, Listing, Liveness, Rendering, SessionHost,
    SessionStatus, Unlisting,
};
use agent_core::several::Several;
use agent_git::{Git, GitHub};
use agent_harness::Registry;
use agent_native::Native;
use agent_session::RuntimeDir;
use agent_store::FsStore;
use anyhow::{Context, Result, bail};
use clap::{ArgGroup, Args, CommandFactory, Parser, Subcommand};

mod completion;
mod lineage;
mod restart;
mod session;

#[derive(Parser)]
#[command(
    name = "agent",
    version,
    about = "Coding agents in git worktrees, each in a session that outlives its terminal"
)]
struct Cli {
    /// Harness for new agents (e.g. claude)
    #[arg(long, global = true)]
    harness: Option<HarnessId>,

    #[command(subcommand)]
    command: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
    /// Open the TUI (the default)
    Tui,
    /// Attach to the session for the repo's main checkout, starting it if needed.
    /// Inside an agent worktree, attaches that agent instead, whatever --repo says
    Repo {
        /// The repo (defaults to the one containing the cwd)
        #[arg(long)]
        repo: Option<PathBuf>,
        /// Print `headless_session:`, `headless_cwd:` and a `headless_arg:` line per argument of
        /// the command to run, instead of attaching
        #[arg(long)]
        headless: bool,
    },
    /// Press a key to see whether it works as the leave key or an always-on chord in this
    /// terminal, and what to put in the config for it
    Keys {
        /// Say what a config key means and what collides with it, without a terminal
        #[arg(long, value_name = "KEY")]
        explain: Option<String>,
    },
    /// Print shell completions (load with `agent completions fish | source`)
    Completions {
        #[arg(value_enum)]
        shell: clap_complete::Shell,
    },
    /// List what a shell can offer for a word (used by the completion scripts)
    #[command(hide = true)]
    Complete {
        #[arg(value_enum)]
        kind: completion::CompleteKind,
        /// Follow each candidate with a tab and a note
        #[arg(long)]
        notes: bool,
        /// The repo to list branches of (defaults to the one containing the cwd)
        #[arg(long)]
        repo: Option<PathBuf>,
    },
    /// Create or attach the agent <name>: its worktree, branch and session
    #[command(group = ArgGroup::new("initial_prompt").args(["prompt", "seed", "no_prompt"]))]
    Attach {
        name: Attachable,
        /// First prompt for a new agent, or typed into a running one
        #[arg(short = 'e', long)]
        prompt: Option<Prompt>,
        /// Read the prompt from a file
        #[arg(long)]
        seed: Option<PathBuf>,
        /// Start without a prompt and without opening $EDITOR
        #[arg(long)]
        no_prompt: bool,
        /// Repo for a new worktree (defaults to the one containing the cwd)
        #[arg(long)]
        repo: Option<PathBuf>,
        /// Print `headless_session:`, `headless_cwd:` and a `headless_arg:` line per argument of
        /// the command to run, instead of attaching
        #[arg(long)]
        headless: bool,
    },
    /// Attach the worktree for <branch> or a GitHub PR link, creating it from a local or origin branch
    #[command(visible_alias = "co")]
    Checkout {
        branch: Checkout,
        /// Agent name (defaults to the branch's words, or pr-<number>-<branch's words>, cut to fit a session name)
        #[arg(long)]
        name: Option<AgentName>,
        #[arg(long)]
        repo: Option<PathBuf>,
        #[arg(long)]
        headless: bool,
    },
    /// Remove an agent's session, worktree, the branches it created and its scratch directory (inferred from the cwd)
    Rm {
        name: Option<SessionName>,
        /// Discard unmerged commits
        #[arg(short, long)]
        force: bool,
        /// Every agent worktree (asks first)
        #[arg(short, long, conflicts_with = "name")]
        all: bool,
    },
    /// Restart an agent's harness so it runs the installed version, then resume its
    /// conversation (inferred from the cwd)
    Restart {
        name: Option<SessionName>,
        /// Interrupt an agent that is working
        #[arg(short, long)]
        force: bool,
        /// Every agent
        #[arg(short, long, conflicts_with = "name")]
        all: bool,
        /// With --all, leave out the agents that are working
        #[arg(long, requires = "all", conflicts_with = "force")]
        idle: bool,
    },
    /// List agents by repo
    Ls,
    /// Keep a repo listed in the TUI with nothing running in it (defaults to the cwd's)
    Add { path: Option<PathBuf> },
    /// Drop a repo from the list (defaults to the cwd's)
    Forget { path: Option<PathBuf> },
    /// List agent worktrees whose branch can be removed without losing work
    Merged {
        #[arg(short, long)]
        verbose: bool,
    },
    /// Print an agent's screen with ANSI styling
    Dump {
        name: SessionName,
        #[command(flatten)]
        reading: Reading,
    },
    /// Type a prompt into a running agent
    #[command(group = ArgGroup::new("input").args(["text", "file"]).required(true))]
    Prompt {
        name: SessionName,
        /// The message, which may start with a hyphen
        #[arg(allow_hyphen_values = true)]
        text: Option<Prompt>,
        #[arg(long)]
        file: Option<PathBuf>,
    },
    /// Pin an agent to the top of the TUI (inferred from the cwd)
    Pin { name: Option<SessionName> },
    /// Unpin an agent
    Unpin { name: Option<SessionName> },
    /// Run the harness for a session's pane (used in session records)
    #[command(hide = true)]
    Exec { name: SessionName },
    /// The session host and its client
    #[command(hide = true)]
    Session {
        #[command(subcommand)]
        command: session::SessionCmd,
    },

    /// What editor plugins ask of the hosts
    #[command(hide = true)]
    Plugin {
        #[command(subcommand)]
        command: PluginCmd,
    },

    /// Finish deleting removed worktrees
    #[command(hide = true)]
    Sweep { worktrees: Vec<PathBuf> },
}

/// What a dump reads of the terminal, as the flags that ask for it.
#[derive(Args)]
struct Reading {
    /// Include what scrolled off the top
    #[arg(long)]
    scrollback: bool,
    /// Print text only, with no styling
    #[arg(long)]
    plain: bool,
}

impl Reading {
    fn extent(&self) -> Extent {
        if self.scrollback {
            Extent::Scrollback
        } else {
            Extent::Visible
        }
    }

    fn rendering(&self) -> Rendering {
        if self.plain {
            Rendering::Plain
        } else {
            Rendering::Styled
        }
    }
}

#[derive(Subcommand)]
enum PluginCmd {
    /// The name of every live session, one per line, and with `--cwd` a tab
    /// and its directory when known
    Live {
        /// Ask each host where its sessions are, which is slower
        #[arg(long)]
        cwd: bool,
    },
    /// The command that attaches this terminal to a session, one argument per line
    Argv { name: SessionName },
    /// Answer a menu in a session with its numbered choice
    Choice {
        name: SessionName,
        #[arg(value_parser = clap::value_parser!(u8).range(1..=9))]
        number: u8,
    },
}

/// How long a host has to say which of its sessions are live.
const LIVE_WITHIN: std::time::Duration = std::time::Duration::from_secs(2);

fn plugin_command(svc: Services<'_>, command: PluginCmd) -> Result<()> {
    match command {
        PluginCmd::Live { cwd: false } => {
            for (name, liveness) in svc.host.liveness(LIVE_WITHIN)? {
                if liveness == Liveness::Live {
                    println!("{name}");
                }
            }
        }
        PluginCmd::Live { cwd: true } => {
            for session in svc.host.sessions()? {
                if let SessionStatus::Live { cwd } = session.status {
                    let cwd = cwd.map(|cwd| cwd.display().to_string()).unwrap_or_default();
                    println!("{}\t{cwd}", session.name);
                }
            }
        }
        PluginCmd::Argv { name } => {
            for arg in svc.host.attach(&name, Attachment::Window).argv() {
                println!("{}", arg.to_string_lossy());
            }
        }
        PluginCmd::Choice { name, number } => {
            svc.host.write(&name, format!("{number}\r").as_bytes())?;
        }
    }
    Ok(())
}

fn dump(svc: Services<'_>, name: &SessionName, reading: &Reading) -> Result<()> {
    let rendering = reading.rendering();
    let screen = svc.host.screen(name, reading.extent(), rendering)?;
    match rendering {
        Rendering::Styled => print!("{screen}"),
        Rendering::Plain => println!("{}", screen.replace("\r\n", "\n")),
    }
    Ok(())
}

/// Whether `agent <args>` opens the TUI, by the grammar above, so a new
/// global flag can't make the TUI look like a window.
fn runs_tui(args: &[String]) -> bool {
    let argv = std::iter::once("agent").chain(args.iter().map(String::as_str));
    matches!(
        Cli::try_parse_from(argv),
        Ok(Cli {
            command: None | Some(Cmd::Tui),
            ..
        })
    )
}

/// Where a new agent's first prompt comes from.
enum Seed {
    Text(Prompt),
    File(PathBuf),
    /// Ask in $EDITOR when a new worktree is created interactively.
    Editor(Result<Editor, EditorError>),
    None,
}

impl Seed {
    fn from_args(
        prompt: Option<Prompt>,
        seed: Option<PathBuf>,
        no_prompt: bool,
        editor: Result<Editor, EditorError>,
    ) -> Self {
        match (prompt, seed, no_prompt) {
            (Some(prompt), _, _) => Self::Text(prompt),
            (None, Some(file), _) => Self::File(file),
            (None, None, true) => Self::None,
            (None, None, false) => Self::Editor(editor),
        }
    }
}

fn backend(attachment: Attachment) -> Result<Backend> {
    let layout = Layout::from_env()?;
    let store = FsStore::from_env()?;
    let exe = std::env::current_exe().context("locating the agent binary")?;
    let exe = exe.canonicalize().unwrap_or(exe);
    let config = config()?;
    let host = Native::new(
        store.dir().to_path_buf(),
        RuntimeDir::from_env()?,
        exe.clone(),
        config.host.osc52,
        config.detach,
        runs_tui,
    );
    let own = host.own_session(&|name| std::env::var(name).ok());
    Ok(Backend {
        vcs: Box::new(Git),
        forge: Box::new(GitHub),
        host: Box::new(host),
        harnesses: Box::new(Registry::new(&paths::home()?, config.harnesses)?),
        store: Box::new(store),
        layout,
        exe,
        own,
        attachment,
    })
}

/// `$XDG_CONFIG_HOME/agent/config.toml`, where `$XDG_CONFIG_HOME` defaults
/// to `~/.config`.
fn config_path() -> Result<PathBuf> {
    let dir = match std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|d| d.is_absolute())
    {
        Some(dir) => dir,
        None => paths::home()?.join(".config"),
    };
    Ok(dir.join("agent").join("config.toml"))
}

/// The config file's contents, or the defaults if there's no file.
fn config() -> Result<Config> {
    let path = config_path()?;
    match std::fs::read_to_string(&path) {
        Ok(text) => text
            .parse()
            .with_context(|| format!("in {}", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Config::default()),
        Err(e) => Err(e).with_context(|| format!("reading {}", path.display())),
    }
}

fn cwd() -> Result<PathBuf> {
    std::env::current_dir().context("reading the current directory")
}

/// The repo session for `repo` or the cwd's repo. Inside an agent
/// worktree that agent is the one meant, whatever `--repo` says: callers
/// like the nvim plugin pass the main checkout with every command. A
/// stale directory under the worktrees root isn't an agent, so it falls
/// through.
fn repo_session(
    svc: Services<'_>,
    repo: Option<PathBuf>,
    frontend: Frontend,
    harness: &dyn Harness,
) -> Result<()> {
    if let Some((worktree, WorktreeState::Ready | WorktreeState::Initialising)) =
        svc.layout.enclosing_state(&cwd()?)
    {
        if repo.is_some() {
            eprintln!(
                "agent repo: inside {}'s worktree, so --repo is ignored",
                worktree.name()
            );
        }
        return finish(svc, &ops::attach_here(svc, &worktree, harness)?, frontend);
    }
    let repo = repo_arg(svc, repo)?.ok_or(ops::Error::NoRepo)?;
    finish(svc, &ops::open_repo(svc, &repo, harness)?, frontend)
}

fn add(svc: Services<'_>, path: Option<PathBuf>) -> Result<()> {
    let listed = ops::list_repo(svc, &dir_arg(path)?)?;
    let path = listed.repo.path().display();
    match listed.listing {
        Listing::Added => println!("agent add: listed {path}"),
        Listing::AlreadyListed => println!("agent add: {path} is already listed"),
    }
    Ok(())
}

fn forget(svc: Services<'_>, path: Option<PathBuf>) -> Result<()> {
    let unlisted = ops::unlist_repo(svc, &dir_arg(path)?)?;
    let path = unlisted.repo.path().display();
    match unlisted.unlisting {
        Unlisting::Dropped => println!("agent forget: unlisted {path}"),
        Unlisting::NotListed => println!("agent forget: {path} wasn't listed"),
    }
    Ok(())
}

/// `path` made absolute against the cwd with its dots folded, so it
/// compares equal to how the list stores it, or the cwd itself.
fn dir_arg(path: Option<PathBuf>) -> Result<PathBuf> {
    let cwd = cwd()?;
    Ok(match path {
        Some(path) => paths::normalise(&cwd.join(path)),
        None => cwd,
    })
}

fn repo_arg(svc: Services<'_>, repo: Option<PathBuf>) -> Result<Option<RepoRoot>> {
    let dir = match repo {
        Some(repo) => repo,
        None => cwd()?,
    };
    Ok(ops::repo_for(svc, &dir)?)
}

/// The session for the agent worktree or repo checkout containing the cwd.
fn infer_name(svc: Services<'_>, name: Option<SessionName>) -> Result<SessionName> {
    if let Some(name) = name {
        return Ok(name);
    }
    let cwd = cwd()?;
    if let Some(wt) = svc.layout.enclosing(&cwd) {
        return Ok(wt.name().session());
    }
    let (snapshot, _) = ops::snapshot(svc)?;
    snapshot
        .containing(&cwd)
        .map(|(_, e)| e.name().clone())
        .context("not inside an agent's checkout (pass a name)")
}

fn read_prompt(file: &Path) -> Result<Prompt> {
    let text =
        std::fs::read_to_string(file).with_context(|| format!("reading {}", file.display()))?;
    text.parse()
        .with_context(|| format!("{} is empty", file.display()))
}

fn edit_prompt(name: &AgentName, editor: &Editor) -> Result<Option<Prompt>> {
    let file = tempfile::Builder::new()
        .prefix(&format!("agent-{name}-"))
        .suffix(".md")
        .tempfile()?;
    let ended = agent_term::hand_over(&mut editor.open(&cwd()?, &Target::File(file.path())))
        .with_context(|| format!("running {}", editor.program()))?;
    if !ended.success() {
        return Ok(None);
    }
    Ok(std::fs::read_to_string(file.path())?.parse().ok())
}

/// Where a launched session ends up.
#[derive(Clone, Copy)]
enum Frontend {
    /// Print how to start it (`--headless`) for the caller to run.
    Headless,
    /// No terminal to attach (an LLM's shell, a script): start it detached.
    Detached,
    /// Attach this terminal.
    Foreground,
}

impl Frontend {
    fn from_flag(headless: bool) -> Self {
        match (headless, std::io::stdin().is_terminal()) {
            (true, _) => Self::Headless,
            (false, false) => Self::Detached,
            (false, true) => Self::Foreground,
        }
    }
}

fn finish(svc: Services<'_>, launch: &Launch, frontend: Frontend) -> Result<()> {
    if launch.delivery == Delivery::Injected {
        println!("agent: sent the prompt to {}", launch.session);
    }
    match frontend {
        Frontend::Headless => headless(launch),
        Frontend::Detached => {
            svc.host.start_detached(&launch.session)?;
            println!("{}", detached_message(&launch.session));
            Ok(())
        }
        Frontend::Foreground => {
            let ended = agent_term::hand_over(&mut launch.spec.command())
                .with_context(|| format!("running {}", launch.spec.program().display()))?;
            if !ended.success() {
                bail!("{} exited with {ended}", launch.spec.program().display());
            }
            Ok(())
        }
    }
}

/// Names the command, not the host's argv, which is quoted for one shell and
/// differs between hosts.
fn detached_message(session: &SessionName) -> String {
    format!("agent: {session} is running. Attach with `agent attach {session}`")
}

fn headless(launch: &Launch) -> Result<()> {
    let cwd = match launch.spec.working_dir() {
        Some(dir) => dir.to_path_buf(),
        None => cwd()?,
    };
    print!(
        "{}",
        headless_lines(&launch.session, &cwd, launch.spec.argv())?
    );
    Ok(())
}

/// A `key:value` line for the session, its directory and each argument of
/// the command that starts it, which is for no shell in particular. A value
/// with a line break in it would read as two, so it is refused.
fn headless_lines<'a>(
    session: &SessionName,
    cwd: &'a Path,
    argv: impl Iterator<Item = &'a OsStr>,
) -> Result<String> {
    let mut lines = vec![format!("headless_session:{session}\n")];
    let fields = std::iter::once(("cwd", cwd.as_os_str())).chain(argv.map(|arg| ("arg", arg)));
    for (key, value) in fields {
        let value = value
            .to_str()
            .with_context(|| format!("{} isn't UTF-8", value.display()))?;
        if value.contains(['\n', '\r']) {
            bail!("{value:?} has a line break, which --headless can't print");
        }
        lines.push(format!("headless_{key}:{value}\n"));
    }
    Ok(lines.concat())
}

/// What `agent attach` is given: an agent, or a session that isn't one (a
/// repo's own, such as `.config`), which can only be reached, never created.
#[derive(Debug, Clone)]
enum Attachable {
    Agent(AgentName),
    Session(SessionName),
}

impl std::str::FromStr for Attachable {
    type Err = agent_core::names::NameError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.parse::<AgentName>() {
            Ok(name) => Ok(Self::Agent(name)),
            Err(agent_error) => s
                .parse::<SessionName>()
                .map(Self::Session)
                .map_err(|_| agent_error),
        }
    }
}

fn attach(
    svc: Services<'_>,
    name: &Attachable,
    seed: Seed,
    repo: Option<&RepoRoot>,
    frontend: Frontend,
    harness: &dyn Harness,
) -> Result<()> {
    let plan = match name {
        Attachable::Agent(agent) => ops::plan(svc, agent, repo)?,
        Attachable::Session(session) => ops::plan_session(svc, session)?,
    };
    let task = match (seed, frontend, plan.new_worktree()) {
        (Seed::Text(prompt), ..) => Some(prompt),
        (Seed::File(file), ..) => Some(read_prompt(&file)?),
        (Seed::Editor(editor), Frontend::Foreground, Some(worktree)) => {
            let Some(prompt) = edit_prompt(worktree.name(), &editor?)? else {
                println!("agent: cancelled (empty prompt)");
                return Ok(());
            };
            Some(prompt)
        }
        (Seed::Editor(_) | Seed::None, ..) => None,
    };
    let launch = ops::execute(svc, plan, task.as_ref(), harness)?;
    finish(svc, &launch, frontend)
}

fn consent(force: bool) -> Consent {
    if force {
        Consent::Discard
    } else {
        Consent::Clean
    }
}

/// ` and its branches a, b`, or nothing when it deletes none.
fn and_branches<'a>(branches: impl IntoIterator<Item = &'a BranchName>) -> String {
    let names: Vec<&str> = branches.into_iter().map(BranchName::as_str).collect();
    match names.as_slice() {
        [] => String::new(),
        [one] => format!(" and its branch {one}"),
        many => format!(" and its branches {}", many.join(", ")),
    }
}

fn planned_branches(plan: &RemovalPlan) -> String {
    match plan.deletes() {
        Deletes::Agent { branches, .. } => and_branches(
            branches
                .into_iter()
                .flat_map(Several::iter)
                .map(DoomedBranch::name),
        ),
        Deletes::Session => String::new(),
    }
}

fn refuse_unless_forced(name: &SessionName, plan: &RemovalPlan, consent: Consent) -> Result<()> {
    let hazards = plan.hazards();
    if hazards.is_empty() || consent == Consent::Discard {
        return Ok(());
    }
    let why: Vec<String> = hazards.iter().map(ToString::to_string).collect();
    bail!(
        "refusing to remove {name}{}: {} (re-run with --force to discard)",
        planned_branches(plan),
        why.join(", ")
    );
}

fn remove(svc: Services<'_>, name: &SessionName, consent: Consent) -> Result<String> {
    let plan = match ops::plan_removal(svc, ops::removable(svc, name)?)? {
        Planned::Own(own) => {
            refuse_unless_forced(name, own.plan(), consent)?;
            let needed = if own.plan().hazards().is_empty() {
                Consent::Clean
            } else {
                Consent::Discard
            };
            return remove_own(name, needed);
        }
        Planned::Elsewhere(plan) => plan,
    };
    let approved = match plan.approve() {
        Ok(approved) => approved,
        Err(hazardous) => {
            refuse_unless_forced(name, hazardous.plan(), consent)?;
            hazardous.force()
        }
    };
    Ok(match ops::remove(svc, approved)? {
        Removed::Session(name) => format!("killed {name}. It has no worktree to remove"),
        Removed::Agent {
            worktree,
            branches,
            warnings,
            ..
        } => {
            ops::spawn_sweep(svc, std::slice::from_ref(&worktree))?;
            for warning in &warnings {
                eprintln!("agent rm: warning: {warning}");
            }
            format!("removed {}{}", worktree.name(), and_branches(&branches))
        }
    })
}

/// Runs `agent <args>` in a process that outlives this one: outside the
/// session's process group and without its name, so what it does to the
/// session doesn't end it. Its output is dropped.
fn detached_self(args: &[&str]) -> Result<()> {
    Command::new(std::env::current_exe().context("finding the agent binary")?)
        .args(args)
        .env_remove(agent_session::SESSION_VAR)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .process_group(0)
        .spawn()
        .with_context(|| format!("starting agent {}", args.join(" ")))?;
    Ok(())
}

/// Removing the session this runs in would kill the removal halfway, so
/// hand it to a detached `agent rm`.
fn remove_own(name: &SessionName, consent: Consent) -> Result<String> {
    let force = match consent {
        Consent::Clean => None,
        Consent::Discard => Some("--force"),
    };
    let args: Vec<&str> = ["rm", name.as_str()].into_iter().chain(force).collect();
    detached_self(&args).context("starting the removal")?;
    Ok(format!(
        "removing {name} in the background. This session is about to end"
    ))
}

/// Restarting the session this runs in would end the restart halfway, so
/// hand it to a detached `agent restart`, which reports a failure to the
/// error log since nobody is reading its output.
fn restart_own(name: &SessionName) -> Result<()> {
    detached_self(&["restart", name.as_str(), "--force"]).context("starting the restart")
}

/// Asks `question` and reads a line of the answer.
fn ask_line(question: &str) -> Result<String> {
    print!("{question}");
    std::io::stdout().flush()?;
    let mut answer = String::new();
    std::io::stdin().lock().read_line(&mut answer)?;
    Ok(answer.trim().to_string())
}

fn restart_command(svc: Services<'_>, target: restart::Target) -> Result<()> {
    let terminal = if std::io::stdin().is_terminal() {
        restart::Terminal::Attached
    } else {
        restart::Terminal::Absent
    };
    let mut ask = |question: &str| {
        ask_line(question).is_ok_and(|answer| matches!(answer.as_str(), "y" | "Y" | "yes"))
    };
    let mut console = restart::Console {
        terminal,
        out: &mut std::io::stdout(),
        err: &mut std::io::stderr(),
        ask: &mut ask,
        hand_over: &mut restart_own,
    };
    let done = match target {
        restart::Target::All(policy) => restart::all(svc, policy, &mut console),
        restart::Target::One(name, on_busy) => {
            let name = infer_name(svc, name)?;
            restart::one(svc, &name, on_busy, &mut console)
        }
    };
    if let (Err(e), restart::Terminal::Absent) = (&done, terminal) {
        svc.store.note(&format!("agent restart: {e:#}"));
    }
    done
}

fn rm_all(svc: Services<'_>, consent: Consent) -> Result<()> {
    let worktrees = svc.layout.scan().context("scanning worktrees")?;
    if worktrees.is_empty() {
        println!("agent rm: nothing to remove");
        return Ok(());
    }
    println!("agent rm --all will remove:");
    for wt in &worktrees {
        println!("  {}", wt.path().display());
    }
    if ask_line("type 'yes' to proceed: ")? != "yes" {
        bail!("aborted");
    }
    let mut failed = 0;
    for wt in &worktrees {
        match remove(svc, &wt.name().session(), consent) {
            Ok(message) => println!("agent rm: {message}"),
            Err(e) => {
                failed += 1;
                eprintln!("agent rm: {}: {e:#}", wt.name());
            }
        }
    }
    if failed > 0 {
        bail!("{failed} agent(s) not removed");
    }
    Ok(())
}

fn ls(svc: Services<'_>) -> Result<()> {
    let (snapshot, warnings) = ops::snapshot(svc)?;
    for warning in warnings {
        eprintln!("agent: {warning}");
    }
    let rows: Vec<[String; 5]> = snapshot
        .entries()
        .map(|(repo, e)| {
            let state = match e.presence() {
                Some(Presence::Live) => "live",
                Some(Presence::Exited) => "exited",
                None => "idle",
            };
            let pin = match e.pin() {
                Some(_) => "pinned".to_string(),
                None => String::new(),
            };
            let path = e
                .path()
                .map_or_else(|| "-".into(), |p| p.display().to_string());
            [
                repo.name().into_owned(),
                e.name().to_string(),
                state.into(),
                pin,
                path,
            ]
        })
        .collect();
    if rows.is_empty() {
        println!("no agents");
        return Ok(());
    }
    let header = ["REPO", "NAME", "STATE", "PIN", "PATH"].map(String::from);
    let widths: Vec<usize> = (0..5)
        .map(|i| {
            rows.iter()
                .chain([&header])
                .map(|r| r[i].chars().count())
                .max()
                .unwrap_or(0)
        })
        .collect();
    for row in std::iter::once(&header).chain(&rows) {
        let cells: Vec<String> = row
            .iter()
            .zip(&widths)
            .map(|(c, w)| format!("{c:<w$}"))
            .collect();
        println!("{}", cells.join("  ").trim_end());
    }
    Ok(())
}

fn exec(svc: Services<'_>, name: &SessionName) -> Result<()> {
    let spec = ops::exec_spec(svc, name, &cwd()?)?;
    let error = spec.command().exec();
    Err(error).with_context(|| format!("running {}", spec.program().display()))
}

/// `agent event <session>`, run by an agent's harness hooks with the hook's
/// JSON payload on stdin. Handled before argument parsing and always exits
/// 0: a failure would surface as a hook error in the agent, and exit
/// status 2 would block what it was about to do.
fn hook_event(name: Option<&std::ffi::OsString>) -> ! {
    let name = name
        .and_then(|n| n.to_str())
        .and_then(|n| n.parse::<SessionName>().ok());
    if let (Some(name), Ok(backend)) = (name, backend(Attachment::Window)) {
        event(backend.services(), &name);
    }
    std::process::exit(0)
}

/// The most of a hook payload that is read. `PostToolUse` carries the whole
/// tool response, which can be a large file, and the hook runs on every
/// tool call. Past this a payload is cut short, fails to parse and is
/// dropped like any other unreadable one.
const HOOK_PAYLOAD_BYTES: u64 = 16 * 1024 * 1024;

fn read_payload(input: impl Read, max: u64) -> std::io::Result<String> {
    let mut payload = String::new();
    input.take(max).read_to_string(&mut payload)?;
    Ok(payload)
}

/// Records a hook's payload as the agent's activity.
fn event(svc: Services<'_>, name: &SessionName) {
    let Ok(payload) = read_payload(std::io::stdin().lock(), HOOK_PAYLOAD_BYTES) else {
        return;
    };
    let harness = match svc.store.record(name) {
        Ok(Some(record)) => svc.harnesses.get(record.harness()),
        _ => None,
    }
    .unwrap_or_else(|| svc.harnesses.default_harness());
    if let Some(event) = harness.event(&payload) {
        let lineage = lineage::of(std::process::id(), lineage::process_table());
        let _ = svc.store.report(name, event.from_lineage(lineage));
    }
}

fn sweep(svc: Services<'_>, paths: &[PathBuf]) -> Result<()> {
    std::thread::sleep(std::time::Duration::from_secs(5));
    let worktrees: Vec<_> = paths
        .iter()
        .filter_map(|p| svc.layout.worktree_at(p))
        .collect();
    Ok(ops::sweep(svc.layout, &worktrees)?)
}

fn chosen_harness<'a>(svc: Services<'a>, requested: Option<&HarnessId>) -> Result<&'a dyn Harness> {
    let Some(id) = requested else {
        return Ok(svc.harnesses.default_harness());
    };
    svc.harnesses.get(id).with_context(|| {
        let known: Vec<String> = svc
            .harnesses
            .all()
            .iter()
            .map(|h| h.id().to_string())
            .collect();
        format!("unknown harness {id} (known: {})", known.join(", "))
    })
}

fn merged(svc: Services<'_>, verbose: bool) -> Result<()> {
    for (wt, branch) in ops::merged(svc)? {
        match (verbose, branch) {
            (true, Some(branch)) => println!("{}  ({branch})", wt.name()),
            (true, None) => println!("{}  (detached)", wt.name()),
            (false, _) => println!("{}", wt.name()),
        }
    }
    Ok(())
}

fn prompt(
    svc: Services<'_>,
    name: &SessionName,
    text: Option<Prompt>,
    file: Option<PathBuf>,
) -> Result<()> {
    let prompt = match (text, file) {
        (Some(prompt), _) => prompt,
        (None, Some(file)) => read_prompt(&file)?,
        (None, None) => unreachable!("clap requires text or --file"),
    };
    ops::inject(svc, name, ops::Injection::Message(&prompt))?;
    Ok(())
}

fn keys(explain: Option<&str>) -> Result<()> {
    match explain {
        Some(key) => {
            println!("{}", agent_tui::probe::explain(key)?);
            Ok(())
        }
        None => agent_tui::probe::run(agent_tui::probe::Options {
            config_path: config_path()?,
        }),
    }
}

fn complete(
    svc: Services<'_>,
    kind: completion::CompleteKind,
    notes: bool,
    repo: Option<&Path>,
) -> Result<()> {
    let notes = if notes {
        agent_core::complete::Notes::Shown
    } else {
        agent_core::complete::Notes::Hidden
    };
    let sources = match kind {
        completion::CompleteKind::Repos => config()?.sources,
        _ => agent_core::config::Sources::default(),
    };
    let cwd = cwd()?;
    let dir = match repo.and_then(Path::to_str) {
        Some(typed) => match paths::typed_path(typed, &cwd, paths::home().ok().as_deref()) {
            Some(paths::Typed::Path(path)) => path,
            _ => cwd.join(typed),
        },
        None => cwd,
    };
    let found = kind.list(svc, &sources, &dir);
    for problem in &found.problems {
        eprintln!("agent complete: {problem}");
    }
    let mut out = std::io::stdout().lock();
    for candidate in &found.candidates {
        writeln!(out, "{}", candidate.line(notes))?;
    }
    Ok(())
}

fn checkout_command(
    svc: Services<'_>,
    branch: &Checkout,
    name: Option<AgentName>,
    repo: Option<PathBuf>,
    frontend: Frontend,
    harness: &dyn Harness,
) -> Result<()> {
    let repo = repo_arg(svc, repo)?.ok_or(ops::Error::NoRepo)?;
    let name = ops::checkout(svc, &repo, branch, name)?;
    attach(
        svc,
        &Attachable::Agent(name),
        Seed::None,
        Some(&repo),
        frontend,
        harness,
    )
}

/// The TUI embeds sessions in its own pane, everything else attaches the
/// terminal it runs in.
fn attachment_for(args: &[String]) -> Attachment {
    if runs_tui(args) {
        Attachment::Preview
    } else {
        Attachment::Window
    }
}

fn main() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    if args.next().is_some_and(|first| first == "event") {
        hook_event(args.next().as_ref());
    }
    let cli = Cli::parse();
    if let Some(Cmd::Session { command }) = cli.command {
        return session::run(command);
    }
    let home = paths::home().ok();
    let editor = Editor::from_env();
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let backend = backend(attachment_for(&argv))?;
    let svc = backend.services();
    let harness = chosen_harness(svc, cli.harness.as_ref())?;
    match cli.command.unwrap_or(Cmd::Tui) {
        Cmd::Tui => agent_tui::run(agent_tui::Options {
            config: config()?,
            home,
            start_dir: cwd()?,
            harness: harness.id().clone(),
            emulator: agent_term::vt100,
            editor,
            backend: Arc::new(backend),
        }),
        Cmd::Keys { explain } => keys(explain.as_deref()),
        Cmd::Repo { repo, headless } => {
            repo_session(svc, repo, Frontend::from_flag(headless), harness)
        }
        Cmd::Completions { shell } => {
            print!("{}", completion::script(shell, &Cli::command()));
            Ok(())
        }
        Cmd::Complete { kind, notes, repo } => complete(svc, kind, notes, repo.as_deref()),
        Cmd::Attach {
            name,
            prompt,
            seed,
            no_prompt,
            repo,
            headless,
        } => {
            let repo = repo_arg(svc, repo)?;
            attach(
                svc,
                &name,
                Seed::from_args(prompt, seed, no_prompt, editor),
                repo.as_ref(),
                Frontend::from_flag(headless),
                harness,
            )
        }
        Cmd::Checkout {
            branch,
            name,
            repo,
            headless,
        } => checkout_command(
            svc,
            &branch,
            name,
            repo,
            Frontend::from_flag(headless),
            harness,
        ),
        Cmd::Rm {
            name: _,
            force,
            all: true,
        } => rm_all(svc, consent(force)),
        Cmd::Rm {
            name,
            force,
            all: false,
        } => {
            let name = infer_name(svc, name)?;
            println!("agent rm: {}", remove(svc, &name, consent(force))?);
            Ok(())
        }
        Cmd::Restart {
            name,
            force,
            all,
            idle,
        } => restart_command(svc, restart::Target::from_args(name, force, all, idle)),
        Cmd::Ls => ls(svc),
        Cmd::Add { path } => add(svc, path),
        Cmd::Forget { path } => forget(svc, path),
        Cmd::Merged { verbose } => merged(svc, verbose),
        Cmd::Dump { name, reading } => dump(svc, &name, &reading),
        Cmd::Plugin { command } => plugin_command(svc, command),
        Cmd::Prompt { name, text, file } => prompt(svc, &name, text, file),
        Cmd::Pin { name } => Ok(ops::pin(svc, &infer_name(svc, name)?)?),
        Cmd::Unpin { name } => Ok(svc.store.unpin(&infer_name(svc, name)?)?),
        Cmd::Exec { name } => exec(svc, &name),
        Cmd::Session { .. } => unreachable!("dispatched before the backend is built"),
        Cmd::Sweep { worktrees } => sweep(svc, &worktrees),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(line: &str) -> Vec<String> {
        line.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn the_tui_embeds_its_sessions_as_a_preview_and_every_other_command_attaches_a_window() {
        assert_eq!(attachment_for(&args("")), Attachment::Preview);
        assert_eq!(attachment_for(&args("tui")), Attachment::Preview);
        assert_eq!(attachment_for(&args("attach fix")), Attachment::Window);
        assert_eq!(attachment_for(&args("repo")), Attachment::Window);
    }

    #[test]
    fn the_detached_message_names_a_command_that_works_in_every_shell() {
        let session: SessionName = "fix".parse().expect("a name");
        assert_eq!(
            detached_message(&session),
            "agent: fix is running. Attach with `agent attach fix`"
        );
    }

    #[test]
    fn only_no_subcommand_or_tui_runs_the_tui_whatever_the_global_flags() {
        assert!(runs_tui(&args("")));
        assert!(runs_tui(&args("tui")));
        assert!(runs_tui(&args("--harness claude")));
        assert!(runs_tui(&args("--harness=claude tui")));
        assert!(!runs_tui(&args("attach fix")));
        assert!(!runs_tui(&args("--harness claude attach fix")));
        assert!(!runs_tui(&args("repo")));
        assert!(!runs_tui(&args("--help")));
    }

    #[test]
    fn every_global_flag_the_cli_defines_leaves_the_tui_a_tui() {
        let command = Cli::command();
        let globals: Vec<_> = command
            .get_arguments()
            .filter(|a| a.is_global_set() && !matches!(a.get_id().as_str(), "help" | "version"))
            .collect();
        assert_ne!(globals.len(), 0);
        for arg in globals {
            let long = arg.get_long().expect("a long flag");
            let mut argv = vec![format!("--{long}")];
            if arg.get_action().takes_values() {
                argv.push("claude".into());
            }
            assert!(runs_tui(&argv), "{argv:?}");
        }
    }

    #[test]
    fn every_subcommand_but_tui_is_a_window_not_a_tui() {
        for sub in Cli::command()
            .get_subcommands()
            .filter(|c| c.get_name() != "tui")
        {
            assert!(
                !runs_tui(&[sub.get_name().to_string()]),
                "{}",
                sub.get_name()
            );
        }
    }

    #[test]
    fn a_hook_payload_is_read_up_to_the_cap() {
        let big = "x".repeat(100);
        assert_eq!(
            read_payload(big.as_bytes(), 10).expect("reads"),
            "x".repeat(10)
        );
        assert_eq!(read_payload(big.as_bytes(), 1000).expect("reads"), big);
    }

    #[test]
    fn the_cli_is_well_formed() {
        Cli::command().debug_assert();
    }

    #[test]
    fn attach_takes_one_kind_of_first_prompt() {
        let parse =
            |args: &[&str]| Cli::try_parse_from(["agent", "attach", "x"].iter().chain(args));
        assert!(parse(&["--no-prompt"]).is_ok());
        assert!(parse(&["--seed", "f"]).is_ok());
        assert!(parse(&["--prompt", "hi"]).is_ok());
        assert!(parse(&["--prompt", "hi", "--seed", "f"]).is_err());
    }

    #[test]
    fn checkout_takes_a_branch_or_a_pull_request_link() {
        let target = |arg: &str| match Cli::try_parse_from(["agent", "co", arg]) {
            Ok(Cli {
                command: Some(Cmd::Checkout { branch, .. }),
                ..
            }) => Some(branch),
            _ => None,
        };
        assert!(matches!(
            target("https://github.com/acme/api/pull/482"),
            Some(Checkout::PullRequest(pr)) if pr.number == 482
        ));
        assert!(matches!(target("feature/x"), Some(Checkout::Branch(_))));
        assert_eq!(target("https://github.com/acme/api/issues/5"), None);
    }

    #[test]
    fn headless_prints_a_line_per_argument_and_refuses_one_with_a_line_break() {
        let session = "fix".parse().expect("parses");
        let lines = |args: &[&'static str]| {
            headless_lines(
                &session,
                Path::new("/w/it's here"),
                args.iter().map(OsStr::new),
            )
        };
        assert_eq!(
            lines(&["/bin/agent", "a b", "$x'"]).expect("prints"),
            "headless_session:fix\nheadless_cwd:/w/it's here\n\
             headless_arg:/bin/agent\nheadless_arg:a b\nheadless_arg:$x'\n"
        );
        assert!(lines(&["two\nlines"]).is_err());
    }

    #[test]
    fn attach_takes_a_repo_session_name_that_no_agent_could_have() {
        assert!(matches!(".config".parse(), Ok(Attachable::Session(_))));
        assert!(matches!("fix-login".parse(), Ok(Attachable::Agent(_))));
        assert!("-x".parse::<Attachable>().is_err());
        assert!("a b".parse::<Attachable>().is_err());
    }
}
