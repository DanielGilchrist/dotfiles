# Running other agents with `agent`

`agent` runs coding agents side by side. Each has a name, its own git worktree at `~/worktrees/<repo>/<name>` and a session that outlives the terminal. `agent <command> --help` has the rest.

## Start one

```sh
agent attach <name> --seed /tmp/agent-seed-<name>.md   # prompt from a file, for anything longer than a line
agent attach <name> -e "<prompt>"                      # prompt inline
```

- From an LLM's shell this starts the agent in the background, prints `agent: <name> is running` and returns. Always pass `--seed`, `-e` or `--no-prompt`. Don't pass `--headless`, which starts nothing.
- Run it from inside the repo the agent should work in, or add `--repo <path>`.
- Names are up to 48 characters of `A-Z a-z 0-9 . _ -`. Prefer short kebab-case.
- The worktree starts detached at `origin/HEAD`, and the agent is told to create its own branch. It sees neither your conversation nor your uncommitted changes, so put what it needs in the prompt.
- If `<name>` already exists, the prompt goes to that agent instead. Check `agent ls` first.
- `agent checkout <branch or GitHub PR link>` starts one on an existing branch.

## Work with a running one

```sh
agent ls                          # every agent, its state and its path
agent prompt <name> "<message>"   # or --file <path>
agent dump <name> --plain         # what its screen shows, --scrollback for the history
```

`agent prompt` sends nothing and fails while the agent is asking a question, starting up or has ended. It only confirms the message was typed, so read the screen if you need to know what the agent did with it.

## Remove one

```sh
agent rm <name>
```

This deletes its session, worktree, scratch directory and the branches it created. It refuses if work would be lost. Only add `--force` when the user has said to discard that work. Without a name it removes the agent whose worktree you are in.

## If you are one

- `$AGENT_SESSION` is your name. It is unset if you weren't started by `agent`.
- An agent in a repo's main checkout, not under `~/worktrees`, is a repo session. It has no worktree to remove.
- Never stop, restart, remove or message other agents unless the user asked you to. Never kill `agent session host` processes: each one is a live agent.

The source is in `~/repos/DanielGilchrist/agent`, and its `install.sh` builds and installs it.
