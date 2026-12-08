use super::*;
use crate::fixtures::fleet;
use crate::marks::{Broadcast, Mark};
use agent_core::testing::{Doing, World};

fn on(m: &mut Model, agent: &str) {
    m.set_cursor(Cursor::Entry(name(agent)));
}

fn mark(m: &mut Model, agents: &[&str]) {
    for agent in agents {
        on(m, agent);
        update(m, key(KeyCode::Char('V')));
    }
}

/// The marked agents, sorted.
fn marked(m: &Model) -> Vec<String> {
    let mut names: Vec<String> = m
        .marks()
        .into_iter()
        .flat_map(crate::marks::Several::into_vec)
        .map(|name| name.to_string())
        .collect();
    names.sort();
    names
}

fn said(m: &Model) -> Option<String> {
    m.status.as_ref().map(|status| status.text.clone())
}

fn hint(m: &Model, keys: &str) -> Option<String> {
    crate::keymap::footer(&Situation::of(m), &crate::keymap::Spelling::default())
        .into_iter()
        .find(|h| h.keys == keys)
        .map(|h| h.label.into_owned())
}

fn sent_to(effects: &[Effect]) -> Vec<(String, Ticket)> {
    effects
        .iter()
        .filter_map(|e| match e {
            Effect::Job(Job::Reply { to, ticket, .. }) => Some((to.to_string(), *ticket)),
            _ => None,
        })
        .collect()
}

#[test]
fn capital_v_marks_the_agent_under_the_cursor_and_again_unmarks_it() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2"]);
    assert_eq!(marked(&m), ["auth-refresh-2", "payroll-fix-3"]);
    assert_eq!(m.mark(&name("payroll-fix-3")), Mark::Marked);
    mark(&mut m, &["payroll-fix-3"]);
    assert_eq!(marked(&m), ["auth-refresh-2"]);
    assert_eq!(
        m.selected_entry().map(|e| e.name().to_string()).as_deref(),
        Some("payroll-fix-3"),
        "the cursor stays"
    );
}

#[test]
fn marks_last_across_tabs_and_repos() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "docs-sweep-6"]);
    update(&mut m, key(KeyCode::Char(']')));
    update(&mut m, key(KeyCode::Char(']')));
    assert_eq!(marked(&m), ["docs-sweep-6", "payroll-fix-3"]);
}

#[test]
fn capital_v_marks_in_the_needs_you_tab_and_the_bulk_keys_act_there() {
    let mut m = fleet(10);
    m.show_view(crate::model::Tab::NeedsYou);
    let mut first_two: Vec<String> = m.needs_you()[..2].iter().map(ToString::to_string).collect();
    update(&mut m, key(KeyCode::Char('V')));
    update(&mut m, key(KeyCode::Char('j')));
    update(&mut m, key(KeyCode::Char('V')));
    first_two.sort();
    assert_eq!(marked(&m), first_two);
    assert_eq!(hint(&m, "d").as_deref(), Some("kill 2"));
}

#[test]
fn a_repo_row_cant_be_marked() {
    let mut m = fleet(10);
    m.show_view(crate::model::Tab::Overview);
    let repo = m
        .snapshot()
        .expect("loaded")
        .repos()
        .iter()
        .find(|r| r.name() == "heucristic0")
        .expect("a repo")
        .key()
        .clone();
    m.set_cursor(Cursor::Repo(repo));
    assert!(m.selected_entry().is_none());
    assert!(update(&mut m, key(KeyCode::Char('V'))).is_empty());
    assert_eq!(marked(&m), Vec::<String>::new());
    assert_eq!(said(&m).as_deref(), Some("only agents can be marked"));
}

#[test]
fn esc_in_the_list_clears_every_mark() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2", "docs-sweep-6"]);
    assert!(update(&mut m, key(KeyCode::Esc)).is_empty());
    assert_eq!(marked(&m), Vec::<String>::new());
    assert!(matches!(m.panel, Panel::Agents));
}

#[test]
fn a_mark_goes_when_its_agent_leaves_the_snapshot_and_doesnt_come_back_with_it() {
    let mut m = model(&[]);
    mark(&mut m, &["fix", "web"]);
    assert_eq!(marked(&m), ["fix", "web"]);
    update(&mut m, Msg::Snapshot(Ok((snapshot_with(&[]), Vec::new()))));
    assert_eq!(marked(&m), ["web"]);
    let sessions = vec![SessionInfo {
        name: name("fix"),
        status: SessionStatus::Live {
            cwd: Some("/w/api/fix".into()),
        },
    }];
    update(
        &mut m,
        Msg::Snapshot(Ok((snapshot(sessions, &[]), Vec::new()))),
    );
    assert_eq!(marked(&m), ["web"], "fix is back unmarked");
}

#[test]
fn the_footer_offers_the_bulk_keys_only_while_agents_are_marked() {
    let mut m = fleet(10);
    on(&mut m, "payroll-fix-3");
    assert_eq!(hint(&m, "s").as_deref(), Some("send"));
    assert_eq!(hint(&m, "V").as_deref(), Some("mark"));
    assert_eq!(hint(&m, "Esc"), None);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2"]);
    on(&mut m, "payroll-fix-3");
    assert_eq!(hint(&m, "s").as_deref(), Some("send to 2"));
    assert_eq!(hint(&m, "r").as_deref(), Some("restart 2"));
    assert_eq!(hint(&m, "d").as_deref(), Some("kill 2"));
    assert_eq!(hint(&m, "D").as_deref(), Some("remove 2"));
    assert_eq!(hint(&m, "V").as_deref(), Some("unmark"));
    assert_eq!(hint(&m, "Esc").as_deref(), Some("clear marks"));
    update(&mut m, key(KeyCode::Esc));
    assert_eq!(hint(&m, "s").as_deref(), Some("send"));
    assert_eq!(hint(&m, "Esc"), None);
}

#[test]
fn the_peek_keeps_its_own_send_while_agents_are_marked() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2"]);
    crate::fixtures::connect(&mut m, "payroll-fix-3", crate::model::Mode::Nav);
    m.peek = Some(crate::model::Peek::Pane);
    assert_eq!(hint(&m, "s").as_deref(), Some("send"));
    update(&mut m, key(KeyCode::Char('s')));
    assert!(matches!(&m.overlay, Overlay::Talk(to) if to.as_str() == "payroll-fix-3"));
}

/// Marks a sendable trio and one asking agent, then sends `hi` to them.
fn broadcast() -> (Model, Vec<Effect>) {
    let mut m = fleet(10);
    mark(
        &mut m,
        &[
            "heucristic0",
            "rate-limit-1",
            "auth-refresh-2",
            "payroll-fix-3",
        ],
    );
    update(&mut m, key(KeyCode::Char('s')));
    assert!(
        matches!(&m.overlay, Overlay::Broadcast(to) if to.count().get() == 4),
        "one box for every marked agent"
    );
    type_text(&mut m, "hi");
    let effects = update(&mut m, key(KeyCode::Enter));
    (m, effects)
}

#[test]
fn a_bulk_send_types_into_every_agent_nothing_holds_and_keeps_the_refused_marked() {
    let (mut m, effects) = broadcast();
    assert_eq!(replies(&effects), ["hi", "hi", "hi"]);
    let mut sent = sent_to(&effects);
    sent.sort();
    assert_eq!(
        sent.iter().map(|(to, _)| to.as_str()).collect::<Vec<_>>(),
        ["auth-refresh-2", "payroll-fix-3", "rate-limit-1"],
        "heucristic0 is asking, so nothing is typed into it"
    );
    assert!(matches!(m.overlay, Overlay::None));
    for (to, ticket) in [&sent[0], &sent[2]] {
        update(
            &mut m,
            Msg::Sent {
                to: name(to),
                ticket: *ticket,
                result: Ok(()),
            },
        );
    }
    assert_eq!(
        marked(&m),
        [
            "auth-refresh-2",
            "heucristic0",
            "payroll-fix-3",
            "rate-limit-1"
        ],
        "nothing changes until every agent has answered"
    );
    let (last, ticket) = &sent[1];
    update(
        &mut m,
        Msg::Sent {
            to: name(last),
            ticket: *ticket,
            result: Err(SendError::Held(Hold::Booting)),
        },
    );
    assert_eq!(marked(&m), ["heucristic0", "payroll-fix-3"]);
    assert_eq!(
        m.shown_status(),
        Some((
            "sent 2 · heucristic0 is asking (not sent) · payroll-fix-3 is still booting (not sent)"
                .to_string(),
            StatusKind::Warning
        ))
    );
    update(&mut m, key(KeyCode::Char('s')));
    assert!(
        matches!(&m.overlay, Overlay::Broadcast(to) if to.count().get() == 2),
        "a second s goes to the refused ones only"
    );
    assert!(matches!(&m.broadcast, Broadcast::Editing(text) if text.as_str() == "hi"));
}

#[test]
fn a_bulk_send_leaves_each_agents_own_box_alone() {
    let (m, _) = broadcast();
    for agent in ["rate-limit-1", "auth-refresh-2", "payroll-fix-3"] {
        assert!(
            m.tracked(&name(agent))
                .and_then(|t| t.compose.as_ref())
                .is_none()
        );
    }
}

#[test]
fn a_bulk_send_that_reaches_everyone_unmarks_them_and_clears_the_text() {
    let mut m = fleet(10);
    mark(&mut m, &["rate-limit-1", "auth-refresh-2"]);
    update(&mut m, key(KeyCode::Char('s')));
    type_text(&mut m, "go");
    let effects = update(&mut m, key(KeyCode::Enter));
    for (to, ticket) in sent_to(&effects) {
        update(
            &mut m,
            Msg::Sent {
                to: name(&to),
                ticket,
                result: Ok(()),
            },
        );
    }
    assert_eq!(marked(&m), Vec::<String>::new());
    assert_eq!(said(&m).as_deref(), Some("sent 2"));
    assert!(matches!(m.broadcast, Broadcast::Idle));
}

#[test]
fn d_with_marks_confirms_once_and_kills_every_running_one() {
    let mut m = fleet(10);
    mark(
        &mut m,
        &["payroll-fix-3", "auth-refresh-2", "leave-request-7"],
    );
    assert!(update(&mut m, key(KeyCode::Char('d'))).is_empty());
    let Overlay::Confirm(Confirm::MarkedKills(bulk)) = &m.overlay else {
        panic!("one confirmation");
    };
    assert_eq!(bulk.go.count().get(), 2);
    assert_eq!(bulk.skipped.len(), 1, "leave-request-7 has exited");
    let effects = update(&mut m, key(KeyCode::Char('y')));
    let killed: Vec<String> = effects
        .iter()
        .filter_map(|e| match e {
            Effect::Job(Job::Kill(running)) => Some(running.name().to_string()),
            _ => None,
        })
        .collect();
    assert_eq!(killed, ["auth-refresh-2", "payroll-fix-3"]);
    assert_eq!(
        marked(&m),
        ["leave-request-7"],
        "the skipped one stays marked"
    );
}

#[test]
fn r_with_marks_plans_each_then_confirms_once_and_restarts_them_all() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2"]);
    let effects = update(&mut m, key(KeyCode::Char('r')));
    let asked: Vec<Ticket> = effects
        .iter()
        .filter_map(|e| match e {
            Effect::Job(Job::PlanRestart { ticket, .. }) => Some(*ticket),
            _ => None,
        })
        .collect();
    assert_eq!(asked.len(), 2);
    assert!(matches!(m.overlay, Overlay::Gathering(_)));
    let world = World::new();
    for (ticket, (agent, doing)) in asked.into_iter().zip([
        ("auth-refresh-2", Doing::Idle),
        ("payroll-fix-3", Doing::Working),
    ]) {
        update(
            &mut m,
            Msg::RestartPlanned {
                ticket,
                result: Ok(crate::fixtures::restart_approval(&world, agent, doing)),
            },
        );
    }
    let Overlay::Confirm(Confirm::MarkedRestarts(bulk)) = &m.overlay else {
        panic!("one confirmation, though one is idle");
    };
    assert_eq!(bulk.go.count().get(), 2);
    let effects = update(&mut m, key(KeyCode::Enter));
    let restarted: Vec<String> = effects
        .iter()
        .filter_map(|e| match e {
            Effect::Restart(restarts) => Some(restarts.iter().map(|r| r.name().to_string())),
            _ => None,
        })
        .flatten()
        .collect();
    assert_eq!(restarted, ["auth-refresh-2", "payroll-fix-3"]);
    assert!(
        m.restarting(&name("payroll-fix-3")),
        "the restart machinery R uses carries them"
    );
    assert_eq!(marked(&m), Vec::<String>::new());
}

#[test]
fn a_plan_answering_after_esc_opens_nothing() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3"]);
    let effects = update(&mut m, key(KeyCode::Char('D')));
    let Some(ticket) = effects.iter().find_map(|e| match e {
        Effect::Job(Job::PlanRemoval { ticket, .. }) => Some(*ticket),
        _ => None,
    }) else {
        panic!("a removal is planned");
    };
    update(&mut m, key(KeyCode::Esc));
    assert!(matches!(m.overlay, Overlay::None));
    update(
        &mut m,
        Msg::RemovalPlanned {
            ticket,
            result: Err(crate::cause::Cause::message("late".into())),
        },
    );
    assert!(matches!(m.overlay, Overlay::None));
    assert_eq!(marked(&m), ["payroll-fix-3"]);
}

#[test]
fn d_with_only_unkillable_marks_says_why_and_opens_nothing() {
    let mut m = fleet(10);
    mark(&mut m, &["leave-request-7", "triage-flow-8"]);
    update(&mut m, key(KeyCode::Char('d')));
    assert!(matches!(m.overlay, Overlay::None));
    assert_eq!(
        said(&m).as_deref(),
        Some("can't kill leave-request-7: not running · triage-flow-8: not running")
    );
}

fn removal_plan(world: &World, agent: &str) -> agent_core::ops::RemovalPlan {
    world.agent(agent, Doing::Idle);
    let target = agent_core::ops::removable(world.svc(), &name(agent)).expect("removable");
    agent_core::ops::plan_removal(world.svc(), target)
        .expect("plans")
        .elsewhere()
        .expect("not own")
}

#[test]
fn capital_d_with_marks_confirms_once_and_removes_every_planned_one() {
    let mut m = fleet(10);
    mark(&mut m, &["payroll-fix-3", "auth-refresh-2", "obs-layout-4"]);
    let effects = update(&mut m, key(KeyCode::Char('D')));
    let asked: Vec<Ticket> = effects
        .iter()
        .filter_map(|e| match e {
            Effect::Job(Job::PlanRemoval { ticket, .. }) => Some(*ticket),
            _ => None,
        })
        .collect();
    assert_eq!(asked.len(), 3);
    let world = World::new();
    let results = [
        Ok(removal_plan(&world, "auth-refresh-2")),
        Ok(removal_plan(&world, "payroll-fix-3")),
        Err(crate::cause::Cause::message("git broke".into())),
    ];
    for (ticket, result) in asked.into_iter().zip(results) {
        assert!(
            matches!(m.overlay, Overlay::Gathering(_)),
            "still gathering"
        );
        update(&mut m, Msg::RemovalPlanned { ticket, result });
    }
    let Overlay::Confirm(Confirm::MarkedRemovals(bulk)) = &m.overlay else {
        panic!("one confirmation");
    };
    assert_eq!(bulk.go.count().get(), 2);
    assert_eq!(bulk.skipped.len(), 1, "the plan that failed");
    let key_to_go = bulk.go_key();
    let effects = update(&mut m, key(KeyCode::Char(key_to_go)));
    let removed: Vec<String> = effects
        .iter()
        .filter_map(|e| match e {
            Effect::Job(Job::Remove(approved)) => Some(approved.name().to_string()),
            _ => None,
        })
        .collect();
    assert_eq!(removed, ["auth-refresh-2", "payroll-fix-3"]);
    assert_eq!(
        marked(&m),
        ["obs-layout-4"],
        "the one that failed stays marked"
    );
}
