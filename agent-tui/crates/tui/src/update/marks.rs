use agent_core::model::Entry;
use agent_core::names::{InvalidPrompt, Prompt, SessionName};
use agent_core::ops::{RemovalPlan, Restart, RestartApproval};
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

use super::{Effect, Job, ctrl, drop_connection_to, edit, restart, unreachable_state};
use crate::cause::Cause;
use crate::marks::{Broadcast, Bulk, Gather, Gathering, Marks, Sending, Several, Skipped};
use crate::model::{
    Confirm, Cursor, Model, Overlay, Proposal, Reach, RestartAsk, Status, Ticket, Unrestartable,
};
use crate::worker::SendError;
use agent_core::model::Unstartable;

/// `V` in [1]: marks the agent under the cursor, or unmarks it.
pub(super) fn toggle(m: &mut Model) {
    match (m.selected_entry().map(|e| e.name().clone()), m.cursor()) {
        (Some(name), _) => {
            let tracked = m.track(&name);
            tracked.mark = tracked.mark.toggled();
        }
        (None, Some(Cursor::Repo(_))) => m.info("only agents can be marked"),
        (None, _) => m.info("select an agent to mark"),
    }
}

/// `Esc` in [1].
pub(super) fn clear(m: &mut Model) {
    if let Some(marks) = m.marks() {
        m.unmark(marks.iter());
    }
}

/// `s`, `r`, `d` and `D` while any agent is marked, outside the peek. A key
/// with Ctrl or Alt is left to its own binding.
pub(super) fn bulk_key(m: &mut Model, key: &KeyEvent) -> Option<Vec<Effect>> {
    if key
        .modifiers
        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT)
    {
        return None;
    }
    let KeyCode::Char(c @ ('s' | 'r' | 'd' | 'D')) = key.code else {
        return None;
    };
    let marks = m.marks()?;
    Some(match c {
        's' => {
            open_broadcast(m, marks);
            Vec::new()
        }
        'r' => request_restarts(m, &marks),
        'd' => {
            request_kills(m, &marks);
            Vec::new()
        }
        _ => request_removals(m, &marks),
    })
}

fn marked_entries(m: &Model, marks: &Marks) -> Vec<Entry> {
    marks
        .iter()
        .filter_map(|name| m.snapshot()?.entry(name).map(|(_, e)| e.clone()))
        .collect()
}

fn skipped(name: &SessionName, why: impl Into<String>) -> Skipped {
    Skipped {
        name: name.clone(),
        why: why.into(),
    }
}

fn open_broadcast(m: &mut Model, to: Marks) {
    match &m.broadcast {
        Broadcast::Sending(sending) => {
            let left = sending.waiting.len();
            m.info(format!("still sending to {left}"));
            return;
        }
        Broadcast::Idle => m.broadcast = Broadcast::Editing(crate::typed::Message::default()),
        Broadcast::Editing(_) => {}
    }
    m.overlay = Overlay::Broadcast(to);
}

pub(super) fn on_broadcast_key(m: &mut Model, to: Marks, key: &KeyEvent) -> Vec<Effect> {
    let room = crate::view::talk_room(m.size);
    let Broadcast::Editing(text) = &mut m.broadcast else {
        return Vec::new();
    };
    match key.code {
        KeyCode::Esc => {
            if text.is_blank() {
                m.broadcast = Broadcast::Idle;
            }
            return Vec::new();
        }
        KeyCode::Enter
            if key
                .modifiers
                .intersects(KeyModifiers::ALT | KeyModifiers::SHIFT) =>
        {
            text.insert('\n');
        }
        KeyCode::Enter => return send(m, to),
        _ if ctrl(key, 'j') => text.insert('\n'),
        _ => edit(text, key, room.map(|r| r.columns)),
    }
    if let Some(room) = room {
        text.reveal(room);
    }
    m.overlay = Overlay::Broadcast(to);
    Vec::new()
}

/// Inserts a paste into the broadcast box at its caret.
pub(super) fn paste(m: &mut Model, pasted: &str) {
    let room = crate::view::talk_room(m.size);
    if let Broadcast::Editing(text) = &mut m.broadcast {
        text.insert_str(pasted);
        if let Some(room) = room {
            text.reveal(room);
        }
    }
}

/// Types the message into every agent `to` names that nothing holds, and
/// keeps the others marked.
fn send(m: &mut Model, to: Marks) -> Vec<Effect> {
    let parsed = match &m.broadcast {
        Broadcast::Editing(text) => text.as_str().parse::<Prompt>(),
        Broadcast::Idle | Broadcast::Sending(_) => return Vec::new(),
    };
    let prompt = match parsed {
        Ok(prompt) => prompt,
        Err(InvalidPrompt::Empty) => {
            m.info("type a message first · Esc closes");
            m.overlay = Overlay::Broadcast(to);
            return Vec::new();
        }
        Err(InvalidPrompt::Control(c)) => {
            m.info(format!(
                "the message has a control character ({c:?}) · Esc closes"
            ));
            m.overlay = Overlay::Broadcast(to);
            return Vec::new();
        }
    };
    let mut waiting = Vec::new();
    let mut refused = Vec::new();
    let mut effects = Vec::new();
    for name in to.iter() {
        if let Some(why) = untypeable(m, name) {
            refused.push(skipped(name, why));
            continue;
        }
        let ticket = m.ticket();
        waiting.push((name.clone(), ticket));
        effects.push(Effect::Job(Job::Reply {
            to: name.clone(),
            prompt: prompt.clone(),
            ticket,
        }));
    }
    let Broadcast::Editing(text) = std::mem::take(&mut m.broadcast) else {
        return Vec::new();
    };
    let count = waiting.len();
    m.broadcast = Broadcast::Sending(Sending {
        text,
        waiting,
        sent: Vec::new(),
        refused,
        failed: Vec::new(),
    });
    m.info(format!("sending to {count}…"));
    finish_if_done(m);
    effects
}

/// What stops text being typed into `name` now, without what to do about
/// it, or `None` when nothing does.
fn untypeable(m: &Model, name: &SessionName) -> Option<String> {
    let Some(entry) = m.snapshot().and_then(|s| s.entry(name)).map(|(_, e)| e) else {
        return Some(format!("{name} is gone"));
    };
    match m.reachable(entry) {
        Err(why) => Some(unreachable_state(name, why)),
        Ok(to) => m.hold(to.name()).map(|hold| hold.says(name)),
    }
}

pub(super) fn on_sent(
    m: &mut Model,
    to: &SessionName,
    ticket: Ticket,
    result: Result<(), SendError>,
) {
    if let Broadcast::Sending(sending) = &mut m.broadcast {
        sending.answer(to, ticket, result);
    }
    finish_if_done(m);
}

/// Once every agent has answered: one status line, the agents typed into
/// unmarked, and the text kept for a retry when any wasn't.
fn finish_if_done(m: &mut Model) {
    if !matches!(&m.broadcast, Broadcast::Sending(sending) if sending.is_done()) {
        return;
    }
    let Broadcast::Sending(sending) = std::mem::take(&mut m.broadcast) else {
        return;
    };
    m.unmark(&sending.sent);
    let (text, kind) = sending.summary();
    m.status = Some(Status {
        text,
        kind,
        at: m.clock.mono,
    });
    if !sending.refused.is_empty() || !sending.failed.is_empty() {
        m.broadcast = Broadcast::Editing(sending.text);
    }
}

fn request_kills(m: &mut Model, marks: &Marks) {
    let mut go = Vec::new();
    let mut left = Vec::new();
    for entry in marked_entries(m, marks) {
        let name = entry.name();
        match m.reach(&entry) {
            Reach::Other {
                kill: Some(running),
                ..
            } => go.push(running),
            Reach::Other { .. } => left.push(skipped(name, "not running")),
            Reach::Own => left.push(skipped(name, "this TUI runs in it")),
            Reach::Restarting => left.push(skipped(name, "restarting")),
        }
    }
    match Several::of(go) {
        Some(go) => {
            m.overlay = Overlay::Confirm(Confirm::MarkedKills(Bulk { go, skipped: left }));
        }
        None => m.error(crate::marks::nothing_to_do("kill", &left)),
    }
}

fn request_removals(m: &mut Model, marks: &Marks) -> Vec<Effect> {
    let mut asked = Vec::new();
    let mut left = Vec::new();
    let mut effects = Vec::new();
    for entry in marked_entries(m, marks) {
        let name = entry.name();
        match m.reach(&entry) {
            Reach::Other {
                remove: Some(target),
                ..
            } => {
                let ticket = m.ticket();
                asked.push((ticket, name.clone()));
                effects.push(Effect::Job(Job::PlanRemoval { target, ticket }));
            }
            Reach::Other { remove: None, .. } => left.push(skipped(name, "nothing to remove")),
            Reach::Own => left.push(skipped(name, "this TUI runs in it")),
            Reach::Restarting => left.push(skipped(name, "restarting")),
        }
    }
    if asked.is_empty() {
        m.error(crate::marks::nothing_to_do("remove", &left));
        return Vec::new();
    }
    m.overlay = Overlay::Gathering(Box::new(Gathering::Removals(Gather::new(asked, left))));
    effects
}

fn request_restarts(m: &mut Model, marks: &Marks) -> Vec<Effect> {
    let mut asked = Vec::new();
    let mut left = Vec::new();
    let mut effects = Vec::new();
    for entry in marked_entries(m, marks) {
        let name = entry.name();
        match m.reach(&entry) {
            Reach::Other {
                restart: Ok(at), ..
            } => {
                let ticket = m.ticket();
                asked.push((ticket, name.clone()));
                effects.push(Effect::Job(Job::PlanRestart { at: *at, ticket }));
            }
            Reach::Other {
                restart: Err(why), ..
            } => left.push(skipped(name, unrestartable(why))),
            Reach::Own => left.push(skipped(name, "this TUI runs in it")),
            Reach::Restarting => left.push(skipped(name, "already restarting")),
        }
    }
    if asked.is_empty() {
        m.error(crate::marks::nothing_to_do("restart", &left));
        return Vec::new();
    }
    m.overlay = Overlay::Gathering(Box::new(Gathering::Restarts(Gather::new(asked, left))));
    effects
}

fn unrestartable(why: Unrestartable) -> String {
    match why {
        Unrestartable::NoSession => "no session".to_string(),
        Unrestartable::Nowhere(Unstartable::NotOurs) => "agent didn't start it".to_string(),
        Unrestartable::Nowhere(Unstartable::Unhosted(why)) => why.to_string(),
    }
}

/// Whether the bulk confirmation being gathered waits on the removal plan
/// `ticket` asked for.
pub(super) fn awaits_removal(m: &Model, ticket: Ticket) -> bool {
    matches!(&m.overlay, Overlay::Gathering(g) if matches!(g.as_ref(), Gathering::Removals(gather) if gather.awaits(ticket)))
}

pub(super) fn awaits_restart(m: &Model, ticket: Ticket) -> bool {
    matches!(&m.overlay, Overlay::Gathering(g) if matches!(g.as_ref(), Gathering::Restarts(gather) if gather.awaits(ticket)))
}

pub(super) fn on_removal_planned(
    m: &mut Model,
    ticket: Ticket,
    result: Result<RemovalPlan, Cause>,
) -> Vec<Effect> {
    if let Overlay::Gathering(g) = &mut m.overlay
        && let Gathering::Removals(gather) = g.as_mut()
    {
        gather.answer(ticket, result.map_err(|e| e.first_line()));
    }
    confirm_if_gathered(m);
    Vec::new()
}

pub(super) fn on_restart_planned(
    m: &mut Model,
    ticket: Ticket,
    result: Result<RestartApproval, Cause>,
) -> Vec<Effect> {
    if let Overlay::Gathering(g) = &mut m.overlay
        && let Gathering::Restarts(gather) = g.as_mut()
    {
        gather.answer(ticket, result.map_err(|e| e.first_line()));
    }
    confirm_if_gathered(m);
    Vec::new()
}

/// Once every plan has answered, the confirmation listing them, or an
/// error when none can go ahead.
fn confirm_if_gathered(m: &mut Model) {
    let done = match &m.overlay {
        Overlay::Gathering(g) => match g.as_ref() {
            Gathering::Restarts(gather) => gather.is_done(),
            Gathering::Removals(gather) => gather.is_done(),
        },
        _ => false,
    };
    if !done {
        return;
    }
    let Overlay::Gathering(gathering) = std::mem::replace(&mut m.overlay, Overlay::None) else {
        return;
    };
    match *gathering {
        Gathering::Restarts(gather) => {
            let asks = gather.planned.into_iter().map(|go| {
                let windows = m.company(&go.plan().name()).windows().cloned();
                RestartAsk { go, windows }
            });
            match Several::of(asks.collect::<Vec<_>>()) {
                Some(go) => {
                    m.overlay = Overlay::Confirm(Confirm::MarkedRestarts(Box::new(Bulk {
                        go,
                        skipped: gather.skipped,
                    })));
                }
                None => m.error(crate::marks::nothing_to_do("restart", &gather.skipped)),
            }
        }
        Gathering::Removals(gather) => {
            match Several::of(gather.planned.into_iter().map(Proposal::from)) {
                Some(go) => {
                    m.overlay = Overlay::Confirm(Confirm::MarkedRemovals(Box::new(Bulk {
                        go,
                        skipped: gather.skipped,
                    })));
                }
                None => m.error(crate::marks::nothing_to_do("remove", &gather.skipped)),
            }
        }
    }
}

/// What a key does in a bulk confirmation. The agents acted on are
/// unmarked, the skipped ones stay marked.
pub(super) fn on_confirm_key(m: &mut Model, confirm: Confirm, code: KeyCode) -> Vec<Effect> {
    match (confirm, code) {
        (Confirm::MarkedKills(bulk), KeyCode::Char('y') | KeyCode::Enter) => {
            let kills = bulk.go.into_vec();
            m.unmark(kills.iter().map(agent_core::model::Running::name));
            kills
                .into_iter()
                .map(|running| {
                    drop_connection_to(m, running.name());
                    Effect::Job(Job::Kill(running))
                })
                .collect()
        }
        (Confirm::MarkedRemovals(bulk), KeyCode::Char(key)) if key == bulk.go_key() => {
            let approved: Vec<_> = bulk.go.into_vec().into_iter().map(Proposal::go).collect();
            let names: Vec<SessionName> = approved
                .iter()
                .map(agent_core::ops::Approved::name)
                .collect();
            m.unmark(&names);
            approved
                .into_iter()
                .flat_map(|approved| super::remove(m, approved))
                .collect()
        }
        (Confirm::MarkedRestarts(bulk), KeyCode::Char('y') | KeyCode::Enter) => {
            let restarts: Vec<Restart> =
                bulk.go.into_vec().into_iter().map(RestartAsk::go).collect();
            let names: Vec<SessionName> = restarts.iter().map(Restart::name).collect();
            m.unmark(&names);
            restart::begin(m, restarts)
        }
        (confirm, _) => {
            m.overlay = Overlay::Confirm(confirm);
            Vec::new()
        }
    }
}
