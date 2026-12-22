//! `agent rm` against a real repo and worktree, in a scratch home, state,
//! worktrees root and runtime directory.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use agent_session::testing::{WAIT, eventually};

const AGENT: &str = env!("CARGO_BIN_EXE_agent");

struct Scratch {
    dir: tempfile::TempDir,
    runtime: tempfile::TempDir,
}

/// Runs git in `dir` as if at `secs` past the epoch, which is the time its
/// reflog entries record.
fn git_at(dir: &Path, secs: u64, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@t"])
        .args(args)
        .env("GIT_COMMITTER_DATE", format!("@{secs} +0000"))
        .env("GIT_AUTHOR_DATE", format!("@{secs} +0000"))
        .output()
        .expect("git runs");
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

impl Scratch {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("a temp dir");
        let runtime = tempfile::Builder::new()
            .prefix("rm")
            .tempdir_in("/tmp")
            .expect("a runtime dir");
        let scratch = Self { dir, runtime };
        for sub in ["home", "config"] {
            std::fs::create_dir_all(scratch.path(sub)).expect("creates");
        }
        scratch
    }

    fn path(&self, rest: &str) -> PathBuf {
        self.dir.path().join(rest)
    }

    fn agent(&self, args: &[&str]) -> Output {
        self.command(args).output().expect("runs")
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(AGENT);
        command
            .args(args)
            .env("HOME", self.path("home"))
            .env("XDG_STATE_HOME", self.path("state"))
            .env("XDG_CONFIG_HOME", self.path("config"))
            .env("AGENT_WORKTREES", self.path("wt"))
            .env("AGENT_RUNTIME_DIR", self.runtime.path())
            .env_remove("AGENT_SESSION")
            .current_dir(self.dir.path());
        command
    }

    /// A clone `work`, and the agent `fix` that made `first-try` with a
    /// commit on it, then `fix`.
    fn agent_with_branches(&self) -> (PathBuf, PathBuf) {
        let origin = self.path("origin");
        std::fs::create_dir_all(&origin).expect("creates");
        git_at(&origin, 50, &["init", "-q", "-b", "main"]);
        git_at(
            &origin,
            50,
            &["commit", "-q", "--allow-empty", "-m", "init"],
        );
        git_at(
            self.dir.path(),
            60,
            &["clone", "-q", origin.to_str().expect("utf-8"), "work"],
        );
        let work = self.path("work");
        let worktree = self.path("wt/work/fix");
        git_at(
            &work,
            200,
            &[
                "worktree",
                "add",
                "-q",
                "--detach",
                worktree.to_str().expect("utf-8"),
                "origin/main",
            ],
        );
        git_at(&worktree, 210, &["checkout", "-q", "-b", "first-try"]);
        git_at(
            &worktree,
            211,
            &["commit", "-q", "--allow-empty", "-m", "attempt"],
        );
        git_at(&worktree, 220, &["checkout", "-q", "-b", "fix"]);
        (work, worktree)
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).trim().to_string()
}

#[test]
fn rm_names_every_branch_it_would_delete_and_deletes_them_with_the_scratch_directory() {
    let scratch = Scratch::new();
    let (work, worktree) = scratch.agent_with_branches();
    let tmp = scratch.path("state/agent/scratch/fix");
    std::fs::create_dir_all(&tmp).expect("creates");
    std::fs::write(tmp.join("notes.txt"), "scratch").expect("writes");

    let refused = scratch.agent(&["rm", "fix"]);
    assert!(!refused.status.success());
    assert_eq!(
        text(&refused.stderr),
        "Error: refusing to remove fix and its branches first-try, fix: first-try has 1 \
         unmerged commit, fix has 1 unmerged commit (re-run with --force to discard)"
    );
    assert!(worktree.exists());

    let forced = scratch.agent(&["rm", "--force", "fix"]);
    assert!(forced.status.success(), "{}", text(&forced.stderr));
    assert_eq!(
        text(&forced.stdout),
        "agent rm: removed fix and its branches first-try, fix"
    );
    assert_eq!(text(&forced.stderr), "");
    assert!(!worktree.exists());
    assert!(!tmp.exists());
    assert_eq!(
        git_at(
            &work,
            0,
            &["for-each-ref", "--format=%(refname:short)", "refs/heads"]
        ),
        "main"
    );
}

#[test]
fn rm_from_inside_the_agents_own_session_removes_it_in_the_background() {
    let scratch = Scratch::new();
    let (_, worktree) = scratch.agent_with_branches();
    let started = scratch.agent(&[
        "session", "host", "fix", "--spawn", "--", "sh", "-c", "sleep 60",
    ]);
    assert!(started.status.success(), "{}", text(&started.stderr));

    let handed_over = scratch
        .command(&["rm", "--force", "fix"])
        .env("AGENT_SESSION", "fix")
        .output()
        .expect("runs");
    assert!(
        handed_over.status.success(),
        "{}",
        text(&handed_over.stderr)
    );

    assert!(
        eventually(WAIT, || !worktree.exists()),
        "the detached removal never removed the worktree"
    );
}
