//! Removal over real git: which branches an agent's removal deletes, read
//! from the reflogs of a real worktree.

use std::path::{Path, PathBuf};
use std::process::Command;

use agent_core::model::Removable;
use agent_core::names::BranchName;
use agent_core::ops::{self, Deletes, Doom, Error, RemovalPlan, Removed, Services};
use agent_core::paths::{AgentWorktree, Layout, RepoRoot};
use agent_core::ports::Attachment;
use agent_core::several::Several;
use agent_core::testing::World;
use agent_git::Git;

/// Runs git in `dir` as if at `secs` past the epoch, which is the time its
/// reflog entries record.
fn git_at(dir: &Path, secs: u64, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "core.logAllRefUpdates=true",
        ])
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

struct Fixture {
    _tmp: tempfile::TempDir,
    world: World,
    layout: Layout,
    repo: RepoRoot,
    worktree: AgentWorktree,
    exe: PathBuf,
}

impl Fixture {
    /// A clone with a branch `pre` made before the agent's worktree, which
    /// starts detached at origin's default branch as `agent` makes them.
    fn new() -> Self {
        let tmp = tempfile::tempdir().expect("a temp dir");
        let base = tmp.path().canonicalize().expect("canonical");
        let origin = base.join("origin");
        std::fs::create_dir_all(&origin).expect("creates");
        git_at(&origin, 50, &["init", "-q", "-b", "main"]);
        git_at(
            &origin,
            50,
            &["commit", "-q", "--allow-empty", "-m", "init"],
        );
        git_at(
            &base,
            60,
            &["clone", "-q", origin.to_str().expect("utf-8"), "work"],
        );
        let work = base.join("work");
        git_at(&work, 100, &["branch", "pre"]);
        let repo = RepoRoot::new(work.clone()).expect("absolute");
        let layout = Layout::new(base.join("worktrees")).expect("absolute");
        let worktree = layout.worktree(&repo, "fix".parse().expect("a name"));
        git_at(
            &work,
            200,
            &[
                "worktree",
                "add",
                "-q",
                "--detach",
                worktree.path().to_str().expect("utf-8"),
                "origin/main",
            ],
        );
        Self {
            _tmp: tmp,
            world: World::new(),
            layout,
            repo,
            worktree,
            exe: PathBuf::from("/bin/agent"),
        }
    }

    fn svc(&self) -> Services<'_> {
        Services {
            vcs: &Git,
            forge: &self.world.forge,
            host: &self.world.host,
            store: &self.world.store,
            harnesses: &self.world.harnesses,
            layout: &self.layout,
            exe: &self.exe,
            own: None,
            attachment: Attachment::Window,
        }
    }

    fn agent(&self, secs: u64, args: &[&str]) {
        git_at(self.worktree.path(), secs, args);
    }

    fn plan(&self) -> RemovalPlan {
        ops::plan_removal(self.svc(), Removable::Worktree(self.worktree.clone()))
            .expect("plans")
            .elsewhere()
            .expect("not our own session")
    }

    fn local_branches(&self) -> Vec<String> {
        git_at(
            self.repo.path(),
            0,
            &["for-each-ref", "--format=%(refname:short)", "refs/heads"],
        )
        .lines()
        .map(str::to_string)
        .collect()
    }
}

fn doomed(plan: &RemovalPlan) -> Vec<String> {
    match plan.deletes() {
        Deletes::Agent { branches, .. } => branches
            .into_iter()
            .flat_map(Several::iter)
            .map(|b| b.name().to_string())
            .collect(),
        Deletes::Session => Vec::new(),
    }
}

fn dooms(plan: &RemovalPlan) -> Vec<(String, Doom)> {
    match plan.deletes() {
        Deletes::Agent { branches, .. } => branches
            .into_iter()
            .flat_map(Several::iter)
            .map(|b| (b.name().to_string(), b.doom()))
            .collect(),
        Deletes::Session => Vec::new(),
    }
}

fn branch(name: &str) -> BranchName {
    name.parse().expect("a branch name")
}

#[test]
fn removal_deletes_every_branch_the_agent_created_and_keeps_the_rest() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "-b", "first-try"]);
    f.agent(211, &["commit", "-q", "--allow-empty", "-m", "attempt"]);
    f.agent(220, &["switch", "-q", "-c", "second-try"]);
    f.agent(230, &["checkout", "-q", "pre"]);
    f.agent(240, &["checkout", "-q", "-b", "fix"]);
    git_at(f.repo.path(), 245, &["branch", "made-in-main"]);
    f.agent(250, &["checkout", "-q", "made-in-main"]);
    f.agent(260, &["checkout", "-q", "fix"]);

    let plan = f.plan();
    assert_eq!(doomed(&plan), ["first-try", "fix", "second-try"]);
    assert_eq!(
        plan.hazards()
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>(),
        [
            "first-try has 1 unmerged commit",
            "second-try has 1 unmerged commit"
        ]
    );

    let removed =
        ops::remove(f.svc(), plan.approve().expect_err("loses work").force()).expect("removes");
    let Removed::Agent {
        branches, warnings, ..
    } = removed
    else {
        panic!("an agent was removed");
    };
    assert_eq!(
        branches,
        [branch("first-try"), branch("fix"), branch("second-try")]
    );
    assert!(warnings.is_empty(), "{warnings:?}");
    assert_eq!(f.local_branches(), ["made-in-main", "main", "pre"]);
}

#[test]
fn a_branch_checked_out_in_another_worktree_is_kept() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "-b", "handed-over"]);
    f.agent(220, &["checkout", "-q", "-b", "fix"]);
    let elsewhere = f.layout.worktree(&f.repo, "other".parse().expect("a name"));
    git_at(
        f.repo.path(),
        230,
        &[
            "worktree",
            "add",
            "-q",
            elsewhere.path().to_str().expect("utf-8"),
            "handed-over",
        ],
    );
    assert_eq!(doomed(&f.plan()), ["fix"]);
}

#[test]
fn a_change_in_the_branches_between_plan_and_removal_is_refused() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "-b", "fix"]);
    let forced = f.plan().approve().expect("nothing to lose");
    f.agent(220, &["checkout", "-q", "-b", "late"]);
    f.agent(221, &["checkout", "-q", "fix"]);
    assert!(matches!(
        ops::remove(f.svc(), forced),
        Err(Error::Changed(_))
    ));
    assert!(f.worktree.path().exists());
    assert_eq!(f.local_branches(), ["fix", "late", "main", "pre"]);

    let again = f.plan();
    assert_eq!(doomed(&again), ["fix", "late"]);
    ops::remove(f.svc(), again.approve().expect("nothing to lose")).expect("removes");
    assert_eq!(f.local_branches(), ["main", "pre"]);
}

#[test]
fn the_branch_a_worktree_was_made_on_and_a_renamed_branch_count_as_created_there() {
    use agent_core::ports::Vcs;

    let f = Fixture::new();
    let born = f
        .layout
        .worktree(&f.repo, "review".parse().expect("a name"));
    git_at(
        f.repo.path(),
        300,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "reviewed",
            born.path().to_str().expect("utf-8"),
            "origin/main",
        ],
    );
    git_at(born.path(), 310, &["checkout", "-q", "-b", "draft"]);
    git_at(born.path(), 320, &["branch", "-m", "renamed"]);
    git_at(born.path(), 330, &["checkout", "-q", "reviewed"]);
    let names = |path: &Path| -> Vec<String> {
        Git.created_branches(path)
            .expect("reads the reflogs")
            .iter()
            .map(|b| b.name().to_string())
            .collect()
    };
    assert_eq!(names(born.path()), ["renamed", "reviewed"]);
    assert_eq!(names(f.worktree.path()), Vec::<String>::new());
}

fn expire_reflogs(repo: &RepoRoot) {
    git_at(
        repo.path(),
        0,
        &["reflog", "expire", "--expire=now", "--all"],
    );
}

#[test]
fn the_branch_the_agent_is_on_is_deleted_after_its_reflogs_expire() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "-b", "fix"]);
    f.agent(211, &["commit", "-q", "--allow-empty", "-m", "work"]);
    expire_reflogs(&f.repo);

    let plan = f.plan();
    assert_eq!(dooms(&plan), [("fix".to_string(), Doom::Head)]);
    ops::remove(f.svc(), plan.approve().expect_err("loses work").force()).expect("removes");
    assert_eq!(f.local_branches(), ["main", "pre"]);
}

#[test]
fn a_branch_from_before_the_worktree_that_the_agent_is_on_is_kept() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "pre"]);
    f.agent(211, &["commit", "-q", "--allow-empty", "-m", "work"]);

    let plan = f.plan();
    assert_eq!(doomed(&plan), Vec::<String>::new());
    ops::remove(f.svc(), plan.approve().expect("nothing to lose")).expect("removes");
    assert_eq!(f.local_branches(), ["main", "pre"]);
}

#[test]
fn an_abandoned_branch_whose_reflogs_expired_is_kept() {
    let f = Fixture::new();
    f.agent(210, &["checkout", "-q", "-b", "abandoned"]);
    f.agent(211, &["commit", "-q", "--allow-empty", "-m", "attempt"]);
    f.agent(220, &["checkout", "-q", "-b", "fix"]);
    expire_reflogs(&f.repo);

    assert_eq!(dooms(&f.plan()), [("fix".to_string(), Doom::Head)]);
}
