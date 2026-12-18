# Parallel agents: workflow & keybinds

One Rust binary, `agent` (source in `~/.config/agent-tui`), runs coding agents (Claude Code today, with pluggable harnesses) in git worktrees, one zellij session per agent. Bare `agent` opens a TUI that lists every agent by repo and embeds the selected one. The subcommands are for scripts, nvim and wezterm.

Install or update it with `~/.config/agent-tui/install.sh`, which builds it into `~/.local/bin/agent`. Session layouts record that path, so keep it.

## Concepts

- **Worktree per agent** at `~/worktrees/<repo>/<name>`, checked out detached at `origin/HEAD`. The agent creates its own branch: the first prompt tells it to `git checkout -b <kebab-case-name>` first. While git is still checking the files out the worktree isn't listed, so a big repo takes a moment to appear.
- **Zellij session per agent**, named after the worktree. Sessions persist across terminal and laptop restarts and can be attached from anywhere (`zellij attach <name>`, another tab, a phone over SSH). After a reboot they show as exited. Selecting one in the TUI starts it again through `agent` (so it reports its state), resuming the harness's last conversation. Sessions `agent` doesn't own are resurrected by zellij.
- **Background Claude sessions.** A Claude session survives its terminal only if Claude Code moved it to the background. An ordinary session ends with its zellij session. Moving one to the background forks it: the worker has a new session id, runs on under Claude Code's own supervision, and the original transcript ends in `continued-in` records naming the fork. For such an agent `d` (killing the zellij session) leaves the worker running and `⏎` reattaches to it with everything intact. `agent` follows the `continued-in` records to the conversation's newest transcript, so the activity shows the live transcript and a resume uses the id that holds the messages. It finds the worker in `~/.claude/sessions/*.json` (a `kind: "bg"` entry that is not a spare, whose session id is in the conversation and whose process still has the start time the entry records, preferring one in the agent's directory) and attaches or stops it by its short job id, which `claude attach` and `claude stop` need in place of the session id. A running worker with no usable job id can't be attached or stopped, and `agent` says why and names its pid. A resurrect with a prompt for launch stops it first and resumes, since `claude attach` can't carry one. A restart (`r`, `agent restart`) always stops it: `claude stop <jobId>`, then SIGTERM to its verified pid if that fails or the process stays, and it errors if the process is still there, so the new session runs today's binary. To really quit every session: `claude stop <jobId>` for each `bg` entry in `~/.claude/sessions/*.json`, then kill the zellij sessions.
- **Branches an agent created** are the agent's: removing it deletes each one, as git's reflogs record it, from the worktree's HEAD log and the branch's own log. A branch counts when its log starts with its creation and HEAD arrived on it in the agent's worktree at the same commit within a second (`git checkout -b`, `git switch -c`, or `git worktree add -b` when the worktree was made), following renames of the checked-out branch. So a branch the agent made and then moved off goes too, unless its reflog has expired or isn't kept (`core.logAllRefUpdates`). The branch the worktree is on goes as well, as before reflogs were read, unless its own reflog has an entry from before the worktree's first HEAD entry: expired or missing reflogs don't keep it. Never deleted: a branch that existed before (one the agent only checked out, or `agent checkout` of a local branch, while the reflogs still show it), origin's default branch, a branch another worktree has checked out. The confirmation lists each branch with what deleting it loses, and the set is checked again just before anything is deleted: if it changed, the removal is refused.
- **Scratch directory**: each agent's harness runs with `TMPDIR` set to `~/.local/state/agent/scratch/<name>/` (under `$XDG_STATE_HOME` when set), made on every launch and resurrection and writable without a permission prompt. Claude Code's own temporary files (`claude-<uid>/` with each session's background command output, pasted images and the scratchpad its system prompt points the agent at) go there too, through `CLAUDE_CODE_TMPDIR`, instead of `/tmp/claude-<uid>/`. Killing or restarting keeps it, removing the agent deletes it. An agent started before this keeps writing to `/tmp` until it is restarted, and what it left there stays. A repo session gets one too, which nothing deletes.
- **Repo sessions**: `agent repo` runs an agent in the repo's main checkout (no worktree), named after the repo.
- **Listed repos** stay in the TUI with nothing running in them, as one row for the main checkout, so `⏎` starts the repo session there. A repo is listed by `agent add`, the TUI's `p` picker, `agent repo`, or creating an agent in it, and `agent forget` drops it. The list lives in `~/.local/state/agent/repos`.
- **Catalogue**: `[repos] dirs` in `~/.config/agent/config.toml` names directories that are repos or hold repos (`~/repos` offers every clone in it). The `p` picker and the `n` form's repo field offer them, and picking one lists it. They aren't shown until picked.

  ```toml
  [repos]
  dirs = ["~/repos", "~/.config"]
  ```
- **Names** are ≤20 chars of `[A-Za-z0-9._-]` (the session host's limit: zellij's socket path budget on macOS), or ≤48 with `[host] kind = "native"` (less if `AGENT_RUNTIME_DIR` is long). `agents` is reserved. A worktree already named longer than the limit is still listed and can be removed, and `⏎` on it says why it can't start.
- **Session host.** `[host] kind = "native"` (the default) or `"zellij"` in `config.toml` picks the host new sessions are made under. A session stays with the host that runs it, so zellij agents keep running after the switch and `r` (or `R`) restarts one under the configured host. `kind = "zellij"` again is the way back. With the native host there is no multiplexer between your terminal and the agent, so every key reaches it. Attach from any terminal, an ssh login or a phone with `agent attach <name>`: it takes the session over from another window, which keeps watching and can press a key to take it back. `[keys] detach` (default `ctrl-\`, `none` turns it off) leaves the session again, and applies to a terminal only, never to the TUI's pane. `agent dump <name> --scrollback` prints what the agent's terminal has scrolled off (`--plain` drops the styling), the host keeps the last 32 MiB (about 1M cells), and `E` in the TUI's list opens it in `$EDITOR` at the end. A read-only view for a phone is `agent session attach <name> --as watch`, which the TUI doesn't count as another window. Leave the default alone until the verification step has run.
- **State** lives in `~/.local/state/agent`: per-agent records (harness, undelivered first prompt), pins, zellij layouts and the TUI's last selection.

## The TUI

`agent` (or `agent tui`). Two modes: NAV moves around the list, AGENT types into the embedded session. `?` shows every key.

| Key | Action |
|---|---|
| `⏎` | In [1], enter the agent (start or resurrect it if needed, and enter once it is up if you are still on its row in NAV) or focus the repo. Only `⏎` and `i` put your keys in the agent's terminal. On an agent that is also open in another window (a terminal tab, an editor, SSH, tmux) it reads `move here`: [0] is paused there, showing the activity under `⇄ in nvim · ⏎ move here` (or `over SSH`, `in tmux`, `in wezterm`, `in 3 windows` when they aren't all in one place, `detached window` for a client its window left behind, `elsewhere` when the place isn't known), and `⏎` or `i` in [1] on that row attaches, then closes the other window. Nothing else (`0`, the nav key twice, `a`, the switcher, `i` from another panel) does. In [2] and [3], open the item in [0] (on a folder in [3], open or close it). In the peek, enter |
| `i` | Enter the selected agent from any panel (on a paused agent only from [1], where it moves here) |
| `0` | In [1], show the selected agent in [0] without entering it. In [2] and [3], open the item in [0] like `⏎` |
| `s` | Send a message without attaching. It is typed at once, even while the agent works, because Claude Code queues it. It is refused only while typing could land in a menu: the agent is asking (a question or permission prompt is open), booting, or its session ended, and what you typed stays for the next `s` (`Esc` keeps it, `⌃U` clears it). The box wraps and grows with the text: `⌃E` opens the text in $EDITOR and puts what you save back in the box without sending (the quote and review comments stay out of the editor, an empty result empties the box, and a failed editor keeps your text), `alt-⏎`, `⌃J` or `⇧⏎` add a line, `⏎` sends, arrows, `Home` and `End` move the caret, `⌃W` deletes a word. Nothing is sent later (`t` says `send is s now`). A permission prompt the agent hasn't reported yet and menus opened by `/` or `!` commands aren't detected. With review comments drafted for the agent it reads `send review`: the comments go as one message after your typed overview. With the entry cursor on an entry in [0]'s activity or a subagent's log it reads `reply`: the entry's first line shows above the input and goes before your message, only when you typed one (a call quotes its tool and target, a folded phase its heading, a subagent's entry is marked `(subagent …)`). Backspace on empty text drops the quote. Drafted review comments still go after your message. `⌃V` in the box types the agent's image-paste key right away (one at a time, under the same refusals) and keeps the box and its text open, so you can type more and `⏎` sends it after. The agent reads the clipboard of the machine it runs on, so over SSH or for a remote agent that is not your local clipboard, and whether it has finished attaching the image when the message arrives isn't checked. If the image fails, the status of the message you send after it says so. A text paste while in NAV (nothing entered) opens the box of the agent `s` would, with the pasted text, unsent, or says in the status bar why it can't |
| `⏎` | With [0] on the activity: fold the entry under the cursor. On an Agent call that started a subagent it opens that subagent's log, and on an edit call or a touched file it opens the file's diff in [3]. `Esc` goes back to the activity |
| `[` `]` | With [0] on the activity: jump the entry cursor to the previous / next phase (its first entry), staying put at the ends. In a subagent's log they jump between messages |
| `y` | With [0] focused: copy to the clipboard through the terminal (OSC 52): `path:line` or the selected lines of a diff, a commit's sha, the agent's message, a subagent's log entry. An agent shown in [0] that copies (Claude Code's copy on select) sets your clipboard the same way, up to 70000 bytes, except while `$EDITOR` or an interactive action has the terminal |
| `⏎` | With [0] on the branch: open the commit (its files and diffs) or uncommitted file under the cursor, `Esc` goes back |
| `j` `k` `[` `]` `J` `K` `V` `e` `c` | With [0] on a diff: move a line cursor, jump hunks and files, select a range (`V`), open the file at the line in $EDITOR, and comment on the line or range (`c`). Comments collect in a per-agent draft, marked `✎`, until `s` sends them |
| `v` | Peek: a read-only float of the agent's terminal. `⏎` or `i` enters, `s` sends, `Esc` or `v` closes. On an agent open elsewhere the float names the place (`⇄ in nvim`) and is read-only through `zellij watch`, so it never resizes the other window, and `⏎` or `i` in it close it and leave the agent paused (or attach, if the other window has gone). The float closes by itself, saying `peek at X ended` and why when it can, if the session ends. It follows the other window being resized |
| `⌃]` | The nav key (configurable): a toggle. In an agent it goes back to NAV, in NAV it enters the selected agent exactly as `⏎` does, with the same checks. With a non-control nav key `ctrl-]` also leaves an agent but never enters |
| `focus_left` `focus_right` | Off unless set in `[keys]` (for example `alt-h` `alt-l`). Work in NAV and while typing in an agent, where they are not sent to it. `focus_left`: leave the agent for the panel you entered it from, or go from a document in [0] back to its list panel. `focus_right`: from [1] enter the agent as `⏎` does, from [2] and [3] open the document in [0], nothing in [0] or an agent. Nothing while an overlay or the peek is open |
| `h` `l`, `⇧Tab` `Tab` | Previous / next left panel ([1], [2], [3]), also from [0] |
| `1` `2` `3` | Focus the list [1], the activity and Changes panels. Focusing [2] or [3] expands it only as far as its content needs: from the other lower panel's spare rows first, then the list, and only then does the other panel collapse to its title line (at the smallest sizes the collapse can leave it a few blank rows) |
| `Esc` | Back one level: [0] to its panel, [2] or [3] to [1]. In [1] it clears every mark |
| `V` | In [1], mark the agent under the cursor, or unmark it. A marked card shows a `+` on its right and the status bar counts `N marked`. While any agent is marked, `s`, `r`, `d` and `D` act on every marked agent (the footer reads `s send to 3`, and so on), in any tab and across repos. `s` opens one box: on `⏎` each agent gets the usual refusals, one status line says how it went (`sent 2 · x is asking (not sent)`), and the refused stay marked with the text kept, so `s` again retries only them. Quotes, review comments, `⌃E` and `⌃V` are single-agent only. `r`, `d` and `D` ask once, listing each agent with what its own confirmation would warn about and the ones skipped. Agents acted on are unmarked. Marks live in memory only and go when their agent leaves the list |
| `j k g G`, `↓ ↑ Home End` | Move in the focused panel, or scroll [0] when it has the keys |
| `J` `K` | Scroll [0] from [2] or [3] without focusing it |
| `⌃D ⌃U`, `PgDn PgUp` | Half a page / a page in the focused panel. In [1] with an agent shown in [0], `⌃D ⌃U` scroll that agent without entering it: they send it half a screen of mouse wheel notches, so it only works for an agent that reports the mouse (Claude Code does in fullscreen), and otherwise they page the list |
| `[` `]` | Previous / next tab of the focused panel: [1] (needs you, agents, repo, pinned, opens on agents) or [3] (`Uncommitted`, then `Branch` or `Unpushed`, opens on uncommitted) |
| `{` `}` | Previous / next repo |
| `+` `_` | [0] full width / back |
| `.` | In [1], show every checkout / only those with a session |
| `Space` / `/` | Switcher (fuzzy), `⌃N ⌃P` to move. `⏎` selects and previews the pick in NAV. Finds agents by name, repo, branch, and their branch's PR number (`69181` or `#69181`), title or link. Rows show the branch and `#N` DIM, with `merged` or `closed` after it when the PR isn't open. Paste a PR link to find the agent on its branch, or `⏎` on `check out #N` to open the checkout form with it. Each repo is asked with `gh` for the PRs of the branches its agents are on (its open one, else its newest; not the default branch or a detached head) every 5 minutes, when the switcher opens on an answer over 2 minutes old, and when its agents' branches change |
| `m` | Pin / unpin (pinned agents get their own tab, and their cards elsewhere show a dim `⚲` on the right). Removing an agent unpins it, and a pin for an agent deleted outside `agent` is dropped on the next complete refresh in the TUI. A repo-session pin is kept while its repo is listed, in the catalogue or has a session, and dropped after `agent forget` of an unlisted repo with none. An incomplete scan drops nothing, and `agent pin` refuses unknown names |
| `n` | New agent form: prompt (`⌃E` edits it in $EDITOR), name (suggested from the prompt or a Linear/GitHub link, a PR link as `pr-482` then `pr-482-<branch>` once `gh` answers), repo (listed, from the catalogue, or a path) |
| `c` | In [1], [2] and [3]: check out for review: a branch name or a GitHub PR link, name (suggested from it: a PR is `pr-482` until `gh` names its branch, then `pr-482-feature-x`), repo (a PR link picks the repo it names). Fetches the branch if git doesn't know it, asks `gh` for a PR's branch (a fork's PR lands on a `pr/N` branch), and shows that agent instead if it already has the branch checked out |
| `p` | Repo picker: `⏎` focuses a listed repo, or adds one from the catalogue or by a typed path (`~/code/foo`) |
| `` ` `` | In [3], switch between the directory tree (default) and the flat file list |
| `-` `=` | In [3]'s tree, close / open every folder |
| `e` | Edit: the agent's checkout in $EDITOR, in [3] the file (or folder) under the cursor, in [2] a subagent's transcript, and in [0] on a subagent's log or the activity, the transcript as Markdown at the entry under the cursor |
| `E` | Open the agent's scrollback (what its terminal shows and has scrolled off) as text in $EDITOR, at the end |
| `d` / `D` | Kill the session / remove session, worktree, every branch the agent created and its scratch directory (confirms, listing each branch and anything that would be lost) |
| `r` / `R` | Restart the agent / every agent: kill the session, stop the harness process that outlived it so the installed version runs, then start it again resuming its conversation. `r` asks only when it would interrupt the agent, when it has background commands running (which a restart may stop, listed in the box: Claude Code cleans up background tasks when it exits, except those of a session moved to the background, which carry over to its next process, so whether they survive depends on that) or when another window shows it. A command or activity that appears after you confirm cancels that restart instead of stopping it unseen. `R` always asks, and `i` in it restarts only the agents that are idle and have no background commands. An exited agent whose harness still runs has it stopped and stays exited. Its card reads `restarting` until the restart finishes |
| `x` | Run a configured action on the selected agent (see below). The `actions` chord from `[keys]` opens the same menu from any panel and from an agent's terminal |
| `a` | Go to the Inbox tab on the agent that needs you most (asking, failed, then finished) and preview it in NAV. `⏎` or `i` enters it |
| `?` | Keybindings: the focused panel's keys first, then the global ones. Type to filter, `⏎` keeps the filter, `Esc` clears it while typing, and `?`, `q` or `Esc` close |
| `q` | Quit (agents keep running) |

The footer shows as many hints as fit, most important for the focused panel first.

### Pasting images

While you are in NAV the TUI sees your keys, not the clipboard's image. Claude Code pastes an image from the clipboard with Ctrl+V (an `[Image #N]` chip at the cursor). Press `s`, then `⌃V` to type that key into the agent without entering it, type your text in the box and `⏎` to send it. Claude Code's documentation doesn't say which machine's clipboard it reads (presumably the one it runs on, so over SSH or for a remote agent not your local clipboard), whether the attach is asynchronous, or whether text typed after the key stays with the image, and the TUI can't tell when the attach has finished. Or enter the agent with `⏎` or `i` and paste there.

### What agents are doing

Agents launched by `agent` report their state through Claude Code hooks passed with `--settings` (your own settings stay untouched), recorded by `agent event` in `~/.local/state/agent/activity/`.

- `◆` asking you (a permission prompt or a question)
- `!` failed (rate limited, overloaded)
- `✓` finished an activity you haven't looked at
- spinner: working, including a finished activity still waiting on background subagents (`↳n` counts them). A launched agent that has reported nothing yet shows the spinner and `starting` for at most 30 seconds, and for 5 seconds after Claude Code reports its session starting. A subagent with no tool running and no question open that nothing has been heard from for 5 minutes is lost: it drops out of `↳n`, and an agent waiting only on lost ones says `↳n lost`. It stops, dimmed with `?`, after 5 minutes of silence with no tool running
- `⌁n` after the name: background commands the agent has running (Claude Code's background shells, such as a dev server or a watcher). It never changes the state, so a finished agent stays `✓` while they run. The activity's status row counts them too (`↳2 · ⌁1`). An idle agent with some says so on its second line, `⌁ cargo test --workspace · 4m+` (the `+` means at least that long, as of the last listing: an idle agent isn't listed again, so it may have ended), and an exited agent shows none.
- `■` interrupted: you pressed Esc and nothing has followed (Claude Code fires no hook for it, so `agent` reads it from the transcript)
- `●` idle, `○` exited, `·` no session

Agents never move because of their state: a waiting agent stays in its repo (and in Pinned if pinned), showing its glyph, and a collapsed repo counts its waiting agents by glyph (`◆ 1  ! 1  ✓ 1  ● 2`). The first tab of [1], **Needs you** (`Needs you 3` in its title), lists every waiting agent when you enter it, asking and failed first, then finished, longest waiting first, with the repo on the right. While you stay in it the rows hold still: an agent that stops waiting stays, DIM, one that starts waiting is added at the bottom, and only your keys move the cursor or change the tab. Leaving and coming back lists it afresh. When it, or Pinned, lists nothing, [1] says `Nothing needs you` (or `Nothing pinned`) with no row highlighted, and [0], [2] and [3] keep showing the agent you had selected, which the agent keys (`s`, `⏎`, `d`, `m` and the rest, but not `V`) still act on until you select a row. The status bar and terminal title show `◆ ! ✓` counts, and a bell rings when an agent you're not typing into starts waiting. Each agent's card has a second line saying what it's doing or what it said (the question, the tool, the last message), when there's room. Under the list, panel [2] lists the activity, its subagents and, under a `commands` heading, its background commands, and panel [3] lists the work in two tabs, `[` `]` to switch: `Uncommitted` (the default) lists only files with uncommitted state counted against the last commit, and `Branch` what this branch changes compared with where it left origin/main, like a PR plus your uncommitted work (on the trunk the tab is `Unpushed`: commits not yet on origin plus uncommitted work, which a push empties). Both panels stay on screen while an agent is selected, and with nothing to list a panel's one row says why: `no changes`, `reading git…`, git's error, or `no activity recorded`. The second tab's first row is a short branch summary (`↑27 · 4 uncommitted`, `↓n` when behind), and hovering it shows the branch in [0]: titled `Unpushed · main vs origin/main` or `Branch · fix-thing vs origin/main`, then its commits and uncommitted files. `Uncommitted` lists only its files and the panel's corner counts them. Files carry lazygit's status code (staged letter green, unstaged red, `??` untracked, nothing for committed-only files, a `●` on folders holding uncommitted files), a `∩` on any file another agent in the repo changed too, and `∩ n` in the title counting them. The right pane [0] shows what the cursor in the focused panel is on: the agent's terminal for [1] (titled with the agent and, after ` · `, its checkout branch and its pull request `#N` when known, the branch yielding width first), the activity document, a subagent's log or a background command's full command, age and id for [2] (a status row, the prompt, what it said and a row per call with failures spelled out, its report first once finished; it follows the tail until you scroll up and `G` resumes; with [0] focused `j` `k` move over entries, `⏎` expands one and `=` `-` expand or collapse all). The activity row reads the main transcript the same way: its current activity cut at your last prompt, the agent's words and calls with every phase but the latest folded to one `▸` row, the whole question pinned on top while it asks, its closing message once done, and a `since you looked` marker. A background command's row shows the whole command, its facts and, DIM under `Output`, the last 64 KB of what it printed, read every few seconds while it is shown, following the tail like a log (`G` resumes after scrolling up, and a paused view keeps its place as old lines fall off the front), with escape sequences and invisible direction marks stripped. It says `reading…` (or `reading is taking long`), `no output yet`, `output file gone` or `no output location recorded` when there is nothing to show, keeps the last output beside a failed read, and a command that ended keeps its last output, marked `no longer listed`. Under the output it says how long ago the output last changed (`last output 4m ago`), from the file's own time. Commands a subagent started have their output too, wherever Claude Code put their files. An agent whose harness keeps no transcript shows the prompt, message and subagents instead, and the branch, a file's diff, or a folder's files with each diff under its own header (up to 20 files) for [3], with who else changed the file in its title. Clicking a row of [2] or [3] puts the cursor there, and the wheel scrolls. When the selected agent asks while you read, a banner at the top of [0] says so and `i` answers it (the activity view pins the whole question instead). An agent whose terminal isn't showing still counts for `a`, the bell and the status counts, and doesn't clear its `✓` while you read its diff. Agents started before this existed report nothing until restarted: `r` in the TUI (or `agent restart <name>`) restarts one through `agent`, resuming its conversation. `d` then `⏎` doesn't, because if Claude Code kept the session running in the background it reattaches to the old process.

### Actions

Actions live in `~/.config/agent/config.toml`. They see the agent only through the `{name}`, `{path}` (its checkout) and `{repo}` (main checkout) placeholders in their arguments, and `{{`/`}}` are literal braces. Each one does one of these:

- `run`: starts a command (an argv with no shell) detached, with failures shown in the status bar.
- `interactive`: hands the TUI's terminal to a command until it exits. The command runs in a process group of its own, so Ctrl-Z in it resumes it at once instead of freezing the TUI.
- `terminal_event`: sends the terminal a user variable (`OSC 1337 SetUserVar`) for its config to handle.


```toml
[[action]]
key = "d"
label = "dev server"
terminal_event = { name = "agent-spawn-dev", value = "{path}" }

[[action]]
key = "t"
label = "nvim in tab"
terminal_event = { name = "agent-edit", value = "tab|{path}" }

[[action]]
key = "g"
label = "lazygit"
interactive = ["lazygit"]
cwd = "{path}"
```

Commands run in `cwd` if it's set, otherwise in the directory `agent` was started in.

The key that leaves an agent lives in the same file. The default is `ctrl-]`. It was `ctrl-\` before: if you relied on that, `ctrl-\` now goes to the agent, and `nav = "ctrl-\\"` brings the old key back.

```toml
[keys]
nav = "ctrl-]"
focus_left = "alt-h"
focus_right = "alt-l"
actions = "alt-x"
detach = "ctrl-\\"
```

`focus_left`, `focus_right` and `actions` are always-on chords, off unless set, because window managers such as AeroSpace, i3 and sway bind `alt-h`, `alt-l` and `alt-x` globally by default and then the terminal never sees them. They work in NAV and while you are typing into an agent, where they are not sent to the agent. `focus_left` leaves the agent for NAV in the panel you entered it from, or from a document in [0] goes back to the list panel it came from, and does nothing in [1], [2] and [3]. `focus_right` from [1] is `⏎` (it enters the agent, with the same move-here, starting and own-session rules), from [2] and [3] it opens their document in [0], and in [0] or an agent's terminal it does nothing. `actions` opens the `x` menu for the agent you are on, and after `Esc` or an action you are typing in the agent as before. They do nothing while the send box, a form, the switcher or the peek is open. `ctrl-]` still leaves an agent whatever you set. A legacy terminal sends any Alt chord as Esc followed by the key, so Esc followed quickly by `h`, `l` or `x` (leaving insert mode in an agent's vim mode, then typing one) arrives as the chord and triggers it too. `agent keys` can't see a window manager claiming a chord: if one does nothing, check it and pick another key. `nav` can't be turned off, and the other keys take `none` or `off`. The `prev_agent` and `next_agent` chords that switched agents were removed: a config that still sets them stops `agent` with `unknown field` naming the key. Leave with `focus_left`, pick another agent with `j` and `k`, then enter it with `focus_right`.

`agent keys` picks and checks these keys on your terminal. It says whether the terminal reports the kitty keyboard protocol or legacy keys, asks which field you are choosing (nav, `focus_left`, `focus_right` or `actions`), then for each key you press prints the bytes the terminal sent and the event the TUI would see, and one verdict: usable, usable but only under the kitty protocol, collides with a key other programs commonly use, sends the same bytes as Tab, Enter, Esc or Backspace, came out as a composed character because Option isn't Alt (below), or can't be used. A usable key, and a colliding one if you insist, comes with the `[keys]` line to paste and the config file's path. It never writes the file. The collisions are readline, the terminal driver, zellij's defaults and keys agents commonly use, from memory and unchecked except the agents, which are checked against Claude Code's documentation (Esc, Ctrl+C D G L O R B T S Z J V, Shift+Tab, Alt+P T O, Alt+B F D Y and Ctrl+X chords; user-remappable in `~/.claude/keybindings.json`), and the output says so. Esc Esc or Ctrl-C twice quits. `agent keys --explain alt-h` says what a spec means and what is known about it, with no terminal. Keys typed while it starts are eaten, and a terminated `agent keys` (SIGTERM, SIGHUP) leaves raw mode and the kitty flags on until you run `reset`. The first time the TUI starts with no `[keys]` table in the config, the status bar points here once, and the state directory records it under `hints`.

On macOS the chords do nothing until your terminal sends Option as Alt. With a US layout Option otherwise composes a character (Option+`h` is `˙`, Option+`l` is `¬`, Option+`x` is `≈`), and once enabled the terminal sends Esc then the character.

- Terminal.app: Settings > Profiles > Keyboard > "Use Option as Meta key" (off by default; not verified against Apple's documentation).
- iTerm2: Profiles > Keys > General, set Left (and Right) Option key to "Esc+" (default Normal; the documentation names the path only as Profiles > Keys).
- Ghostty: `macos-option-as-alt` is `true`, `false`, `left` or `right`. It defaults to true on the US Standard and US International layouts and false otherwise, so it is only needed on other layouts.
- Alacritty: in the `[window]` table, `option_as_alt = "Both"` (`OnlyLeft`, `OnlyRight`, `Both` or `None`, default `None`, macOS only).
- kitty: `macos_option_as_alt both` (`no`, `left`, `right` or `both`, default `no`). It isn't reloadable: restart kitty.
- WezTerm: the left Option key is Alt with no composition by default and the right Option composes (`send_composed_key_when_left_alt_is_pressed = false`, right is `true`). WezTerm's own default key assignments weren't checked against the chords (your `wezterm.lua` binds none of them).

Window managers such as AeroSpace, Rectangle and Amethyst may claim Alt chords globally, so the terminal never sees them. AeroSpace's own default config binds `alt-comma` and `alt-slash`. `agent keys` can't see this: if a chord does nothing, check the window manager and pick another with `agent keys`.

Any terminal can send `ctrl-<letter>` (not `h`, `i`, `j` or `m`), `ctrl-space`, `ctrl-\ ctrl-] ctrl-^ ctrl-_`, `alt-<char>` (not `alt-[` or `alt-O`, and the terminal must send Option or Alt as Meta) and `f1` to `f12`. Modifier and key names ignore case, a character keeps its case, so `alt-X` is Alt+Shift+X. Terminals with the kitty keyboard protocol also send `ctrl-shift-<letter>`, `super-<char>` (the Cmd key on macOS, always shown `⌘`), `ctrl-h ctrl-i ctrl-j ctrl-m ctrl-[`, `alt-[` and `alt-O`. When the terminal didn't report the protocol, `agent` uses the field's own default instead (`ctrl-]` for `nav`, off for a chord) and says so in the status bar for 30 seconds and in the `?` help. Two keys you set to one key are an error. Ctrl+4 to Ctrl+7 are the same bytes as `ctrl-\ ctrl-] ctrl-^ ctrl-_` and Ctrl+2 as `ctrl-space`, so a terminal without the protocol can't tell them apart. A shift is part of the key, so `alt-<` and `ctrl-^` work on whichever key types them. If `nav` isn't a `ctrl-` key (for example `alt-x` or `f5`), `ctrl-]` also leaves an agent, in case the terminal or the agent swallows your key. With a `ctrl-` nav key, `ctrl-]` goes to the agent. A key with no modifier and `esc esc` are refused, and so are two fields set to one key, or a chord set to `ctrl-]` while `nav` isn't a `ctrl-` key.

Action keys are one printable character (`Esc` closes the overlay). The config is checked at startup, and mistakes stop `agent` with the reason.

### Theme

Colours follow the terminal's palette: the defaults are its ANSI cyan, yellow, red and green. Secondary text is your foreground blended into your background, which `agent` asks the terminal for at startup (`OSC 10`/`OSC 11`), with enough foreground to stay readable on light themes. It's asked once, so restart `agent` after changing theme. A terminal that doesn't answer, or doesn't set `COLORTERM=truecolor`, gets its faint attribute instead. `[theme]` overrides any role with `#rrggbb`, `default` (the terminal's foreground) or an ANSI name (`cyan`, `bright-blue`):

```toml
[theme]
accent = "#89b4fa"   # focused borders and titles, the selection, badges
dim = "#6c7086"      # secondary text, or "faint" for the terminal's own
warning = "yellow"   # asking you, shared terminals, files others changed
error = "red"        # failures, errors, removed lines
success = "green"    # finished activities, added lines
```

`NO_COLOR` turns every colour off, whatever `[theme]` says.

## Wezterm

| Key | Action |
|---|---|
| `CMD+0` | Toggle the `agent` tab (runs the TUI, started on first use) |
| `CMD+Shift+0` | Pin the `agent` tab to position 0 |
| `CMD+Shift+O` | Worktree picker: a shell tab in a `~/worktrees/<repo>/<branch>` dir |
| `CMD+Left` / `CMD+Right` | Cycle tabs, skipping the `agent` tab |
| `Shift+Alt+{` / `}` | Move tabs (the `agent` tab stays put) |

The `agent-edit` event (`wezterm/agent_edit.lua`) backs the `t` (nvim in tab) and `r` (nvim right) actions in `~/.config/agent/config.toml`, run with `x` then the key. The payload is `<tab|right>|<cwd>`, and `$EDITOR` opens there in a new tab or in a split right of the TUI. The handler runs on the machine whose wezterm draws the TUI and refuses a `cwd` that isn't a directory there, so over SSH these actions only say so.

## Commands

`agent <cmd> --help` has the details. Completions come from `agent completions <shell>`.

| Command | Description |
|---|---|
| `agent attach <name>` | Create or attach the agent. A new one asks for its first prompt in $EDITOR when interactive. Without a terminal (scripts, an LLM's shell) it starts the session detached instead of attaching. |
| `agent attach <name> -e "<prompt>"` | Same, with the prompt inline. If the agent is running, the prompt is typed into it, or nothing is sent and it exits non-zero while the agent is asking, booting or ended. |
| `agent attach <name> --seed <file>` | Same, prompt from a file. Preferred for non-trivial prompts. |
| `agent attach <name> --no-prompt` | Start without a prompt. |
| `agent attach <name> --repo <path>` | Repo for a new worktree (default: the one containing the cwd). |
| `agent attach … --headless` | Prepare everything but print `headless_session:`, `headless_cwd:` and `headless_cmd:` (fish-quoted) instead of attaching. |
| `agent checkout <branch>` / `agent co` | Attach the worktree for a branch or a GitHub PR link, creating it from the local or `origin/` branch (fetched first if unknown). The name is the branch's words joined with `-`, or `pr-<number>-` and the PR branch's words, cut at the last word that fits 20 characters (48 with the native host) (`--name` overrides). |
| `agent repo` | Attach or start the repo session. Run inside an agent worktree, it attaches that agent instead, even with `--repo`. |
| `agent restart [<name>] [--force]` | The same as `r`, for the agent in the cwd or the name. Without a terminal an agent that is busy or has background commands running is refused, naming them, unless `--force`. Run inside the agent's own session, it restarts that agent last from a detached process whose failures go to the error log. At a terminal that asks first when the own session is busy, and without one it always restarts it. Refused while a process of the conversation is open in another terminal |
| `agent restart --all [--force \| --idle]` | The same as `R`, and it restarts the own session last (`restart 2 · this session last`). At a terminal it lists what it would do and asks. Without one it proceeds only if no agent other than its own session is busy or running background commands, unless `--force` (interrupt them) or `--idle` (leave out those agents, the own session included, and say so). At a terminal the ask lists the own session's commands too. Without one the own session is restarted last without asking, since the agent running the command is the one that runs them. Exits 1 if any agent failed |
| `agent keys` | Press a key to see whether it works as the leave key or an always-on chord in this terminal, and the `[keys]` line to paste. Needs a terminal. Prints the config file's path and never writes it |
| `agent keys --explain <key>` | What a config key spec means, whether it needs the kitty keyboard protocol and what collides with it. Works without a terminal |
| `agent rm [<name>]` | Remove session, worktree, every branch the agent created and its scratch directory (name inferred from the cwd), and say which branches went. Refuses if anything would be lost (uncommitted files, unpushed or unmerged commits), naming the branches it would delete. Run from inside the agent's own session, it finishes in the background. |
| `agent rm --force [<name>]` | Same, discarding work. |
| `agent rm --all [-f]` | Every agent worktree. Confirms first. |
| `agent ls` | Agents by repo with their state. |
| `agent completions <shell>` | Print the shell's completions. `fish`, `bash` and `zsh` also complete the name of `attach`, `rm`, `restart`, `pin`, `unpin`, `dump` and `prompt` (only agents `agent` knows: worktrees, listed repos' sessions and stored records, live ones first and each noted with its state and repo, while `attach` still takes a new name you type), the branches of the repo for `checkout` (the cwd's, or the `--repo` already typed in fish), listed and catalogue repos for `--repo`, and harness ids for `--harness`. Load fish with `agent completions fish \| source`, bash with `source <(agent completions bash)` (bash shows no states, and a repo path containing `:` or `=` is cut at it by COMP_WORDBREAKS), zsh with `source <(agent completions zsh)` (it must be sourced, not autoloaded from `fpath`, which keeps the static completion). Elvish and PowerShell get the static script. A source that takes over a second, such as a hung mount or session host, is left out. |
| `agent add [<path>]` | Keep the repo holding the path (default: the cwd) listed in the TUI with nothing running in it. |
| `agent forget [<path>]` | Drop it from the list. It stays while sessions or worktrees belong to it. |
| `agent merged` | Worktrees that can be removed, with the branches their agents created, without losing work. |
| `agent prompt <name> <text>` / `--file` | Type a prompt into a running agent and submit it. Exits non-zero with nothing sent while the agent is asking, booting or ended. |
| `agent dump <name> [--scrollback] [--plain]` | Print an agent's screen with ANSI styling. `--scrollback` adds what scrolled off the top and `--plain` prints text only. |
| `agent pin [<name>]` / `agent unpin` | Pin to the top of the TUI. |
| `agent --harness <id> …` | Harness for new agents (default `claude`, and `$AGENT_CLAUDE` overrides its program). |

## Spawning from an LLM (Claude Code's `Bash` tool, etc.)

`agent` is a binary on PATH, so call it from any shell.

1. **Pass `-e`, `--seed` or `--no-prompt`** on a fresh spawn. Without a terminal, `agent attach` starts the session detached, prints `agent: <name> is running` and returns.
2. **For non-trivial prompts, write the seed to a file and pass `--seed`**, e.g. `/tmp/agent-seed-<name>.md`, then `agent attach <name> --seed /tmp/agent-seed-<name>.md`. Don't pass `--headless`: it only prepares the session for the caller to run.
3. **Names must fit the rules above.** `agent` rejects others with the reason.
4. **Repeat-attach semantics:** a running agent gets `-e`/`--seed` typed into it, and an exited session or idle worktree gets a new session that resumes its conversation.

## Neovim keybinds (`agent_nvim` plugin, `<leader>a`)

The neovim plugin runs the `agent` binary for spawning, removing and previews, and attaches through `agent plugin argv <name>` (hidden), so a session attaches under whichever host runs it.

| Key | Action |
|---|---|
| `<leader>an` | New worktree agent: name prompt → multi-line seed buffer (`<C-s>` submits) → `agent attach <name> --seed … --headless`. The session runs in an nvim tab and also shows up in the TUI. |
| `<leader>aN` | Same as `<leader>an` but skips the seed buffer, so Claude starts with no prompt. |
| `<leader>ac` | Branch picker (local + remote). Attaches an existing worktree for the pick, or creates one and spawns a bare agent. |
| `<leader>as` | Repo session: `agent repo --headless`, an agent in the repo's main checkout named after the repo. No prompts. From inside an agent's worktree it opens that agent. |
| `<leader>ao` | Attach the agent named after the worktree the cwd is in, if it runs, isn't the one this tab shows, and its directory isn't the cwd itself (from the worktree's root, or a repo session's directory, you get the picker). Otherwise a picker over running sessions with a `new agent` row first, or a warning when none run. |
| `<leader>av` (visual) | Save the buffer and add `@<path>:<l1>-<l2>` for the selection to the composer, then open it. Nothing is sent until you submit. |
| `<leader>ap` | Open the composer: a multi-line buffer in a bottom split that keeps its text while hidden. `<C-s>` or `:wq` sends it to the current tab's agent, else the last attached, and closes it, `:w` sends and keeps it open, `q` or `<Esc><Esc>` clears and closes. The text stays locked while it sends, and a failed send keeps it. If the buffer is unlocked and edited while sending, the edit is kept instead of cleared. |
| `<leader>ak` | Force-remove agent: picker (the current agent first), then a confirmation, then `agent rm --force` and the tab opened for it closes. |
| `<leader>ar` | **+review**: the review sub-group (all review keys live here). |
| `<leader>arr` | Start / stop review. On start, pick a mode (working tree / branch / since a commit) → inline unified diff (unified.nvim), or resume a review left open from a previous session. Prompts before discarding pending comments. |
| `<leader>arf` | Fuzzy-pick a changed file (diff preview). `<CR>` opens it into the inline diff, `<a-m>` (or `m` in the list) marks it reviewed and jumps to the next file. |
| `<leader>arm` | Mark / unmark the current file as reviewed (progress readout). Reviewed files show ✓ and sink to the bottom of the file picker. |
| `<leader>arc` (n/x) | Add a comment on the current line / selection (review mode only). |
| `<leader>arC` | Add a whole-file comment (not anchored to a line) on the current buffer. |
| `<leader>arg` | Write / edit an overview message for the whole review (prepended when sent). |
| `<leader>arl` | Jump to a pending comment: picker with preview, opens the file into the diff at the comment. |
| `<leader>are` | Edit the comment under the cursor. |
| `<leader>ard` | Delete the comment under the cursor. |
| `<leader>ars` | Page through the pending comments (`]`/`[`), then `<C-s>` to send all to the active agent. Sending ends the review. |
| `]r` / `[r` | Jump to the next / previous change in the inline diff (review mode). |
| `<leader>ab` | Open the scrollback of the current tab's agent, else the last attached, in a scratch tab (`agent dump <name> --scrollback --plain`), at its end. It replaces zellij's `Ctrl+s e`. `<C-S-x>` in a terminal buffer does the same where the terminal can send it (kitty keyboard protocol only, which wezterm has off). |
| `<C-.>` (n/i/t/x) | Hide the current tab's agent terminal, or show it here, moving it out of any other tab. In a tab without one, go to the last attached agent's tab or attach it, else open the `<leader>ao` picker. |
| `<leader>a1`..`<leader>a9` | Answer the agent's menu with that numbered choice (`agent plugin choice`). Goes through while it asks. |
| `<leader>ad` | Spawn dev-server tabs: if the cwd has `bin/dev`, pick a region and wezterm opens them (`agent-spawn-dev` user var). |

Each agent opens in its own nvim tab page with `tcd` set to the worktree cwd, a Snacks dashboard on the left, and the `agent` attach terminal on the right. An agent whose cwd is the current one (a repo session) opens as a split on the right of the current tab instead. A clean exit closes the tab opened for the agent, a failed attach keeps its terminal so the error stays readable. Switch between tabs with `gt`/`gT` or the `<leader><Tab>` group (`l` for a picker, `r` to rename, `n`/`p`/`x`/`t`/`o` for next/prev/close/new/only).

## Reviewing an agent's work

The local, iterative alternative to the PR round-trip. Lives in `agent_nvim/lua/agent/review.lua`. You review on real, LSP-live buffers and send comments straight to the running session.

1. Open the agent whose work you want to review (`<leader>ao` for a worktree agent puts you in its tab, `tcd`'d into the worktree).
2. `<leader>arr` starts review. It first asks which **mode**, i.e. what base to diff your working tree against:
   - **Working tree**: uncommitted changes only (base `HEAD`).
   - **Branch**: everything since the fork point (`merge-base HEAD origin/HEAD`), hidden on the trunk, where it's meaningless.
   - **Since a commit…**: pick a commit from a log picker to see everything after it (to review one commit, pick its parent on a clean tree). The default is preselected (from `config.review.base`), `<cr>` accepts. It then renders an **inline unified diff** (unified.nvim) of the current file vs that base: removed lines in red, added in green, in sequence, GitHub-style, on the real syntax-highlighted buffer. (unified's own file tree is disabled in `plugins/unified.lua`, and `<leader>arf` is the file navigator instead.) `<leader>arr` again stops review (prompts first if comments are still pending, since it discards them).
3. `<leader>arf` opens a snacks fuzzy picker over the changed files (with a diff preview) as a nicer alternative to the tree. `<CR>` opens one into the inline diff. `<leader>arm` (in a buffer) or `<a-m>` (inside the picker, or `m` in its list) marks a file reviewed: it gets a ✓ and sinks to the bottom of the picker (nothing is hidden), so the cursor always lands on the next unreviewed file. Good for large reviews. Marks clear when you stop.
4. Read the code like normal: full LSP, jump to definition, edit, run.
5. `<leader>arc` on a line (or over a visual selection) → type a note in the floating editor. It's anchored with an extmark (tracks edits) and shown as a gutter sign + virtual note. `<leader>arC` adds a whole-file comment (not tied to a line, rendered as a header above line 1) for feedback about the file as a whole. `<leader>arg` writes an overview message for the review as a whole (prepended to what's sent). `<leader>arl` lists comments, `<leader>are` edits, and `<leader>ard` deletes the one under the cursor. `]r` / `[r` jump between changes in the diff. Only allowed while review is active.
6. `<leader>ars` opens a paginated preview: the overview message (if any) then one comment per page, `]`/`[` (or `<Tab>`/`<S-Tab>`) to move through them, `<C-s>` to send all, `q` to cancel. On send it writes the overview plus all comments (file:line + quoted code + note, with whole-file comments as headers) to `.agent-review.md` at the repo root, adds it to `.git/info/exclude`, and tells the active agent to read it and work through each one. Sending ends the review (the diff closes and pending state clears). (Set `config.review.delivery = "inline"` to push the markdown straight into the prompt instead.)

While a review is active the statusline shows `review N/M · K✎` (files marked reviewed out of changed, and pending comments).

A review (base, comments, marked files) is saved on exit and restored per repo: if you close nvim mid-review, the next `<leader>arr` in that repo offers to resume it. Stopping a review clears its saved state. While the comment editor is open, the lines you're commenting on are highlighted in the buffer above (`config.review.editing_hl`).

`config.review` (in `agent/config.lua`) tunes it: `base` (`"fork"` | `"head"`) sets which mode the picker preselects, `delivery` (`"file"` | `"inline"`), the sign/glyph/highlights, and `review_file`.

## Typical flow

1. `CMD+Shift+A` (or `n` in the TUI, or `<leader>an` in nvim) → prompt → name (suggested) → repo.
2. `agent` creates `~/worktrees/<repo>/<name>` detached at `origin/HEAD`, writes the session layout and starts the harness with the prompt.
3. The agent picks a branch name, runs `git checkout -b` and gets to work.
4. `CMD+0` to watch it in the TUI, and `CMD+0` again to return.
5. `D` in the TUI (or `agent rm <name>`) when done.
