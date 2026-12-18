use std::num::NonZeroUsize;
use std::sync::atomic::Ordering;
use std::time::SystemTime;

use super::*;
use crate::activity::{Activity, Input, Move, Standing, State, TaskId, TranscriptRef};
use crate::model::{Head, Removable};
use crate::names::PullRequest;
use crate::ports::{
    BranchState, LocalBranch, Probe, PullRequestHead, RemoteRef, SessionStatus, TranscriptStamp,
};
use crate::several::Several;
use crate::testing::World;

fn agent(s: &str) -> AgentName {
    s.parse().expect("parses")
}

fn session(s: &str) -> SessionName {
    s.parse().expect("parses")
}

fn prompt(s: &str) -> Prompt {
    s.parse().expect("parses")
}

fn branch(s: &str) -> BranchName {
    s.parse().expect("parses")
}

fn on_branch(s: &str) -> Checkout {
    Checkout::Branch(branch(s))
}

#[test]
fn checkout_fetches_a_branch_it_doesnt_know_and_refuses_one_it_cant_find() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    w.vcs.deleted.lock().expect("lock").push(branch("pushed"));
    w.vcs.deleted.lock().expect("lock").push(branch("nowhere"));
    w.vcs.on_origin.lock().expect("lock").push(branch("pushed"));
    let name = checkout(w.svc(), &repo, &on_branch("pushed"), None).expect("succeeds");
    assert_eq!(name, agent("pushed"));
    assert_eq!(
        w.vcs
            .head(w.layout.worktree(&repo, name).path())
            .expect("succeeds"),
        Head::Branch(branch("pushed"))
    );
    assert!(matches!(
        checkout(w.svc(), &repo, &on_branch("nowhere"), None),
        Err(Error::BranchNotFound(b)) if b == branch("nowhere")
    ));
}

#[test]
fn checkout_of_an_already_fetched_branch_works_offline() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    w.vcs.deleted.lock().expect("lock").push(branch("pushed"));
    w.vcs.fetched.lock().expect("lock").push(branch("pushed"));
    *w.vcs.offline.lock().expect("lock") = true;
    let name =
        checkout(w.svc(), &repo, &on_branch("pushed"), None).expect("origin/pushed is local");
    assert_eq!(name, agent("pushed"));
}

#[test]
fn checkout_cuts_long_branches_to_a_name_and_refuses_a_name_on_another_branch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    let long = branch("axel-chargebee-webhook-handler-classes");
    assert_eq!(
        checkout(w.svc(), &repo, &Checkout::Branch(long.clone()), None).expect("succeeds"),
        agent("axel-chargebee")
    );
    assert_eq!(
        checkout(w.svc(), &repo, &Checkout::Branch(long.clone()), None).expect("succeeds"),
        agent("axel-chargebee"),
        "a branch already checked out attaches to its worktree"
    );
    let other = branch("axel-chargebee-refund-flow");
    assert!(matches!(
        checkout(w.svc(), &repo, &Checkout::Branch(other), None),
        Err(Error::NameTaken { name, on: Some(on) }) if name == agent("axel-chargebee") && on == long
    ));
}

fn pull_request(link: &str) -> (Checkout, PullRequest) {
    let target: Checkout = link.parse().expect("parses");
    let Checkout::PullRequest(request) = &target else {
        panic!("a pull request");
    };
    (target.clone(), request.clone())
}

#[test]
fn a_pull_request_from_the_repo_is_checked_out_by_its_branch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    let (target, request) = pull_request("https://github.com/acme/api/pull/482");
    w.vcs
        .deleted
        .lock()
        .expect("lock")
        .push(branch("feature/x"));
    w.vcs
        .on_origin
        .lock()
        .expect("lock")
        .push(branch("feature/x"));
    w.forge.heads.lock().expect("lock").insert(
        request,
        PullRequestHead {
            branch: branch("feature/x"),
            cross_repository: false,
        },
    );
    let launch = checkout_launch(w.svc(), &repo, &target, Some(agent("pr-482")), w.harness())
        .expect("succeeds");
    assert_eq!(launch.session, session("pr-482"), "a given name is kept");
    assert_eq!(
        w.vcs
            .head(w.layout.worktree(&repo, agent("pr-482")).path())
            .expect("succeeds"),
        Head::Branch(branch("feature/x"))
    );
    let (unknown, _) = pull_request("https://github.com/acme/api/pull/1");
    assert!(checkout_launch(w.svc(), &repo, &unknown, None, w.harness()).is_err());
}

#[test]
fn a_pull_request_with_no_name_given_is_named_by_its_number_and_branch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    let (target, request) = pull_request("https://github.com/acme/api/pull/69181");
    let head = branch("chore/enum-predicates");
    w.vcs.deleted.lock().expect("lock").push(head.clone());
    w.vcs.on_origin.lock().expect("lock").push(head.clone());
    w.forge.heads.lock().expect("lock").insert(
        request,
        PullRequestHead {
            branch: head.clone(),
            cross_repository: false,
        },
    );
    let name = checkout(w.svc(), &repo, &target, None).expect("succeeds");
    assert_eq!(name, agent("pr-69181-chore-enum"));
    assert_eq!(
        w.vcs
            .head(w.layout.worktree(&repo, name).path())
            .expect("succeeds"),
        Head::Branch(head)
    );
}

#[test]
fn a_fork_pull_request_is_fetched_by_its_pull_ref_whatever_origin_calls_its_branch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    let (target, request) = pull_request("https://github.com/acme/api/pull/7");
    w.vcs.deleted.lock().expect("lock").push(branch("main"));
    w.vcs.fetched.lock().expect("lock").push(branch("main"));
    w.vcs.pull_requests.lock().expect("lock").push(7);
    w.forge.heads.lock().expect("lock").insert(
        request,
        PullRequestHead {
            branch: branch("main"),
            cross_repository: true,
        },
    );
    let launch = checkout_launch(w.svc(), &repo, &target, None, w.harness()).expect("succeeds");
    assert_eq!(launch.session, session("pr-7-main"));
    assert_eq!(
        w.vcs
            .head(w.layout.worktree(&repo, agent("pr-7-main")).path())
            .expect("succeeds"),
        Head::Branch(branch("pr/7")),
        "origin's main is the base repo's, not the fork's"
    );
    assert_eq!(
        *w.vcs.fetched.lock().expect("lock"),
        [branch("main"), branch("pr/7")]
    );
}

#[test]
fn a_branch_checked_out_by_another_repos_agent_is_not_this_repos() {
    let w = World::new();
    let other = RepoRoot::new(w.layout.root().join("../src/web")).expect("absolute");
    let wt = w.layout.worktree(&other, agent("develop"));
    w.vcs
        .add_worktree(
            &other,
            &wt,
            &WorktreeStart::Branch(LocalBranch::found(branch("develop"))),
        )
        .expect("succeeds");
    w.vcs
        .other_repos
        .lock()
        .expect("lock")
        .insert(wt.path().to_path_buf(), other);
    let result = checkout(w.svc(), &w.vcs.root, &on_branch("develop"), None);
    assert!(
        matches!(result, Err(Error::NameTaken { .. })),
        "web's develop is not api's develop: {result:?}"
    );
}

#[test]
fn new_agents_get_a_worktree_a_record_and_a_bootstrap_for_launch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    let launch = attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("fix ci")),
        Some(&repo),
        w.harness(),
    )
    .expect("succeeds");
    assert_eq!(launch.delivery, Delivery::AtLaunch);
    assert!(
        w.layout
            .worktree(&repo, agent("fix"))
            .path()
            .join(".git")
            .exists()
    );
    let record = w
        .store
        .record(&session("fix"))
        .expect("succeeds")
        .expect("succeeds");
    assert!(
        record
            .pending()
            .expect("succeeds")
            .prompt
            .as_str()
            .ends_with("fix ci")
    );
    let created = w.host.created.lock().expect("lock");
    assert_eq!(created[0].1.args, ["exec", "fix"]);
}

#[test]
fn pending_prompts_are_resent_until_the_agent_shows_activity() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("go")),
        Some(&repo),
        w.harness(),
    )
    .expect("succeeds");
    let crashed = exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    let retried = exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    assert_eq!(crashed.arguments().len(), 1);
    assert_eq!(
        retried.arguments().len(),
        1,
        "no activity yet, so the prompt is sent again"
    );

    w.harnesses.0.active.store(true, Ordering::SeqCst);
    let resurrected = exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    assert_eq!(resurrected.arguments(), &[] as &[std::ffi::OsString]);
    assert!(
        w.store
            .record(&session("fix"))
            .expect("succeeds")
            .expect("succeeds")
            .pending()
            .is_none()
    );
}

#[test]
fn restarting_without_a_prompt_keeps_the_undelivered_first_prompt() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("go")),
        Some(&repo),
        w.harness(),
    )
    .expect("succeeds");
    let before = w
        .store
        .record(&session("fix"))
        .expect("succeeds")
        .expect("recorded");
    w.add_session("fix", SessionStatus::Exited { cwd: None });
    attach(w.svc(), &agent("fix"), None, None, w.harness()).expect("succeeds");
    let after = w
        .store
        .record(&session("fix"))
        .expect("succeeds")
        .expect("recorded");
    assert_eq!(after.pending(), before.pending());
    assert!(after.pending().is_some());
    let spec = exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    assert_eq!(spec.arguments().len(), 1);
}

#[test]
fn restarting_with_a_prompt_replaces_the_pending_one() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("first")),
        Some(&repo),
        w.harness(),
    )
    .expect("succeeds");
    w.add_session("fix", SessionStatus::Exited { cwd: None });
    attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("second")),
        None,
        w.harness(),
    )
    .expect("succeeds");
    let record = w
        .store
        .record(&session("fix"))
        .expect("succeeds")
        .expect("recorded");
    assert!(
        record
            .pending()
            .expect("pending")
            .prompt
            .as_str()
            .ends_with("second")
    );
}

#[test]
fn restarts_keep_the_agents_recorded_harness() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    let record = AgentRecord::new("codex".parse().expect("parses"), None);
    w.store
        .put_record(&session("fix"), &record)
        .expect("succeeds");
    let result = start(
        w.svc(),
        &Startable::worktree(
            HostedWorktree::admit(crate::testing::NAME_LIMIT, wt.clone()).expect("admitted"),
        ),
        w.harness(),
        None,
    );
    assert!(matches!(result, Err(Error::UnknownHarness(id)) if id.to_string() == "codex"));
}

#[test]
fn exited_agents_restart_through_agent_with_the_prompt_passed_at_launch() {
    let w = World::new();
    w.existing_worktree("fix");
    w.add_session("fix", SessionStatus::Exited { cwd: None });
    let launch = attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("hi")),
        None,
        w.harness(),
    )
    .expect("succeeds");
    assert_eq!(launch.delivery, Delivery::AtLaunch);
    assert_eq!(
        w.host.created.lock().expect("lock").len(),
        1,
        "a fresh session, not zellij's cached command"
    );
    assert!(w.host.written.lock().expect("lock").is_empty());
}

#[test]
fn prompts_for_live_sessions_are_typed_in_with_the_harness_encoding() {
    let w = World::new();
    w.existing_worktree("fix");
    w.add_session("fix", SessionStatus::Live { cwd: None });
    working_agent(&w, "fix");
    let launch = attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("hi")),
        None,
        w.harness(),
    )
    .expect("succeeds");
    assert_eq!(launch.delivery, Delivery::Injected);
    assert_eq!(w.host.written.lock().expect("lock")[0].1, b"hi\r");
}

fn live_fix(w: &World) {
    w.existing_worktree("fix");
    w.add_session("fix", SessionStatus::Live { cwd: None });
}

fn ask_in_fix(w: &World) {
    let asking = Activity::next(
        Some(working_agent(w, "fix")),
        Reported::main(MainEvent::Common(crate::activity::Common::Asked {
            question: "Bash: ls".into(),
            about: crate::activity::About::Unknown,
        })),
        SystemTime::UNIX_EPOCH,
    );
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), asking);
}

fn nothing_typed(w: &World) -> bool {
    w.host.written.lock().expect("lock").is_empty()
}

#[test]
fn a_prompt_for_an_agent_that_is_asking_is_refused_and_nothing_is_typed() {
    let w = World::new();
    live_fix(&w);
    ask_in_fix(&w);
    let result = attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("hi")),
        None,
        w.harness(),
    );
    let Err(
        error @ Error::Held {
            hold: Hold::Asking, ..
        },
    ) = result
    else {
        panic!("{result:?}");
    };
    assert_eq!(
        error.to_string(),
        "nothing sent: fix is asking · attach to answer"
    );
    assert!(nothing_typed(&w));
}

#[test]
fn a_prompt_to_a_vanished_worktree_is_refused_before_the_worktree_is_made() {
    let w = World::new();
    let gone = w.layout.worktree(&w.vcs.root, agent("fix"));
    w.add_session(
        "fix",
        SessionStatus::Live {
            cwd: Some(gone.path().to_path_buf()),
        },
    );
    ask_in_fix(&w);
    let repo = w.vcs.root.clone();
    let result = attach(
        w.svc(),
        &agent("fix"),
        Some(&prompt("hi")),
        Some(&repo),
        w.harness(),
    );
    assert!(matches!(result, Err(Error::Held { .. })), "{result:?}");
    assert_eq!(
        w.layout.scan().expect("succeeds"),
        [],
        "no worktree was made"
    );
    assert!(nothing_typed(&w));
}

#[test]
fn a_session_with_no_activity_record_is_typed_into() {
    let w = World::new();
    live_fix(&w);
    inject(w.svc(), &session("fix"), Injection::Message(&prompt("hi"))).expect("types");
    assert_eq!(w.host.written.lock().expect("lock")[0].1, b"hi\r");
}

#[test]
fn an_image_paste_types_the_harness_key_not_text() {
    let w = World::new();
    live_fix(&w);
    inject(w.svc(), &session("fix"), Injection::ImagePaste).expect("types");
    assert_eq!(w.host.written.lock().expect("lock")[0].1, b"<image>");
}

#[test]
fn an_image_paste_into_a_harness_without_one_says_so_and_types_nothing() {
    let w = World::new();
    live_fix(&w);
    w.harnesses.0.no_image_paste.store(true, Ordering::SeqCst);
    let result = inject(w.svc(), &session("fix"), Injection::ImagePaste);
    assert!(matches!(result, Err(Error::NoImagePaste(_))), "{result:?}");
    assert!(nothing_typed(&w));
}

#[test]
fn an_image_paste_is_held_like_a_message() {
    let w = World::new();
    live_fix(&w);
    let launched = Activity::next(
        None,
        Reported::main(MainEvent::Launched(crate::activity::Join::Untraced)),
        SystemTime::now(),
    );
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), launched);
    let result = inject(w.svc(), &session("fix"), Injection::ImagePaste);
    assert!(matches!(result, Err(Error::Held { .. })), "{result:?}");
    assert!(nothing_typed(&w));
}

#[test]
fn a_launched_session_that_has_not_reported_is_booting() {
    let w = World::new();
    live_fix(&w);
    let launched = Activity::next(
        None,
        Reported::main(MainEvent::Launched(crate::activity::Join::Untraced)),
        SystemTime::now(),
    );
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), launched);
    let result = inject(w.svc(), &session("fix"), Injection::Message(&prompt("hi")));
    assert!(matches!(
        result,
        Err(Error::Held {
            hold: Hold::Booting,
            ..
        })
    ));
    assert!(nothing_typed(&w));
}

#[test]
fn exited_repo_sessions_resurrect_instead_of_creating_worktrees() {
    let w = World::new();
    w.add_session("api", SessionStatus::Exited { cwd: None });
    let repo = w.vcs.root.clone();
    let launch = attach(w.svc(), &agent("api"), None, Some(&repo), w.harness()).expect("succeeds");
    assert_eq!(launch.spec.program(), "attach");
    assert_eq!(w.layout.scan().expect("succeeds"), []);
}

#[test]
fn vanished_worktrees_are_only_recreated_from_their_own_repo() {
    let w = World::new();
    w.add_session(
        "fix",
        SessionStatus::Live {
            cwd: Some(w.layout.root().join("web/fix")),
        },
    );
    let repo = w.vcs.root.clone();
    let result = attach(w.svc(), &agent("fix"), None, Some(&repo), w.harness());
    assert!(matches!(result, Err(Error::WorktreeGone { .. })));
}

#[test]
fn sessions_sitting_in_another_agents_worktree_just_attach() {
    let w = World::new();
    w.existing_worktree("other");
    w.add_session(
        "fix",
        SessionStatus::Live {
            cwd: Some(w.layout.root().join("api/other/src")),
        },
    );
    let launch = attach(w.svc(), &agent("fix"), None, None, w.harness()).expect("succeeds");
    assert_eq!(launch.spec.program(), "attach");
}

#[test]
fn removal_refuses_unmerged_work_unless_forced() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_created(wt.path(), &[branch("fix")]);
    w.vcs.set_state(
        &branch("fix"),
        BranchState::Unmerged {
            ahead: NonZeroUsize::new(2).expect("succeeds"),
        },
    );
    let plan = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds");
    let plan = plan.approve().expect_err("fails");
    assert!(wt.path().exists());
    let removed = remove(w.svc(), plan.force()).expect("succeeds");
    assert!(
        matches!(removed, Removed::Agent { ref warnings, ref branches, .. } if warnings.is_empty() && *branches == [branch("fix")])
    );
    assert!(!wt.path().exists());
    assert_eq!(*w.vcs.deleted.lock().expect("lock"), [branch("fix")]);
}

#[test]
fn a_refused_removal_leaves_the_session_running() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_created(wt.path(), &[branch("fix")]);
    w.add_session("fix", SessionStatus::Live { cwd: None });
    let approved = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
    .approve()
    .expect("succeeds");
    w.vcs.set_state(
        &branch("fix"),
        BranchState::Unmerged {
            ahead: NonZeroUsize::new(1).expect("succeeds"),
        },
    );
    assert!(matches!(remove(w.svc(), approved), Err(Error::Hazards(_))));
    assert!(wt.path().exists());
    assert!(w.host.deleted.lock().expect("lock").is_empty());
}

#[test]
fn uncommitted_files_and_detached_commits_block_removal() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs
        .dirty
        .lock()
        .expect("succeeds")
        .insert(wt.path().to_path_buf(), 3);
    w.vcs
        .detached_commits
        .lock()
        .expect("succeeds")
        .insert(wt.path().to_path_buf(), 1);
    let plan = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds");
    assert!(matches!(
        plan.hazards()[..],
        [Hazard::Uncommitted { .. }, Hazard::Detached { .. }]
    ));
    assert!(plan.approve().is_err());
}

#[test]
fn forced_removal_still_refuses_after_a_branch_switch() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_created(wt.path(), &[branch("fix")]);
    w.vcs.set_state(
        &branch("fix"),
        BranchState::Unmerged {
            ahead: NonZeroUsize::new(1).expect("succeeds"),
        },
    );
    let forced = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
    .approve()
    .expect_err("fails")
    .force();
    w.vcs.set_head(wt.path(), Head::Branch(branch("other")));
    assert!(matches!(remove(w.svc(), forced), Err(Error::Changed(_))));
    assert!(w.vcs.deleted.lock().expect("lock").is_empty());
}

#[test]
fn a_removal_of_the_callers_own_session_cant_be_approved() {
    let mut w = World::new();
    w.own = Some(session("fix"));
    w.existing_worktree("fix");
    let planned = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds");
    assert!(matches!(planned, Planned::Own(ref own) if own.name() == session("fix")));
    assert!(matches!(planned.elsewhere(), Err(Error::OwnSession(_))));
}

#[test]
fn a_main_entry_never_removes_a_same_named_worktree() {
    let w = World::new();
    w.existing_worktree("api");
    w.add_session(
        "api",
        SessionStatus::Live {
            cwd: Some(w.vcs.root.path().into()),
        },
    );
    let plan = plan_removal(w.svc(), Removable::Session(session("api")))
        .expect("succeeds")
        .elsewhere()
        .expect("succeeds");
    assert_eq!(plan.deletes(), Deletes::Session);
}

#[test]
fn removal_notices_a_branch_switch() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    let approved = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
    .approve()
    .expect("succeeds");
    w.vcs.set_head(wt.path(), Head::Branch(branch("new-work")));
    assert!(matches!(remove(w.svc(), approved), Err(Error::Changed(_))));
}

fn planned_removal(w: &World, name: &str) -> RemovalPlan {
    plan_removal(
        w.svc(),
        removable(w.svc(), &session(name)).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
}

fn doomed(plan: &RemovalPlan) -> Vec<(BranchName, Option<BranchLoss>)> {
    match plan.deletes() {
        Deletes::Agent { branches, .. } => branches
            .into_iter()
            .flat_map(Several::iter)
            .map(|b| (b.name().clone(), b.loss()))
            .collect(),
        Deletes::Session => Vec::new(),
    }
}

fn ahead(n: usize) -> NonZeroUsize {
    NonZeroUsize::new(n).expect("not zero")
}

#[test]
fn every_branch_the_agent_created_is_planned_with_its_own_loss_and_forcing_deletes_them_all() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_created(
        wt.path(),
        &[branch("first-try"), branch("fix"), branch("spike")],
    );
    w.vcs.set_state(
        &branch("first-try"),
        BranchState::Unmerged { ahead: ahead(2) },
    );
    w.vcs.set_state(
        &branch("spike"),
        BranchState::UpstreamGone { ahead: ahead(1) },
    );
    let plan = planned_removal(&w, "fix");
    assert_eq!(
        doomed(&plan),
        [
            (
                branch("first-try"),
                Some(BranchLoss::Unmerged { ahead: ahead(2) })
            ),
            (branch("fix"), None),
            (
                branch("spike"),
                Some(BranchLoss::UpstreamGone { ahead: ahead(1) })
            ),
        ]
    );
    assert_eq!(
        plan.hazards(),
        [
            Hazard::Unmerged {
                branch: branch("first-try"),
                ahead: ahead(2)
            },
            Hazard::UpstreamGone {
                branch: branch("spike"),
                ahead: ahead(1)
            },
        ]
    );
    let removed =
        remove(w.svc(), plan.approve().expect_err("loses work").force()).expect("succeeds");
    let all = [branch("first-try"), branch("fix"), branch("spike")];
    assert!(matches!(removed, Removed::Agent { ref branches, .. } if *branches == all));
    assert_eq!(*w.vcs.deleted.lock().expect("lock"), all);
}

#[test]
fn the_trunk_and_a_branch_checked_out_in_another_worktree_are_never_planned() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    let other = w.existing_worktree("other");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_head(other.path(), Head::Branch(branch("shared")));
    *w.vcs.trunk.lock().expect("lock") = Some("origin/main".parse::<RemoteRef>().expect("parses"));
    w.vcs.set_created(
        wt.path(),
        &[branch("main"), branch("fix"), branch("shared")],
    );
    let plan = planned_removal(&w, "fix");
    assert_eq!(doomed(&plan), [(branch("fix"), None)]);
    remove(w.svc(), plan.approve().expect("clean")).expect("succeeds");
    assert_eq!(*w.vcs.deleted.lock().expect("lock"), [branch("fix")]);
}

#[test]
fn a_branch_the_agent_only_checked_out_is_kept() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("theirs")));
    w.vcs.set_older(wt.path(), &[branch("theirs")]);
    w.vcs
        .set_state(&branch("theirs"), BranchState::Unmerged { ahead: ahead(3) });
    let plan = planned_removal(&w, "fix");
    assert_eq!(doomed(&plan), Vec::new());
    assert_eq!(plan.hazards(), Vec::new());
    let removed = remove(w.svc(), plan.approve().expect("clean")).expect("succeeds");
    assert!(matches!(removed, Removed::Agent { ref branches, .. } if branches.is_empty()));
    assert!(w.vcs.deleted.lock().expect("lock").is_empty());
}

#[test]
fn the_branch_the_agent_is_on_is_deleted_unless_it_is_proved_older_than_the_worktree() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs.set_created(wt.path(), &[branch("abandoned")]);
    w.vcs
        .set_state(&branch("fix"), BranchState::Unmerged { ahead: ahead(1) });
    let plan = planned_removal(&w, "fix");
    let dooms = |plan: &RemovalPlan| match plan.deletes() {
        Deletes::Agent { branches, .. } => branches
            .into_iter()
            .flat_map(Several::iter)
            .map(|b| (b.name().clone(), b.doom()))
            .collect(),
        Deletes::Session => Vec::new(),
    };
    assert_eq!(
        dooms(&plan),
        [
            (branch("abandoned"), Doom::Created),
            (branch("fix"), Doom::Head)
        ]
    );
    assert_eq!(
        plan.hazards(),
        [Hazard::Unmerged {
            branch: branch("fix"),
            ahead: ahead(1)
        }]
    );

    w.vcs.set_older(wt.path(), &[branch("fix")]);
    assert_eq!(
        dooms(&planned_removal(&w, "fix")),
        [(branch("abandoned"), Doom::Created)]
    );
}

#[test]
fn a_forced_removal_is_refused_when_the_branches_it_would_delete_changed() {
    let w = World::new();
    let wt = w.existing_worktree("fix");
    let other = w.existing_worktree("other");
    w.vcs.set_head(wt.path(), Head::Branch(branch("fix")));
    w.vcs
        .set_created(wt.path(), &[branch("fix"), branch("old")]);
    w.vcs
        .set_state(&branch("old"), BranchState::Unmerged { ahead: ahead(1) });
    let forced = || {
        planned_removal(&w, "fix")
            .approve()
            .expect_err("loses work")
            .force()
    };

    let gained = forced();
    w.vcs
        .set_created(wt.path(), &[branch("fix"), branch("old"), branch("new")]);
    assert!(matches!(remove(w.svc(), gained), Err(Error::Changed(_))));

    w.vcs
        .set_created(wt.path(), &[branch("fix"), branch("old")]);
    let taken = forced();
    w.vcs.set_head(other.path(), Head::Branch(branch("old")));
    assert!(matches!(remove(w.svc(), taken), Err(Error::Changed(_))));

    assert!(wt.path().exists());
    assert!(w.vcs.deleted.lock().expect("lock").is_empty());
}

#[test]
fn launching_gives_the_harness_a_scratch_directory_as_tmpdir_and_removal_deletes_it() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(w.svc(), &agent("fix"), None, Some(&repo), w.harness()).expect("succeeds");
    let spec = exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    let scratch = crate::testing::MemStore::scratch_path(&session("fix"));
    assert_eq!(
        spec.environment(),
        [("TMPDIR".into(), scratch.into_os_string())]
    );
    assert_eq!(*w.store.scratches.lock().expect("lock"), [session("fix")]);
    remove(w.svc(), approved_removal(&w, "fix")).expect("succeeds");
    assert!(w.store.scratches.lock().expect("lock").is_empty());
}

#[test]
fn command_output_is_read_in_the_scratch_directory_only_while_it_exists() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(w.svc(), &agent("fix"), None, Some(&repo), w.harness()).expect("succeeds");
    let task: TaskId = "b1".parse().expect("visible");
    let read = || {
        command_output(w.svc(), &session("fix"), Path::new("/x"), None, &task).expect("succeeds");
    };
    read();
    exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    read();
    remove(w.svc(), approved_removal(&w, "fix")).expect("succeeds");
    read();
    let scratch = crate::testing::MemStore::scratch_path(&session("fix"));
    assert_eq!(
        *w.harnesses.0.outputs_read_in.lock().expect("lock"),
        [None, Some(scratch), None]
    );
    assert!(
        w.store.scratches.lock().expect("lock").is_empty(),
        "reading never makes one"
    );
}

fn approved_removal(w: &World, name: &str) -> Approved {
    plan_removal(
        w.svc(),
        removable(w.svc(), &session(name)).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
    .approve()
    .expect("succeeds")
}

fn pin_in(w: &World, name: &str) {
    w.store.pin(&session(name)).expect("succeeds");
}

fn pins(w: &World) -> Vec<SessionName> {
    w.store.pinned().expect("succeeds")
}

#[test]
fn removing_an_agent_unpins_it() {
    let w = World::new();
    w.existing_worktree("fix");
    w.existing_worktree("other");
    pin_in(&w, "fix");
    pin_in(&w, "other");
    remove(w.svc(), approved_removal(&w, "fix")).expect("succeeds");
    assert_eq!(pins(&w), [session("other")]);
}

#[test]
fn removing_a_session_without_a_worktree_unpins_it() {
    let w = World::new();
    w.add_session(
        "scratch",
        SessionStatus::Live {
            cwd: Some(w.vcs.root.path().into()),
        },
    );
    pin_in(&w, "scratch");
    remove(w.svc(), approved_removal(&w, "scratch")).expect("succeeds");
    assert_eq!(pins(&w), Vec::<SessionName>::new());
}

fn tidy(w: &World, catalogue: &discover::Catalogue) -> Refreshed {
    let refreshed = refresh(w.svc(), catalogue).expect("succeeds");
    unpin_vanished(w.svc(), &refreshed.vanished);
    refreshed
}

fn no_catalogue() -> discover::Catalogue {
    discover::Catalogue::default()
}

#[test]
fn a_pin_for_an_agent_deleted_outside_agent_is_dropped_and_pruned_even_with_a_record() {
    let w = World::new();
    w.existing_worktree("fix");
    w.store
        .put_record(
            &session("by-hand"),
            &AgentRecord::new("claude".parse().expect("parses"), None),
        )
        .expect("succeeds");
    pin_in(&w, "gone");
    pin_in(&w, "by-hand");
    pin_in(&w, "fix");
    let refreshed = tidy(&w, &no_catalogue());
    assert!(refreshed.snapshot.entry(&session("gone")).is_none());
    assert_eq!(
        refreshed
            .snapshot
            .pinned()
            .iter()
            .map(|(_, e)| e.name().clone())
            .collect::<Vec<_>>(),
        [session("fix")]
    );
    assert_eq!(pins(&w), [session("fix")]);
}

#[test]
fn the_plain_snapshot_never_writes_the_store() {
    let w = World::new();
    w.existing_worktree("fix");
    pin_in(&w, "gone");
    snapshot(w.svc()).expect("succeeds");
    assert_eq!(pins(&w), [session("gone")]);
}

#[test]
fn pins_survive_exited_sessions_idle_worktrees_and_repo_sessions_listed_or_not() {
    let w = World::new();
    w.existing_worktree("exited");
    w.existing_worktree("idle");
    w.add_session("exited", SessionStatus::Exited { cwd: None });
    list_repo(w.svc(), w.vcs.root.path()).expect("succeeds");
    for name in ["exited", "idle", "api", "elsewhere"] {
        pin_in(&w, name);
    }
    let catalogue = discover::Catalogue {
        repos: vec![RepoRoot::new("/src/elsewhere".into()).expect("absolute")],
        warnings: Vec::new(),
    };
    let all = [
        session("exited"),
        session("idle"),
        session("api"),
        session("elsewhere"),
    ];
    tidy(&w, &catalogue);
    assert_eq!(pins(&w), all);
    unlist_repo(w.svc(), w.vcs.root.path()).expect("succeeds");
    tidy(&w, &catalogue);
    assert_eq!(pins(&w), all);
}

#[test]
fn a_failed_discovery_prunes_no_pins() {
    let w = World::new();
    w.existing_worktree("fix");
    pin_in(&w, "fix");
    pin_in(&w, "gone");
    *w.vcs.listing_fails.lock().expect("lock") = true;
    let refreshed = tidy(&w, &no_catalogue());
    assert!(refreshed.snapshot.is_empty());
    assert!(!refreshed.warnings.is_empty());
    assert_eq!(pins(&w), [session("fix"), session("gone")]);
}

#[test]
fn a_worktree_whose_repo_went_missing_prunes_no_pins() {
    let w = World::new();
    let moved = w.existing_worktree("moved");
    w.existing_worktree("fix");
    pin_in(&w, "gone");
    w.vcs
        .not_repos
        .lock()
        .expect("lock")
        .push(moved.path().to_path_buf());
    tidy(&w, &no_catalogue());
    assert_eq!(pins(&w), [session("gone")]);
}

#[test]
fn a_leftover_worktree_dir_in_a_reachable_repo_doesnt_withhold_pruning() {
    let w = World::new();
    w.existing_worktree("fix");
    let junk = w.existing_worktree("junk");
    std::fs::remove_dir_all(w.vcs.root.path().join(".git/worktrees/junk")).expect("removes");
    w.vcs
        .not_repos
        .lock()
        .expect("lock")
        .push(junk.path().to_path_buf());
    pin_in(&w, "gone");
    let refreshed = tidy(&w, &no_catalogue());
    assert!(refreshed.warnings.is_empty(), "{:?}", refreshed.warnings);
    assert_eq!(pins(&w), Vec::<SessionName>::new());
}

#[test]
fn a_leftover_worktree_dir_whose_repo_is_unreachable_withholds_pruning() {
    let w = World::new();
    w.existing_worktree("fix");
    let moved = w.existing_worktree("moved");
    std::fs::remove_dir_all(w.vcs.root.path().join(".git")).expect("removes");
    w.vcs
        .not_repos
        .lock()
        .expect("lock")
        .push(moved.path().to_path_buf());
    pin_in(&w, "gone");
    let refreshed = tidy(&w, &no_catalogue());
    assert!(
        refreshed
            .warnings
            .iter()
            .any(|warning| matches!(warning, Warning::Orphaned { .. }))
    );
    assert_eq!(pins(&w), [session("gone")]);
}

#[test]
fn a_missing_catalogue_dir_doesnt_withhold_pruning_but_an_unreadable_one_does() {
    let w = World::new();
    w.existing_worktree("fix");
    pin_in(&w, "gone");
    let unreadable = |kind: io::ErrorKind| discover::Catalogue {
        repos: Vec::new(),
        warnings: vec![Warning::Catalogue {
            dir: "/repos".into(),
            error: kind.into(),
        }],
    };
    tidy(&w, &unreadable(io::ErrorKind::PermissionDenied));
    assert_eq!(pins(&w), [session("gone")]);
    tidy(&w, &unreadable(io::ErrorKind::NotFound));
    assert_eq!(pins(&w), Vec::<SessionName>::new());
}

#[test]
fn a_listed_repo_that_isnt_one_any_more_prunes_no_pins() {
    let w = World::new();
    w.existing_worktree("fix");
    let missing = RepoRoot::new("/mnt/drive/repo".into()).expect("absolute");
    w.store.list_repo(&missing).expect("succeeds");
    w.vcs
        .not_repos
        .lock()
        .expect("lock")
        .push(missing.path().to_path_buf());
    pin_in(&w, "gone");
    tidy(&w, &no_catalogue());
    assert_eq!(pins(&w), [session("gone")]);
}

#[test]
fn an_empty_worktrees_root_prunes_no_pins() {
    let w = World::new();
    list_repo(w.svc(), w.vcs.root.path()).expect("succeeds");
    pin_in(&w, "gone");
    tidy(&w, &no_catalogue());
    assert_eq!(pins(&w), [session("gone")]);
}

#[test]
fn pinning_an_unknown_name_is_refused_and_a_known_one_pinned() {
    let w = World::new();
    w.existing_worktree("fix");
    assert!(matches!(
        pin(w.svc(), &session("nope")),
        Err(Error::NotFound(n)) if n == session("nope")
    ));
    assert_eq!(pins(&w), Vec::<SessionName>::new());
    pin(w.svc(), &session("fix")).expect("succeeds");
    assert_eq!(pins(&w), [session("fix")]);
}

#[test]
fn removal_deletes_a_session_started_after_the_plan() {
    let w = World::new();
    w.existing_worktree("fix");
    let approved = plan_removal(
        w.svc(),
        removable(w.svc(), &session("fix")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds")
    .approve()
    .expect("succeeds");
    w.add_session("fix", SessionStatus::Live { cwd: None });
    remove(w.svc(), approved).expect("succeeds");
    assert_eq!(*w.host.deleted.lock().expect("lock"), [session("fix")]);
}

#[test]
fn sessions_without_worktrees_are_only_deleted() {
    let w = World::new();
    w.add_session(
        "api",
        SessionStatus::Live {
            cwd: Some(w.vcs.root.path().into()),
        },
    );
    let plan = plan_removal(
        w.svc(),
        removable(w.svc(), &session("api")).expect("succeeds"),
    )
    .expect("succeeds")
    .elsewhere()
    .expect("succeeds");
    assert_eq!(plan.deletes(), Deletes::Session);
    remove(w.svc(), plan.approve().expect("succeeds")).expect("succeeds");
    assert_eq!(w.host.deleted.lock().expect("lock").len(), 1);
    assert!(w.vcs.deleted.lock().expect("lock").is_empty());
}

#[test]
fn kill_is_resurrectable() {
    let w = World::new();
    w.add_session("fix", SessionStatus::Live { cwd: None });
    kill(w.svc(), &Running::new(session("fix"))).expect("succeeds");
    assert_eq!(
        w.host.sessions.lock().expect("lock")[0].status,
        SessionStatus::Exited { cwd: None }
    );
}

#[test]
fn sweep_never_touches_live_worktrees() {
    let w = World::new();
    let live = w.existing_worktree("live");
    std::fs::write(live.path().join("code.rs"), "fn main() {}").expect("writes");
    let gone = w.layout.worktree(&w.vcs.root, agent("gone"));
    std::fs::create_dir_all(gone.path().join("tmp/cache")).expect("creates");
    std::fs::create_dir_all(w.layout.trash().join("old-1")).expect("creates");

    sweep(&w.layout, &[live.clone(), gone.clone()]).expect("succeeds");
    assert!(live.path().join("code.rs").exists());
    assert!(!gone.path().exists());
    assert!(
        std::fs::read_dir(w.layout.trash())
            .expect("succeeds")
            .next()
            .is_none()
    );
}

#[test]
fn a_listed_repo_shows_with_nothing_running_until_its_forgotten() {
    let world = World::new();
    let svc = world.svc();
    assert!(snapshot(svc).expect("succeeds").0.is_empty());
    let root = world.vcs.root.path().to_path_buf();
    let listed = list_repo(svc, &root.join("src")).expect("succeeds");
    assert_eq!(
        listed,
        Listed {
            repo: world.vcs.root.clone(),
            listing: Listing::Added
        }
    );
    assert_eq!(
        list_repo(svc, &root).expect("succeeds").listing,
        Listing::AlreadyListed
    );
    let (snap, warnings) = snapshot(svc).expect("succeeds");
    assert!(warnings.is_empty(), "{warnings:?}");
    let repo = &snap.repos()[0];
    assert_eq!(
        (
            repo.name().as_ref(),
            repo.entries().len(),
            repo.first().presence()
        ),
        ("api", 1, None)
    );
    assert_eq!(
        unlist_repo(svc, &root).expect("succeeds").unlisting,
        Unlisting::Dropped
    );
    assert_eq!(
        unlist_repo(svc, &root).expect("succeeds").unlisting,
        Unlisting::NotListed
    );
    assert!(snapshot(svc).expect("succeeds").0.is_empty());
}

#[test]
fn a_repo_whose_name_cant_be_a_session_isnt_listed() {
    let world = World::new();
    let svc = world.svc();
    let long = world.vcs.root.path().join("../a-very-long-repository-name");
    let long = RepoRoot::new(long).expect("absolute");
    world
        .vcs
        .other_repos
        .lock()
        .expect("succeeds")
        .insert(long.path().to_path_buf(), long.clone());
    assert!(matches!(list_repo(svc, long.path()), Err(Error::Name(_))));
    assert_eq!(world.store.repos().expect("store"), Vec::new());
}

#[test]
fn forgetting_a_listed_path_inside_another_repo_drops_that_path_not_the_repo() {
    let world = World::new();
    let svc = world.svc();
    let inner = RepoRoot::new(world.vcs.root.path().join("vendor/thing")).expect("absolute");
    world.store.list_repo(&world.vcs.root).expect("store");
    world.store.list_repo(&inner).expect("store");
    assert_eq!(
        unlist_repo(svc, inner.path()).expect("succeeds"),
        Unlisted {
            repo: inner,
            unlisting: Unlisting::Dropped
        }
    );
    assert_eq!(
        world.store.repos().expect("store"),
        vec![world.vcs.root.clone()]
    );
    assert_eq!(
        unlist_repo(svc, &world.vcs.root.path().join("src"))
            .expect("succeeds")
            .repo,
        world.vcs.root,
        "an unlisted path falls back to the repo holding it"
    );
}

#[test]
fn a_listed_path_that_stopped_being_a_repo_warns_and_can_be_forgotten() {
    let world = World::new();
    let svc = world.svc();
    let gone = world.vcs.root.path().join("../gone");
    let gone = RepoRoot::new(gone).expect("absolute");
    world.store.list_repo(&gone).expect("store");
    world
        .vcs
        .not_repos
        .lock()
        .expect("succeeds")
        .push(gone.path().to_path_buf());
    let (snap, warnings) = snapshot(svc).expect("succeeds");
    assert!(snap.is_empty());
    assert_eq!(warnings.len(), 1);
    assert!(warnings[0].to_string().contains("isn't a git repo"));
    assert!(matches!(
        list_repo(svc, gone.path()),
        Err(Error::NotARepo(_))
    ));
    unlist_repo(svc, gone.path()).expect("succeeds");
    assert_eq!(world.store.repos().expect("store"), Vec::new());
}

#[test]
fn opening_a_repo_or_creating_an_agent_in_it_lists_it() {
    let world = World::new();
    let svc = world.svc();
    open_repo(svc, &world.vcs.root, world.harness()).expect("succeeds");
    assert_eq!(
        world.store.repos().expect("store"),
        vec![world.vcs.root.clone()]
    );
    world.store.unlist_repo(&world.vcs.root).expect("store");
    create(
        svc,
        &"fix".parse().expect("parses"),
        &world.vcs.root,
        None,
        world.harness(),
    )
    .expect("succeeds");
    assert_eq!(
        world.store.repos().expect("store"),
        vec![world.vcs.root.clone()]
    );
}

#[test]
fn an_agent_name_over_the_hosts_limit_is_refused_before_any_worktree_is_made() {
    let world = World::new();
    let svc = world.svc();
    let long: AgentName = "an-agent-name-over-the-limit".parse().expect("parses");
    assert!(matches!(
        create(svc, &long, &world.vcs.root, None, world.harness()),
        Err(Error::Name(NameError::TooLong { limit: 20, .. }))
    ));
    assert!(matches!(
        checkout(
            svc,
            &world.vcs.root,
            &on_branch("main-2"),
            Some(long.clone())
        ),
        Err(Error::Name(NameError::TooLong { .. }))
    ));
    assert!(!world.layout.worktree(&world.vcs.root, long).path().exists());
}

#[test]
fn attaching_here_starts_the_worktrees_agent_and_never_creates_one() {
    let world = World::new();
    let svc = world.svc();
    let fix = world.existing_worktree("fix");
    let launch = attach_here(svc, &fix, world.harness()).expect("succeeds");
    assert_eq!(launch.session.as_str(), "fix");
    let created = world.host.created.lock().expect("lock");
    assert_eq!(created.len(), 1);
    assert_eq!(created[0].1.cwd, fix.path());
    drop(created);

    let gone = world
        .layout
        .worktree(&world.vcs.root, "gone".parse().expect("parses"));
    std::fs::create_dir_all(gone.path()).expect("creates");
    assert!(matches!(
        attach_here(svc, &gone, world.harness()),
        Err(Error::WorktreeGone { .. })
    ));
}

#[test]
fn launching_marks_a_previously_finished_agent_as_booting() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    attach(w.svc(), &agent("fix"), None, Some(&repo), w.harness()).expect("succeeds");
    let long_ago = std::time::SystemTime::UNIX_EPOCH;
    let done = Activity::next(
        None,
        Reported::main(MainEvent::Finished {
            summary: None,
            running: Vec::new(),
            commands: crate::activity::CommandListing::Unknown,
        }),
        long_ago,
    );
    assert!(matches!(done.state, State::Done { .. }));
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), done);

    exec_spec(w.svc(), &session("fix"), Path::new("/x")).expect("succeeds");
    let activity = w
        .store
        .activities
        .lock()
        .expect("lock")
        .get(&session("fix"))
        .cloned()
        .expect("recorded");
    assert!(matches!(activity.state, State::Idle) && activity.session.is_booting());
    assert!(!activity.state.is_going(), "a launch isn't work");
    assert!(matches!(
        activity.session,
        crate::activity::Session::Launched {
            join: crate::activity::Join::Fresh(_),
            ..
        }
    ));
}

fn finished_long_ago() -> Activity {
    Activity::next(
        None,
        Reported::main(MainEvent::Finished {
            summary: None,
            running: Vec::new(),
            commands: crate::activity::CommandListing::Unknown,
        }),
        SystemTime::UNIX_EPOCH,
    )
}

fn hold_of_fix(w: &World) -> Option<Hold> {
    w.store
        .activities
        .lock()
        .expect("lock")
        .get(&session("fix"))
        .expect("recorded")
        .hold(SystemTime::now())
}

#[test]
fn a_record_from_an_earlier_run_reads_as_booting_as_soon_as_the_session_starts() {
    let w = World::new();
    w.existing_worktree("fix");
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), finished_long_ago());
    assert_eq!(hold_of_fix(&w), None, "the stale record says it is idle");
    attach(w.svc(), &agent("fix"), None, None, w.harness()).expect("succeeds");
    assert_eq!(hold_of_fix(&w), Some(Hold::Booting));
}

fn record_for_fix(w: &World) {
    w.store
        .put_record(
            &session("fix"),
            &AgentRecord::new(w.harness().id().clone(), None),
        )
        .expect("stores");
}

#[test]
fn a_session_agent_did_not_start_is_not_marked_when_it_resurrects() {
    let w = World::new();
    w.existing_worktree("fix");
    w.add_session("fix", SessionStatus::Exited { cwd: None });
    resurrect(w.svc(), &session("fix")).expect("succeeds");
    assert!(w.store.activities.lock().expect("lock").is_empty());
}

#[test]
fn a_session_that_cannot_be_created_ends_instead_of_booting_for_good() {
    let w = World::new();
    w.existing_worktree("fix");
    *w.host.create_fails.lock().expect("lock") = true;
    let result = attach(w.svc(), &agent("fix"), None, None, w.harness());
    assert!(matches!(result, Err(Error::Host(_))), "{result:?}");
    assert_eq!(hold_of_fix(&w), Some(Hold::Ended));
}

#[test]
fn a_launch_mark_that_cannot_be_written_does_not_stop_the_launch() {
    let w = World::new();
    record_for_fix(&w);
    *w.store.report_fails.lock().expect("lock") = true;
    let spec = exec_spec(w.svc(), &session("fix"), Path::new("/x"));
    assert!(spec.is_ok(), "{spec:?}");
}

#[test]
fn a_launch_that_cannot_start_the_harness_ends_instead_of_booting_for_good() {
    let w = World::new();
    let result = exec_spec(w.svc(), &session("fix"), Path::new("/x"));
    assert!(matches!(result, Err(Error::NoRecord(_))), "{result:?}");
    assert_eq!(hold_of_fix(&w), Some(Hold::Ended));
}

#[test]
fn resurrecting_an_exited_session_marks_its_record_booting_first() {
    let w = World::new();
    w.existing_worktree("fix");
    record_for_fix(&w);
    w.add_session("fix", SessionStatus::Exited { cwd: None });
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), finished_long_ago());
    attach(w.svc(), &agent("fix"), None, None, w.harness()).expect("succeeds");
    assert_eq!(hold_of_fix(&w), Some(Hold::Booting));
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), finished_long_ago());
    resurrect(w.svc(), &session("fix")).expect("succeeds");
    assert_eq!(hold_of_fix(&w), Some(Hold::Booting));
}

fn working_agent(w: &World, who: &str) -> Activity {
    let working = Activity::next(
        None,
        Reported::main(MainEvent::Prompted(Input::User("go".into()))),
        SystemTime::UNIX_EPOCH,
    );
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session(who), working.clone());
    working
}

fn stored_state(w: &World, who: &str) -> State {
    w.store
        .activities
        .lock()
        .expect("lock")
        .get(&session(who))
        .expect("recorded")
        .state
        .clone()
}

fn transcript() -> TranscriptRef {
    TranscriptRef::new("/t/session.jsonl")
}

fn stamp() -> TranscriptStamp {
    TranscriptStamp::new(10, None)
}

fn probing(w: &World, found: Probe) {
    *w.harnesses.0.probe.lock().expect("lock") = found;
}

fn standing_of(activity: &Activity) -> Standing {
    activity.standing().expect("going or stopped")
}

#[test]
fn a_transcript_ending_in_an_interrupt_stops_the_working_agent_it_was_read_for() {
    let w = World::new();
    let working = working_agent(&w, "fix");
    let marker = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(50);
    probing(&w, Probe::Interrupted(stamp(), marker));
    let (probe, moved) = probe_interrupt(
        w.svc(),
        &session("fix"),
        &transcript(),
        standing_of(&working),
        None,
    )
    .expect("succeeds");
    assert_eq!(probe, Probe::Interrupted(stamp(), marker));
    assert!(matches!(moved, Some(Move::Interrupted(..))));
    assert_eq!(stored_state(&w, "fix"), State::Interrupted);
    let stored = w.store.activities.lock().expect("lock")[&session("fix")].clone();
    assert_eq!(
        stored.standing().map(Standing::after),
        Some(marker),
        "it counts as interrupted from the record, so work landing within the lag still reads as going"
    );
}

#[test]
fn a_transcript_still_going_or_older_leaves_the_agent_working() {
    let w = World::new();
    let working = working_agent(&w, "fix");
    for found in [
        Probe::Going(stamp()),
        Probe::Older(stamp()),
        Probe::Unchanged,
        Probe::NoTranscript,
    ] {
        probing(&w, found);
        probe_interrupt(
            w.svc(),
            &session("fix"),
            &transcript(),
            standing_of(&working),
            None,
        )
        .expect("succeeds");
        assert!(stored_state(&w, "fix").is_going());
    }
}

#[test]
fn an_interrupt_found_after_a_newer_prompt_arrived_does_not_idle_the_newer_turn() {
    let w = World::new();
    let working = working_agent(&w, "fix");
    let asked_at = standing_of(&working);
    let newer = Activity::next(
        Some(working),
        Reported::main(MainEvent::Prompted(Input::User("again".into()))),
        SystemTime::UNIX_EPOCH,
    );
    w.store
        .activities
        .lock()
        .expect("lock")
        .insert(session("fix"), newer);
    probing(&w, Probe::Interrupted(stamp(), SystemTime::UNIX_EPOCH));
    probe_interrupt(w.svc(), &session("fix"), &transcript(), asked_at, None).expect("succeeds");
    assert!(stored_state(&w, "fix").is_going());
}

#[test]
fn an_interrupted_agent_whose_transcript_went_on_is_working_again() {
    let w = World::new();
    let working = working_agent(&w, "fix");
    probing(&w, Probe::Interrupted(stamp(), SystemTime::UNIX_EPOCH));
    probe_interrupt(
        w.svc(),
        &session("fix"),
        &transcript(),
        standing_of(&working),
        None,
    )
    .expect("succeeds");
    let stopped = w.store.activities.lock().expect("lock")[&session("fix")].clone();

    probing(&w, Probe::Interrupted(stamp(), SystemTime::UNIX_EPOCH));
    probe_interrupt(
        w.svc(),
        &session("fix"),
        &transcript(),
        standing_of(&stopped),
        None,
    )
    .expect("succeeds");
    assert_eq!(stored_state(&w, "fix"), State::Interrupted, "still stopped");

    probing(&w, Probe::Going(stamp()));
    probe_interrupt(
        w.svc(),
        &session("fix"),
        &transcript(),
        standing_of(&stopped),
        None,
    )
    .expect("succeeds");
    assert!(stored_state(&w, "fix").is_going());
}

mod restart;

fn branches(names: &[&str]) -> BTreeSet<BranchName> {
    names.iter().map(|n| branch(n)).collect()
}

#[test]
fn pull_requests_are_not_asked_for_origins_default_branch() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    *w.vcs.trunk.lock().expect("lock") = Some("origin/trunk".parse().expect("parses"));
    w.forge
        .by_branch
        .lock()
        .expect("lock")
        .insert(repo.clone(), Vec::new());
    branch_pull_requests(w.svc(), &repo, &branches(&["trunk", "main", "fix"])).expect("asks");
    assert_eq!(
        *w.forge.asked.lock().expect("lock"),
        [vec![branch("fix"), branch("main")]]
    );
}

#[test]
fn with_no_default_branch_known_main_and_master_are_left_out() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    w.forge
        .by_branch
        .lock()
        .expect("lock")
        .insert(repo.clone(), Vec::new());
    branch_pull_requests(w.svc(), &repo, &branches(&["main", "master", "fix"])).expect("asks");
    assert_eq!(*w.forge.asked.lock().expect("lock"), [vec![branch("fix")]]);
}

#[test]
fn only_the_default_branch_asks_the_forge_nothing() {
    let w = World::new();
    let repo = w.vcs.root.clone();
    assert_eq!(
        branch_pull_requests(w.svc(), &repo, &branches(&["main"])).expect("nothing to ask"),
        []
    );
    assert!(w.forge.asked.lock().expect("lock").is_empty());
}
