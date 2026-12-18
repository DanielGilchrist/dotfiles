# agent

A Rust workspace that runs coding agents in git worktrees, one zellij session per agent, behind a ratatui TUI and a CLI. User-facing behaviour is documented in the user docs (currently `~/.config/docs/parallel-claude.md`). The UI and interaction design is [docs/design.md](docs/design.md). This file covers the code.

Type-driven design comes first. Every invariant the code relies on lives in a type, so the wrong call doesn't compile. Then responsiveness: the UI thread never waits on git, a process or the filesystem. Then harness independence: Claude Code is one harness, zellij is one session host, and the core knows neither.

## Definition of done

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
```

All three must pass. After a change the user will run, also run `./install.sh`, so the installed `agent` is the one they get.

Every crate sets `[lints] workspace = true`: `unsafe_code` is forbidden and clippy pedantic warns. Lint levels live only in the root `Cargo.toml`. Never add `#[allow]` or `#[expect]` in source, with or without a reason (see Lints are met, not silenced).

A bug fix ships with a regression test verified to fail without the fix. Run it against the unfixed code and see it fail before calling it done.

A change to what the user sees updates, in the same change, `docs/design.md`, the user docs and the `BINDINGS` table in `crates/tui/src/keymap.rs`. The help and the footer read that table, so a key missing from it is missing from both.

## Tools

```sh
./install.sh                                                  # cargo install into ~/.local/bin/agent
cargo run -p agent --example harness -- <bin> [steps...]      # run a binary in a pty, steps: wait:<ms> keys:<text> dump:<label> raw:<file>
agent dump <name>                                             # print an agent's screen with ANSI styling
```

Session layouts record `~/.local/bin/agent` (`agent exec`), so install with `install.sh` and never point a session at a `target/` build.

Never run the TUI or the harness example against the user's zellij server. The TUI previews the selected live session, which attaches a client and shrinks the user's view. Every run sets all of these and runs from inside a scratch repo:

```sh
export ZELLIJ_SOCKET_DIR=$(mktemp -d /tmp/zj.XXXX)    # short: zellij refuses socket paths over 103 bytes
export XDG_STATE_HOME=<scratch>/state
export AGENT_RUNTIME_DIR=$(mktemp -d /tmp/ar.XXXX)  # short: unix socket paths are limited to ~104 bytes, and a host's sockets live here
export AGENT_WORKTREES=<scratch>/worktrees
unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
```

Zellij's resurrection cache is still shared, so the user's exited sessions show up. Never press `⏎` on one. Tear down by killing and deleting the throwaway sessions by name, with `ZELLIJ_SOCKET_DIR` set in the same command. Never `zellij kill-all-sessions`, which is one unset variable away from the user's server. Then remove the socket and scratch directories.

Never `git stash`, `git checkout`, `git reset` or `git clean` in a tree other agents may be working in.

## Architecture

The pipeline is: discover repos, worktrees and sessions into a `Snapshot`, read each agent's `Activity` from the reports its harness sends through `agent event`, then let the TUI show the fleet and turn keys into effects that the ports carry out. Everything is under `crates/`.

- `core` (`agent-core`): the domain and the ports, with no I/O of its own beyond `process` helpers. `editor` parses `$EDITOR` into an `Editor` and builds the command that opens a `Target` (`Dir`, `File` or `Line`) in a working directory. `complete` is what a shell offers for a word: `Word` (text with no control character), `Candidate`, `Completion`, and `agents`, `branches`, `repos` and `harnesses`, which read the cheapest accurate source (directory listings, store files, the host's session list, git refs) and bound each slow one by `SOURCE_BUDGET` through `bounded`. `ports` holds the traits adapters implement: `Vcs`, `Forge`, `SessionHost`, `ClientControl`, `Harness`, `Harnesses`, `Store`. `ops` holds the use cases over `Services` (borrowed from a `Backend` of boxed ports): `snapshot`, `plan`, `create`, `attach`, `checkout`, `plan_removal`, `remove`, `plan_restart`, `plan_restarts`, `restart`. `ops::removal` plans a removal as a `Survey` of the worktree taken through the ports: its head, its own `WorktreeLoss`es (uncommitted files, commits on no branch) and `Option<Several<DoomedBranch>>`, the branches `Vcs::created_branches` names (`Doom::Created`) and the head branch unless `Vcs::branch_age` proves it older than the worktree (`Doom::Head`, since expired reflogs prove nothing), less origin's default branch and any branch another worktree has checked out, each with its `Doom` and `BranchLoss`. `RemovalPlan::hazards` and `worktree_hazards` are projections of it into `Hazard`s, never stored. `exec_spec` asks `Store::scratch` for the agent's scratch directory, passes it to the harness in `LaunchCtx::scratch` (Claude adds it to the directories it may write) and sets it as `TMPDIR` in the spec, and nothing else of the environment. A scratch directory that can't be made is noted and the launch goes on. `several` holds `Several<T>`, a collection built non-empty. `model` holds `Snapshot`, `Entry` and the proof types `Running` and `Startable`. `activity` is the state machine `Activity::next(previous, reported, now)` over `State` (`Idle | Working | Delegating | Done | Failed | Interrupted | Exited`). A launch is not work: `Session::Launched` makes the agent `Idle`, and `Activity::boot(now)` (`Boot::Launching` or `Boot::Starting`) says when the session is still coming up, which `hold` and the card's `AgentStatus::Starting` both read. A subagent's `Liveness` is its recorded status as of a moment, `Lost` when it has gone quiet and has no question open, so `Activity::liveness(id, now)` and `Activity::running(now)` take the time and its status and `heard` are private. Background commands (`BackgroundCommands`, from `CommandListing::Listed` in a `Finished`) outlive prompts, failures and interrupts, are replaced by each listing (`CommandListing::Unknown` leaves them), are cleared by a launch, a start or an end, and never change `State`. The TUI reads them for a live session only, through `Model::commands`, which cards, the status row and [2] all call. `core::visible` is the one rule for what shows (`has_visible`), applied by `CommandLine` and `TaskId`, which can only be made through it (including when read from a file, where a bad one drops only the commands). Core can't see terminal escapes, so `agent-term` applies the same rule to the cleaned text (the TUI draws it, the CLI prints it): a `ShownName` is only built from non-empty printable text (the command's first line that shows, else its id), and a command with no such name is left out of `Model::commands`, so it is never drawn or counted on a card or in [2]. A restart is the exception: it counts every command (`CommandsShown`'s `Remainder`), because the user must know how many it may stop even when a name can't be shown. [2] is one value, `Model::activity_list` (`ActivityList`: the subagents, `Option<Commands>` non-empty, and the cursor as a `Spot` found once while it is built), which drawing, hover, moves, `n of m` and the hit rows (`ActivityHit`, addressing a row by `ActivityRow`) all read, with no index that has to line up with a line. The scroll [2] was drawn at is a `FirstLine` in `Areas`, not derived from the hits, since the heading is a line no hit stands for. `ActivityRow::Subagent` and `Command` carry their agent, so a stored row can't resolve against another agent's list. `hold_activity_row` is the one rule that keeps the subagent or command under the cursor after its listing drops it (a `HeldCommand` in the agent's `Tracked`, in its old slot) and forgets every other held row, and it puts a stored command row back on the activity once neither the listing nor the hold names it. `Gist::Commands` is the second line of an idle card. What a command has printed is read off the UI thread by `Harness::command_output` through the `OutputReader` queue keyed by agent and `TaskId`, and kept in the agent's `Tracked::command_outputs` as an `OutputWatch` (`tui/src/output.rs`): its `Request` says when it was asked (`Waiting` from the `first` unanswered `Ticket`, made again after `OUTPUT_STALLED`, then `Answered` with the time of the answer and whether the command was listed), `hear` drops an answer older than `first` and says whether a failure is new and how the document's rows `Moved`, and the last good `Read` stays through a failed one. `Shown` holds the sanitised lines (`agent_term::output_lines`) and `Wrapped` their rows at [0]'s width and where the `Output` heading is, fitted by `settle` so a draw only reads them and an answer's effect on a paused scroll is known without one. `ops` brackets the launches whose outcome it sees (`start` and `exec_spec`) with a `LaunchMark` from `mark_launch`, and `LaunchMark::settle` is the only way to finish one: it ends the record when the launch failed. A resurrection (`mark_resurrection`) only marks, last, after everything that can fail, since the attach runs after `ops` returns and `exec_spec` ends the record if the launch then fails. A failed mark write doesn't stop `exec_spec`. A harness with no interrupt event says so in each report (`InterruptSignal::Transcript`), and `Harness::interruption` reads its transcript. What the read concludes is applied under a proof (`Going` or `Stopped`, made only by `Activity::going` and `Activity::stopped`) that the activity hasn't had a report since, through `Activity::interrupted` and `Activity::resumed`. `Activity::hold` says when typed text could land in a menu or nowhere (asking, booting, ended), and `ops::inject` refuses with `Error::Held` under it, so the TUI's worker and the CLI type now or type nothing. What it types is an `Injection` (`Message(&Prompt)` or `ImagePaste`, the harness's own `Harness::paste_image` bytes), never a control byte inside text. Nothing waits to be sent later. What the user has written for an agent is its `Compose` in `Tracked`, `Editing` or `Sending` under the `Ticket` the worker answers for. `names` parses `SessionName`, `AgentName`, `BranchName` and `Prompt`. `NameLimit` is the host's session name limit, from `SessionHost::name_limit`. `NameLimit::admit` turns a `SessionName` into a `HostName`, which records the limit it was admitted under and is the proof `SessionHost::create` takes. `HostedWorktree` and `HostedRepo` admit a checkout's own name, and every `Startable` and new worktree holds one. A worktree over the limit is still listed and removable, as `Hosting::Unhosted`, and its entry is `EntryState::Unhostable` instead of startable. `paths` holds `RepoRoot`, `AgentWorktree` and `Layout`. `config`, `theme` and `actions` parse `config.toml`. `keyspec` holds `KeySpec`, a key as the config names it (`Ctrl(Control)`, `Alt`, `Function`, or `Kitty(KittyKey)` for the keys a legacy terminal can't tell apart or send), parsed once and plain data. `config::Keys` holds `nav` as a `KeySpec` and the two agent chords as a `Binding` (`Off | On(KeySpec)`, parsed from `none`/`off` or a spec), per `KeyField` (`ALL`, `binding`, `with_hop` and `reset` are exhaustive matches, so a new field must be added to each, and nav can't be `Off`). `ensure_distinct` refuses two fields with one key over `Keys::bound`, and parsing refuses a chord equal to `Keys::escape_hatch`. `Keys::reset` is a field's fallback: nav's default, or `Off` for a chord. In `agent-tui`, `keyspec::Sendable` is the only thing that matches key events: `Sendable::resolve(Keys, Keyboard)` replaces any key a `Legacy` terminal can't send through `Keys::reset` and keeps the `Fallback`s it made (`using` is a `Binding`), which the startup `StatusKind::Warning` and the help list (any other status replaces a warning), `Sendable::escape_hatch` (from `Keys::escape_hatch`) is `ctrl-]` as a second way out of AGENT unless the nav key is a Ctrl-C0 spec, `Sendable::hopped` names the chord that is on and matches a key event, the keymap's `Spelling` spells `{nav}`, `{prev_agent}` and `{next_agent}` and drops a placeholder for a key that is off, and `Sendable::pressed` matches exact modifiers with Shift folded into the character, taking the `Ctrl+4`-`Ctrl+7` legacy digits only in `Legacy`. `discover`, `naming`, `process`. `testing` holds the in-memory ports (`FakeVcs`, `FakeForge`, `FakeHost`, `MemStore`, `FakeHarness`), and `activity::testing` the builders for an `Activity` that need its private fields (`with_commands`), both behind the `testing` feature.
- `harness` (`agent-harness`): `Claude` implements `Harness`, `Registry` implements `Harnesses`. Everything Claude-specific lives here: the launch command and its hooks, `CLAUDE_CODE_TMPDIR` set to `LaunchCtx::scratch` so Claude Code's own temporary root (`claude-<uid>/<project>/<session>/` with command output, images and its scratchpad) lives in the agent's scratch directory and goes with it, resuming, transcript parsing (`transcript`, `activity`), `Conversation` (the session ids a conversation has run under and which holds the messages, followed through `continued-in` records, cached per chain by `Chains` until a transcript in it changes) and the background session registry (`background`: `Survivor`, found by session chain, directory and process start, attached or stopped by `JobId`). `output` holds `OutputFile` (the opened, fstat-checked handle of a path from the transcript: resolved under the task output directory, named for the task, owned by the running user, a regular file, opened without following a link or waiting on a pipe, and the only thing `tail` reads) and `Locations` (which records of the transcript and its subagents' name where a command writes: what each session's transcripts were searched up to and the paths they announced are kept together per session behind its own lock, so a second request for it waits and goes on, only what grew is read, a bounded amount per request, and `Searching` says there is more; `core::visible` holds the table of characters that print nothing, split into hidden ones, which `agent_term::printable` drops, and blanks, joiners and marks on a letter, which it keeps), behind `Harness::command_output`, which first finds the file by name in the agent's project under the task roots (`find_in_tasks`, remembered by `TaskFiles`, since a task id is unique and Claude Code names the directory after the session its process started under) and only then through the transcripts, and answers a `CommandOutput` (`Unlocated | Gone | Empty | Tail(OutputTail)`, a tail non-empty by its constructor and carrying its `Cut`, where in the file it starts and when it last changed). `Harness::survivor` is the port to it and answers a `Lookup`: a `Survivor` that carries its own `Stop`, a process that is alive but not stoppable yet (`NotYet`, Claude still shows it as interactive), or nothing. `Claude` finds the process through the registry (by the chain of the transcript the hooks named and the resumable one), stops it with `claude stop`, verifies by pid and start time that it is gone, and falls back to SIGTERM on the verified pid. `stopping` holds that logic over an injected `Processes`, so no test signals anything.
- `git` (`agent-git`): `Git` implements `Vcs`, `GitHub` implements `Forge` through `gh`. `reflog` is the rule behind `created_branches`, as pure functions over parsed reflogs: HEAD's `Arrival`s on branches in the worktree's own HEAD log (the first entry, with no subject, is the worktree's birth, named by the first move off it or by the current head, and a rename of the checked-out branch carries its arrivals to the new name), and a branch is created there when its own log starts with `branch: Created from` at the commit of one of those arrivals, at most `SAME_COMMAND_SECS` before it. `reflog::age` is the rule behind `branch_age`: a branch is `PredatesWorktree` only when the HEAD log still starts with the birth and the branch's own log has an entry more than `SAME_COMMAND_SECS` before it. `tests/removal.rs` runs removal over real git with the other ports faked, with times set through `GIT_COMMITTER_DATE`. `branch_pull_requests` asks `gh api graphql` (`{owner}`/`{repo}` filled by gh from the repo's remote) for the given branches in chunks of `BRANCHES_PER_QUERY`, one aliased field per branch (`BranchQuery`): `pullRequests(headRefName:)` for a head branch, `pullRequest(number:)` for `pr/N`. It keeps the candidates whose `local_branch` is the asked branch (so a fork's PR from a same-named branch doesn't count), prefers the open one, else the newest, and tolerates only `NOT_FOUND` errors (a `pr/N` GitHub doesn't know). A failure is sorted into an `Unlisted` kind (no tool, not hosted, unreachable, unreadable) so the TUI can say each kind once. `Git::trunk` is origin's default branch, which `ops::branch_pull_requests` leaves out of the ask.
- `zellij` (`agent-zellij`): `Zellij` implements `SessionHost` and `ClientControl`. Everything zellij-specific lives here: layouts, session listing, client discovery.
- `host` (`agent-host`): the wire protocol of the planned native session host (design in [docs/host.md](docs/host.md)), with no socket or process code of its own. Each direction has two stages with a frame type each, so a frame from the wrong stage is an unknown tag: `Hello` then `Command` from the client, `Greeting` then `HostFrame` from the host. `Role` holds the fields only its variants have (`Window` and `Preview` a `TermSize` and colours, `Watch` a `Purpose`). `Standing::admit(Command)` returns an `Admitted` holding only the calls that standing has (`OwnerCall`, `WatcherCall`, `ControlCall`) or a `Forbidden`. Byte fields are `Payload` (at most `MAX_PAYLOAD`) and listings `ClientList` (at most `MAX_CLIENTS`, sent with no count), so a frame built from the types encodes under `MAX_FRAME` (1 MiB). `Decoder<F>` reads only what the frame in progress is missing, so it never over-reads or reserves from an announced length, and an error consumes it. `read_frame` and `write_frame` serve blocking streams, and `ExitStatus::from_pty` is the boundary from `portable-pty`. Depends on `agent-core` only (`Pid`, `Rgb`, `TermSize`).
- `session` (`agent-session`): the native session host and its raw client (design and limits in [docs/host.md](docs/host.md)). Depends on `agent-core`, `agent-host` and `agent-term`. `paths` holds `RuntimeDir` (where a runtime directory is wanted), `Runtime` (one checked to be a real directory of ours, made only by `RuntimeDir::open`), `SocketPath` (made only by `Runtime::socket`, so it fits `sockaddr_un` and sits under a checked directory) and `HostFiles` (the record and log in the state dir). `record` has `HostLock`, the exclusive `flock` a host holds on its record for its life (opened close on exec), `HostRecord` (the pane command, rewritten in place) and `probe` (`Live`, `Dead`, `Unrecorded`). `peer` reads a connection's uid and pid and `PeerPolicy::admit` is checked before any byte is read. `environment` is `ChildEnvironment`, the typed policy for the program's environment. `ledger` is a `vte` parser that tracks what `vt100` doesn't serialise and says what a byte did that can't wait for the end of its chunk (`Event`), `screen` is the `Screen` trait the host needs of an emulator and `Vt100Screen`, its one implementation, which builds replays and snapshots. `egress` is the only reader of the program's output: `Parser` finds where each sequence ends and `Class::verdict` (an exhaustive match) says whether it is forwarded, answered or dropped, and `Egress` hands the clients, the screen and the ledger only what it forwarded, so what the host tracks is what clients are shown. `answer` builds the replies to the queries it found, from the screen and the ledger. `seating` is the pure ownership rules over what the host keeps for each client (`Seating<A>`, one entry per client, a `Place` that holds the size only where one is meant): `Seating::join`, `claim`, `resize` and `leave` return a `Change` (`Takeover` or `Succession`, never both) (who was demoted, who was promoted, the pty size to apply), so ownership can't change without the host being told. `host` is the process (`serve`), `client` the raw client (`attach`, and `run` for a terminal or pipes: `DetachKey` and its `Scanner`, `Outer`, the terminal as seen from what was written to it), `daemon` makes a process a host (`setsid`, standard streams to `/dev/null`) and `spawn` starts one and waits for the `R` it writes on a pipe once its socket is up and its program runs (or the `E` and reason when it can't). `testing` (feature `testing`) has `Sandbox`, `Conn` and `screen_differences` for tests that run a real host in a temporary directory.
- `native` (`agent-native`): `Native`, a `SessionHost` and `ClientControl` over `agent-session` (records and locks say what exists and runs, a `Control` connection types, snapshots, lists clients, detaches and kills, and a window is a `Window`-purpose client that isn't the caller's, a TUI's or a preview, carrying a `WindowHandle` that names its host's client), and `Hosts`, the router over `Zellij` and `Native`. A session's owner is found by liveness, zellij's live session first, then a live native host, then a record alone, and two dead twins go to `[host] kind`, which is also where new sessions and the name limit come from. A host that can't say makes the call fail (`Result<HostKind, HostError>`), only `attach` falls back. With no native state it is a pass-through to zellij. `listing` reports names live in both as `Warning::Doubled` and a native host it couldn't read as `Warning::HostSkipped`; `kill` stops every host that runs the name and `create` removes the other host's dead twin, so a restart migrates. Each host names the caller's own session (`SessionHost::own_session`), so `Backend.own` is right inside either kind of session. The adapters' tests that need a real host live in `crates/agent/tests/native.rs`, since they start the built `agent`.
- `places` (`agent-places`): `Processes`, a scan of the process table (`scan_shared` hands one scan to the adapters of a look for 300 ms), and `place_of`, the nearest ancestor of a client that names a `Place`. Shared by the zellij and native adapters. Its tests build tables with the `testing` feature.
- Planned, not built: the rest of the native session host replacing zellij, in phases ([docs/host.md](docs/host.md)): resync for slow clients (P2c). The clients (P4) are built: `SessionHost::attach` and `create` take an `Attachment` (`Window` for a person's terminal, with the `[keys] detach` key, or `Preview` for the TUI's pane, `--as preview --detach-key none`) that `Backend::attachment` and `Services::attachment` carry, `screen` takes an `Extent` (`Visible` or `Scrollback`, the host's `Snapshot { scrollback }`) and a `Rendering` (`Styled` or `Plain`, the host's `Snapshot { style }`), `agent dump --scrollback [--plain]` and the TUI's `E` (a `Job::ReadScrollback` on a worker) read it, and the hidden `agent plugin live|argv|choice` with `agent prompt` is what the nvim plugin drives, through the router. `zellij` stays the default host (`[host] kind`) until a phase says otherwise.
- `store` (`agent-store`): `FsStore` implements `Store` over the state directory. Scratch directories are `scratch/<session>` under it (mode 0700). `Store::remove_scratch` takes an `AgentName`, a single safe path component, and `scratch` refuses the session names `.` and `..`. `Store::existing_scratch` finds one without making it, so `ops::command_output` (the agent's scratch directory, then `/tmp` for agents launched before scratch directories, are the roots `Harness::command_output` looks under) can't bring one back after removal.
- `term` (`agent-term`): a pty and a vt100 `Emulator` behind `Terminal`, whose `pump` also hands back the `OSC 52` clipboard writes the program made (`Pumped::clipboard`, `ClipboardWrite`, found by a scanner that survives split reads, under the host's `CLIPBOARD_SELECTIONS` and `CLIPBOARD_LIMIT`) and whose `catch_up` drops those queued while the terminal was lent, `spawn_hosted` (a program in a pty with exactly the environment it is given, for the session host, which renders nothing), `area_size` (a `Rect` to a `TermSize`, which lives in `core::size`), key and mouse encoding, `hand_over`, the only way to hand this process's terminal to another program (the TUI's editor and interactive actions, the CLI's prompt editor and `zellij attach`): when the terminal's foreground is ours it runs the program in a process group of its own (`Group`), lends it the foreground (`Foreground::lend` makes a `Lent`, which `Lent::take_back` ends), resumes it whenever it stops and reports how it `Ended`, `strip_escapes`, which removes escape sequences from text that is about to be shown (the session host's `egress::Parser` is the one reader of what a program prints to its terminal, and the `vte` and `vt100` parsers read only what it forwarded), `printable` and `truncate_end`, and what a background command is called on a screen (`ShownName`, `CommandsShown`), so the TUI and the CLI name commands the same way. Depends on `agent-core`.
- `tui` (`agent-tui`): the TUI. Depends on `agent-core` and `agent-term` only.
- `agent keys` is `tui::probe`. `decode::Decoder` is a port of crossterm's byte-at-a-time key parser that keeps each key's bytes (`RawKey { bytes, event }`, no event for what a spec can't name), waiting `ESC_WAIT` on a lone Esc, and a test runs crossterm's real parser in a pty to compare them. `classify` turns a `RawKey` and the `Keyboard` into a `Verdict` (`Usable`, `Collides`, `Ambiguous`, `Composed`, `Unsendable`) by taking the `KeySpec::on_character` or `KeySpec::function` candidates for the event and keeping the one `Sendable::pressed` matches. `known` is the one table of keys other programs use, as `Claim`s weighted `Common` or `Rare`, grouped into a `Collision`, from memory and marked so. `session` is the conversation (`Session::press`) and none of these read a terminal. `Guard` restores raw mode and the kitty flags on exit and panic through `restore_on_panic`, and asks for `REPORTED_KEYS`, the flags the TUI pushes. SIGTERM and SIGHUP don't restore them (no handler without `unsafe`). `KeySpec::written` and `KeyField::assignment` are the config text. `Hint` and `Store::hint_shown` / `mark_hint_shown` keep one-time messages: `hint::KeysHint::at_startup` reads the marker with the startup state, `hint::announce` sets the status from `Spelling` and returns `Job::MarkHint`, and `Config::keys_table` says whether the config had a `[keys]` table.
- `agent`: the binary. `completion` holds `CompleteKind` (what the hidden `agent complete <kind>` lists), `Glue` (the typed per-shell script appended to clap's output by `agent completions <shell>`) and `Grammar` (the value flags and `--repo` subcommands, read from clap), and leaves hidden subcommands out of the generated scripts. Parses the CLI with clap, `session` holds the hidden `agent session host` and `agent session attach` (the native session host and its raw client, `--start` on the client resurrects an exited session from its record), `restart` holds the `agent restart` command over a `Console` (terminal or not, output, questions, and the hand-over of its own session), handles `agent event` before clap, and is the only place that builds a `Backend` from concrete adapters. The environment is read once at startup (`Layout::from_env`, `FsStore::from_env`, `Colours::from_env`, `Editor::from_env`, `XDG_CONFIG_HOME`, `HOME`).

The TUI is an Elm loop (`crates/tui/src/lib.rs`, `event_loop`):

```
input thread ─┐                                   ┌─▶ Runtime::apply ──▶ Workers (threads) ──┐
workers ──────┴─▶ Msg ──▶ update(&mut Model) ──▶ Vec<Effect>                                │
                              │                                                             │
                           settle                                                         Msg
                              │
              view::draw(&Model) ──▶ Drawn ──▶ update::drawn
```

- `model`: `Model`, the whole state. `Pane`, `Connection`, `Peek`, `Watcher`, `Overlay`, `Load`, `Ticket`, `Moment`. `View` is [1]'s tab and `Tab` its tag, which `[` and `]` cycle. `View::NeedsYou` holds its `Inbox`: the rows taken when the tab was entered, to which `Model::settle` appends agents that come to need you, so no row moves or leaves while it shows. No other tab's listing depends on whether an agent needs you, so an agent's state never moves the cursor or the tab.
- `update`: `update(m, msg) -> Vec<Effect>`, `tick_at(m, now)`, `settle`, `drawn`. Every decision is made here. `Effect` describes work, `Background` is what a new connection starts.
- `worker`: `Msg`, `Job`, `Workers`, and `Queue<K, V>` serving keyed requests on thread pools.
- `view`: `draw(frame, &Model) -> Drawn`. `view/sidebar.rs` draws [1], [2] and [3], `view/page.rs` and `view/log.rs` draw [0] when it reads a document.
- `keymap`: `BINDINGS`, the one table of NAV and peek keys, and `Situation`, what the labels depend on.
- `palette`: the `[theme]` resolved against the terminal into a `Palette`.
- `document`, `log`, `review`, `tree`, `touched`, `track`: what [0] reads, a log's entries and cursor, diff lines and drafted comments, [3]'s rows, the files an activity touched, and `Tracked`, everything kept per agent.
- `marks`: an agent's `Mark` lives in its `Tracked`, so it goes with the agent, and `forget_gone` clears it once the snapshot stops listing it. `Model::marks` is the non-empty `Marks` (`Several<SessionName>`) in snapshot order, and every bulk action takes one. `Broadcast` is the bulk send (`Editing`, or `Sending` waiting on a ticket per agent until each answers), `Gathering` collects a plan per agent for `r` and `D` before the one `Bulk` confirmation (`Confirm::MarkedKills`, `MarkedRemovals`, `MarkedRestarts`). `update::marks::bulk_key` takes `s`, `r`, `d` and `D` while anything is marked, before the panels' keys.
- `switcher`: what the switcher finds an agent by (`SearchField`, each with a rank and a matcher, read from a `Searchable`), its rows (`SwitchRow`: an agent, a linked PR whose branch is being found, or a checkout offer), the overlay's state (`Switcher`, its query and the `HeadLookup` for a linked PR no list has) and `PullIndex`, the pull requests of each repo's agent branches (`BranchPullRequest`, with its `PullRequestState`) with when and for which branches they were asked, so a repo whose agents' branches changed is asked again (`PullAsk`), and which failure kinds were already said.
- `fixtures` (tests only): models built the way discovery builds them.

### Invariants

- `core` names no harness, no session host and no terminal. A Claude hook name, a zellij flag or a wezterm variable in `core` or `tui` is a bug. Terminal-specific behaviour is user config (`terminal_event` actions).
- A host's limits are capabilities of its `SessionHost` adapter. Zellij declares its own session-name limit (its socket path budget), and `core` and `tui` speak of "the session host's limit", in code and in UI copy, never of zellij.
- `tui` reaches the world only through `Backend` on worker threads. It never imports `agent-git`, `agent-zellij`, `agent-harness` or `agent-store`.
- A session is killed only through a `Running`. `Running::new` is private to `agent-core`, and `Running::for_testing` (behind the `testing` feature, so only test builds of other crates) is the one way past it, used by adapter tests that kill a session they made, so outside it a `Running` comes only from `Entry::running(own)` or a `RemovalPlan`, and the TUI can never kill its own session. A worktree is removed only through an `Approved`, which only `RemovalPlan::approve` or `Hazardous::force` builds. `remove` kills the session, then takes the `Survey` again before moving anything (the reflogs that name the branches go with the worktree's admin dir when it is pruned) and refuses with `Error::Changed` when the head or the set of branches to delete differs from what the user saw, and, for a clean approval, with `Error::Hazards` when anything could now be lost. It deletes exactly the planned branches, then the agent's scratch directory, each failure a warning that doesn't stop the rest. `plan_removal` returns `Planned::Own` for the caller's own session (`Services::own`, read once at startup), which has no `approve`, so `remove` is never handed a removal of the session it runs in.
- An agent is restarted only through a `Restart`, which only a `RestartApproval::Free` (nothing to stop) or `WouldStop::force` (the user saw what it would stop) builds. What it would stop is a `Stops`: the activity, the background commands the harness runs, or both, never neither, held once by the `WouldStop` and by the `Restart` the user agreed to, so an idle agent with commands is a `WouldStop` too and `Error::WouldStop` carries the same `Stops`. `ops::restart` plans and rechecks with one rule (`would_stop`, over a `Seen` that says where the harness process was looked for, so an exited agent with no process carries no commands) and refuses a restart that would stop more than the user was shown: a new kind of stop, or a command that wasn't listed. Core carries every command (`BackgroundCommands`, so the count is honest); `agent-term`'s `CommandsShown` names the first few that print something once cleaned and counts the rest (`Remainder`), for both the TUI and the CLI. `plan_restart` returns `Planned::Own` for the caller's own session, which has no approval, so a restart never kills the session it runs in. `ops::restart` fixes the order: recheck what it would stop before touching anything, kill the session and wait until the host stops listing it, stop the harness's process and wait until it is gone, then start with the launch marked until the session shows. The restart thread's answer follows a fresh snapshot on the same channel, so the model sees the session before it hears the restart finished.
- The pane's client is a `Connection { mode, id, .. }`. A read-only view is a `Watcher`, owned by the peek float (`Peek::Watch`, `WatchView::Watched`), so closing the float ends it. A `Peek::Pane` has no name of its own and shows the pane's session, so `Model::set_pane`, the one writer of the pane, closes it when the pane moves to another session or empties. Only a `Connection` takes keys and has a `ClientId`, so a watcher can't be mistaken for the TUI's own client.
- Only `⏎`, `i`, the nav key in NAV and the `focus_right` chord (which call `activate` with `⏎`'s own intent, through `enter_selected` for the last three) enter AGENT (`update::enter`, reached through `activate`, or through `connected` with an `Arrival` whose `Landing` is `Enter` or `MoveHere`). `Arrival`'s fields are private to `model`, and only `Model::arrival` builds one, so no other code can start AGENT mode. Everything else that targets an agent calls `select`, which previews in NAV. What `⏎` or `i` asked for waits in the pane, as a `Checked` (`Preview`, `Enter`) on `Checking` and a `Landing` (`Preview`, `Enter`, `MoveHere`) on `Connecting`, each carrying the `Seat` (the panel that had the keys) it was asked from, and is the only carrier: `Effect::Attach` and `Effect::Connect` hold no intent. `Model::settled` (after the check) and `Model::arrival` (when the client arrives, called by `Runtime::connect`) keep it only while the user is still on that agent's row, in the same `Seat`, with no overlay and no peek, else `Preview`. `Pane::downgrade_to_preview` makes a later `select` of the pending agent win. `activate` takes an `Entering` (`Enter` or `MoveHere`), so a preview can't be passed to it, and `select` and `activate` share `focus_on`, which closes overlays and sets the cursor, with `target` refusing a session that is still starting, is this TUI's own or is restarting (`admit`).
- The always-on chords are `KeyField::FocusLeft`, `FocusRight` and `Actions` (`KeyField::CHORDS`), `Binding`s that default to `Off`. `update::chord_pressed` matches them in `on_key` after overlays, so they do nothing under an overlay, the send box, a form or the switcher, and only when no peek is open. In AGENT they are never forwarded to the pty. `focus_left` is `back_to_nav` (the panel in `Model.panel` is already the one the keys were entered from) or `Panel::leave_document`, `focus_right` is `activate` from [1] or `open_document` from [2] and [3], and `actions` is `open_actions`, the same function `x` calls, so it neither enters nor changes the mode. Nothing here touches `Pane` or `Landing`.
- `Model.clock` is the one clock. Whatever delivers a message sets it. Nothing calls `Instant::now` or `SystemTime::now` outside `Moment::now` and tests.
- `settle` runs after every message and tick, so `view::draw` only reads. `Drawn` is the draw's one write-back, applied by `update::drawn`.
- The runtime creates resources `update` can't (a `Terminal` spawns a process) and hands them back through an update function: `Runtime::connect` installs the connection only while `Pane::awaiting(ticket)`, then calls `update::connected`.
- A session host runs only while it holds the `flock` on its record. A `SocketPath` exists only under a `Runtime`, and a connection is read only after `PeerPolicy::admit`. At most one client owns a session and only the owner sizes it, and `Seating` is the only thing that changes who does. A command is acted on only through `Standing::admit`, so a watcher's handler has no input arm. Nothing in the program's output controls the host.
- Update this section in the same change that changes the shape.

## Comments

A comment explains a non-obvious why. A `///` doc comment may also state a contract the signature can't express: units, ordering, when it's called, what a failure means. A doc comment that only restates what an item is isn't allowed, and existing ones are pruned when their code is touched. If code needs a comment saying what it does, rename or restructure it until it doesn't. Comments in the examples below are teaching notes.

UI copy (status messages, errors, help text) and docs say what happened or what a key does in the fewest words, with no clauses joined by `;` or a dash. Exact wording for surfaces is in `docs/design.md`.

```rust
// Bad: says what the name and the signature already say
/// Asks for git facts about an agent's worktree.
pub fn inspect(&self, name: SessionName, worktree: PathBuf, events: Option<u64>);

// Good: states what the signature can't, and who relies on it
/// A request still waiting for `key` is replaced and never answered.
/// `Documents` relies on it: its answer to the newer request drops the
/// older ones for the same slot from `requested`, which would
/// otherwise wait forever.
fn request(&self, key: K, value: V);
```

## Principles

Every bug a reviewer finds gets one question first: what representation makes this unrepresentable? A fix of the form "call the right accessor" or "add a guard" is rejected when a type change can make the wrong call impossible. A guard is acceptable only with a stated reason a type change isn't practical.

The TUI once counted its own client as another window, because a read-only watcher and a client were both a `Connection` and the pid was read from either. The accessor fix was "use `client()` instead of `connection()`". The type fix makes them different types, and only the client carries an id:

```rust
// Bad: every caller must remember a watcher's pid isn't a client id
pub struct Connection {
    pub term: Terminal<Box<dyn Emulator>>,
    pub observer: bool,
}

fn own_client(m: &Model) -> Option<u32> {
    m.pane.connection().map(|c| c.term.pid())
}

// Good: a watcher has no id to confuse, and it belongs to the float, not the pane
pub struct Connection {
    pub term: Terminal<Box<dyn Emulator>>,
    pub mode: Mode,
    pub id: ClientId,
    // ...
}

pub struct Watcher {
    pub term: Terminal<Box<dyn Emulator>>,
    // ...
}
```

### Make illegal states unrepresentable

If a field only means something in some states, or two fields can contradict, use an enum with the data inside its variant. No sentinels: no empty string, `0` or `-1` for "none", and no `unwrap_or_default()` that turns a missing value into a plausible one.

```rust
// Bad: Connecting with no ticket, or Connected with a stale name, both compile
pub struct Pane {
    pub name: Option<SessionName>,
    pub ticket: Option<Ticket>,
    pub connection: Option<Connection>,
}

// Good
pub enum Pane {
    Empty,
    Checking { name: SessionName, then: Checked, until: Instant },
    Connecting { name: SessionName, ticket: Ticket, landing: Landing },
    Connected(Connection),
    Elsewhere { name: SessionName },
}
```

A collection that must be non-empty is built non-empty. `Company::Elsewhere(Windows)` holds a `first: Place` and `rest: Vec<Place>`, so "shown elsewhere in no windows" can't exist.

### Parse, don't validate

Convert raw input into a typed value once, at the boundary: CLI arguments, config, hook payloads, `git` and `zellij` output, terminal sizes. Past the boundary nothing re-checks it. `SessionName`, `AgentName`, `BranchName`, `Prompt` and `HarnessId` implement `FromStr` and are the only way in.

Strengthen the input instead of weakening the output:

```rust
// Bad: every caller handles a zero it could have ruled out
fn resize(&mut self, rows: u16, cols: u16) -> Result<(), ResizeError> {
    if rows == 0 || cols == 0 {
        return Err(ResizeError::Empty);
    }
    // ...
}

// Good: a zero dimension can't be passed
pub struct TermSize {
    pub rows: NonZeroU16,
    pub cols: NonZeroU16,
}

impl TermSize {
    pub fn of(area: Rect) -> Option<Self> {
        Some(Self {
            rows: NonZeroU16::new(area.height)?,
            cols: NonZeroU16::new(area.width)?,
        })
    }
}
```

### Proofs, not booleans

A `bool` returned from a check throws away what was checked. The action then trusts that someone checked. Return a proof the action requires instead.

```rust
// Bad: nothing stops a caller killing the TUI's own session
if entry.is_live() && Some(&entry.name) != own {
    host.kill(&entry.name)?;
}

// Good: kill takes a Running, which callers outside core can't build
pub fn running(&self, own: Option<&SessionName>) -> Option<Running>;
fn kill(&self, session: &Running) -> Result<(), HostError>;
```

Treat every `bool` field, `bool`-returning method and `Option` checked with `is_some()` to make a decision as a suspect. Two bools that only make sense together are one enum.

### No primitives where a type belongs

A `bool`, integer or `String` that stands for a concept gets a type. A `bool` that picks behaviour becomes a two-variant enum, so the call site says which.

```rust
// Bad
pub urgent: bool,
pub struct Look { pub refresh: bool, /* ... */ }

// Good
pub enum Need { Refresh, Decision }
```

A request id is a `Ticket`, not a `u64`. A client is a `ClientId`, not a `u32`. An error the UI matches on is an enum (`SendError`), not a `String`.

### One fact, one place

If two fields can disagree about the same fact, one is a bug waiting. A pure projection of other state is a function, not a field.

```rust
// Bad: a copy of what geometry(m.size, m.screen) already says, stale until someone refreshes it
pub sidebar_shown: bool,

// Good
fn sidebar_shown(m: &Model) -> bool {
    crate::view::geometry(m.size, m.screen).sidebar_shown
}
```

Everything known about one agent lives in one `Tracked`, so pruning the agent drops all of it. Deliberate snapshots are not duplicates: `Follow::Submitted { name, ticket }` captures the launch it follows and is meant to outlive a refresh.

### Effects are described, not performed

No filesystem, process, git or store access in `update`, `model` or `view`. A handler returns the `Effect` describing the work, `Runtime::apply` sends it to a worker, and the answer comes back as a `Msg`. The model records that it asked, so it asks once and can tell its own answer.

```rust
// Bad: a stat on the UI thread, and a slow network mount freezes the TUI
let found = if std::fs::metadata(&path).is_ok_and(|m| m.is_dir()) {
    Found::Dir
} else {
    Found::Nothing
};

// Good
form.dir = DirCheck::Asked(path.clone());
Some(Effect::Job(Job::CheckDir(path)))
```

Every request settles in every future: success, failure, a stale ticket and a quit each land somewhere. A worker turns an error into a `Msg`, never a panic or a silent drop.

### Correlate replies with the state that asked

A reply can arrive after the user moved on. Every request carries the key of the state that asked, and the handler checks it before writing.

```rust
Msg::RemovalPlanned { ticket, result } => {
    if !matches!(&m.overlay, Overlay::Planning { ticket: t, .. } if *t == ticket) {
        return Vec::new();
    }
    // ...
}
```

`Model::ticket` issues tickets. `Pane::awaiting(ticket)` gates connections, `Model::start_look` makes only the newest look for other windows count, `DirCheck::awaits(path)` gates the repo field. An overlay carries the agent it acts on (`Overlay::Talk(Talk { to, .. })`, `CommentDraft.to`), never read from the selection at submit time.

### Exhaustive dispatch, projecting fallbacks

A match that picks behaviour per variant lists every variant, so a new variant breaks the build there instead of silently doing nothing. A `_ =>` is legal only in a projection whose fallback is right for every future variant, and on foreign `#[non_exhaustive]` enums such as `KeyCode`.

```rust
// Bad: add a Pane variant and its company changes are ignored
match &m.pane {
    Pane::Checking { name, then, .. } => checked(m, name.clone(), *then),
    Pane::Elsewhere { name } if !m.company(name).is_elsewhere() => reattach_preview(m, name.clone()),
    _ => Vec::new(),
}

// Good: a projection, None is right for anything that isn't Connected
pub fn connection(&self) -> Option<&Connection> {
    match self {
        Self::Connected(c) => Some(c),
        _ => None,
    }
}
```

### Draw is pure

`view::draw(frame, &Model) -> Drawn` reads the model and nothing else: no environment, no clock, no filesystem. What a frame shows is a function of the model, so any frame can be reproduced in a test. Anything a draw would have to decide is decided in `settle` first. What the draw measured (areas, scroll, rows) comes back as `Drawn` and `update::drawn` applies it.

```rust
// Bad: the frame depends on when it was drawn, so no test can reproduce it
&log::Context {
    columns,
    now: SystemTime::now(),
    spinner: spinner(SystemTime::now()),
    // ...
}

// Good
&log::Context {
    columns,
    now: m.clock.wall,
    spinner: spinner(m.clock.wall),
    // ...
}
```

### One clock

`Model.clock` is a `Moment { wall, mono }` read once per message or tick, so everything one message decides agrees on the time. Tests drive time with `update::tick_at(m, moment)`.

```rust
// Bad: two reads disagree within one message, and tests can't control it
if Instant::now().saturating_duration_since(s.at) > INFO_TTL {

// Good
if m.clock.mono.saturating_duration_since(s.at) > INFO_TTL {
```

### Colour comes from the theme

Every colour is a role in `Palette`: `accent`, `dim`, `warning`, `error`, `success`. The defaults are the terminal's ANSI cyan, yellow, red and green, so the user's palette decides what they look like. `view` reads the palette through `accent()`, `dim()`, `warning()`, `error()` and `success()`, set from `m.palette` at the start of each draw.

```rust
// Bad: ignores [theme] and NO_COLOR
Span::styled(format!("the link is {}", pr.slug()), Style::new().fg(Color::Yellow))

// Good
Span::styled(format!("the link is {}", pr.slug()), warning())
```

- No raw `Color` outside `palette` and tests.
- Backgrounds are `Color::Reset`. Never `DarkGray`, which is the background in Solarized.
- `dim` is `Secondary::Colour` (the foreground blended into the background until 3:1 contrast) when `COLORTERM` promises 24-bit colour and the terminal answered `OSC 10`/`OSC 11` at startup. Otherwise it is `Secondary::Faint`. The colours are read once, before the input thread takes the tty.
- `NO_COLOR` resolves to `Palette::MONOCHROME`. Modifiers survive.
- Colour never carries a state alone. Every state has a glyph, so it reads in monochrome.
- `every_colour_comes_from_the_palette` draws every panel with a sentinel palette and fails on any other colour. A new surface is added to it.

Which glyph, modifier or role a surface uses is `docs/design.md`'s decision.

### Lints are met, not silenced

Clippy pedantic passes with no `#[allow]` and no `#[expect]`, ever, reason or not. Box a large variant (`Overlay::New(Box<NewAgent>)`) instead of allowing `large_enum_variant` or `result_large_err`. Split a function instead of allowing `too_many_lines`. Replace a struct's bools with enums instead of allowing `struct_excessive_bools`. No `Deref` impls to make a newtype pass as its inner type: give it the methods it needs. If a lint can't be met by rewriting, or conflicts with these principles, raise it with the user.

## Concurrency

- The UI thread runs `event_loop`: paint, tick, update, apply. It never runs git, zellij, a harness or the store. It does spawn a connection's pty and hands the terminal to `$EDITOR` or an interactive action through `agent_term::hand_over`, pausing the input thread first (`InputCtl::Pause`). When the terminal's foreground is ours, the program gets a process group of its own, so its Ctrl-Z stops only it and it is resumed at once.
- The input thread forwards terminal events as `Msg`. It stops reading the tty while paused, so an editor gets every keystroke.
- The refresh thread builds a `Snapshot` on request, coalescing requests, and polls `Store::activities` every `ACTIVITY_POLL`.
- The action worker runs `Job`s in order. A mutating job triggers a refresh. `Workers` joins it on drop, so quitting can't interrupt a removal halfway.
- Restarts run on one thread of their own, from a FIFO that is not a `Queue`, so none is replaced. Stopping a harness can take seconds, which would hold up kills and removals on the action worker. `Workers` drops the restarts still waiting on drop and joins the one in flight. `Model.restarts` is the batch handed to it, and a card reads `restarting` from that batch alone.
- Reads that can be slow run on pools behind `Queue<K, V>`: git facts, documents, subagent logs, activities, interrupt probes, name suggestions, pull request branches, each repo's agent branches' pull requests (keyed by repo). A key is served by one thread at a time, and a waiting request for the same key is replaced by the newer one, so the answer reflects the latest ask. Looks for other windows run on two `Lookouts`, so a decision is never queued behind a refresh.
- A slow repo holds up only its own agents. Never add a pool that serialises unrelated keys.
- Every worker answer is a `Msg` carrying its correlation key. Workers never touch the `Model`.
- A session host has a pty reader, a waiter for the program, a writer for the program's input, an accept thread that also re-creates its socket if the inode goes, a reader and a writer for each client, and the core. Everything reaches the core as a `Message` on one bounded channel, and the core owns the screen, the seating and every client's queue. A replay is built and the client registered in one step of the core, so the live output after it continues where the replay ends. The core never waits on a client: a queue is bounded and a full one closes that client. The host reads the clock once per message it handles, and once more to size the wait for the next, which decides nothing.

## Testing

- `update` is tested by building a `Model` with `fixtures` (`fleet`, `connect`, `sighted`), sending `Msg`s through `update` or `tick_at`, and asserting on the returned `Effect`s and the model. No threads, no terminal.
- `view` is tested by drawing to ratatui's `TestBackend` and reading the buffer. Layout tests run at every size in `SIZES`, down to 80x24.
- `ops` is tested over the in-memory ports in `core::testing`. Their `Journal` records kills, stops, reports, creates and detaches in order, for tests of what must come before what, and `World` wires every fake to one of them with agents in it. Adapters are tested on their parsers with captured output, and `git` and `store` against real repos and directories under `tempfile::tempdir()`.
- `nav_keys_do_something_exactly_where_the_keymap_table_says` presses every key in every context and fails when a handler and `BINDINGS` disagree. A new key goes in the table, not in `RETIRED_KEYS` (in the `view/sidebar.rs` tests).
- A test name is a sentence saying what holds: `uncommitted_work_outranks_how_far_ahead_or_behind_it_is`.
- Never `sleep` to wait on async work. Drive time with `tick_at` and feed the `Msg` the worker would send.
- No test touches the user's state, worktrees or zellij server. A test needing a path gets a temp dir. A test needing a session uses `FakeHost`.

## Review

Every step is reviewed before it is committed, however small. Three adversarial reviewers run in parallel, each with the diff and this file:

- Principles: this file's principles and invariants. It also receives the other reviewers' bug lists and applies the type-level rule at the top of Principles to each.
- Correctness: edge cases, races between replies and state, and test quality. A regression test that would pass without the fix is a finding.
- Redundancy: dead code and parameters, duplicated helpers, reinvented utilities, derivable parallel state.

UI changes are also reviewed against `docs/design.md`. Fixes are re-reviewed narrowly. Nothing is committed until the reviews come back with no findings.

A commit message is one concise title line, with no body and no attribution.
