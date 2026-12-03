//! Agents marked in [1], which `s`, `r`, `d` and `D` act on together while
//! any are marked, and what those bulk actions hold while they run.

use std::num::NonZeroUsize;

use agent_core::names::SessionName;
use agent_core::ops::{RemovalPlan, RestartApproval};

use crate::model::{Proposal, StatusKind, Ticket};
use crate::typed::Message;
use crate::worker::SendError;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Mark {
    #[default]
    Unmarked,
    Marked,
}

impl Mark {
    pub fn toggled(self) -> Self {
        match self {
            Self::Unmarked => Self::Marked,
            Self::Marked => Self::Unmarked,
        }
    }
}

/// At least one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Several<T> {
    first: T,
    rest: Vec<T>,
}

impl<T> Several<T> {
    pub fn of(items: impl IntoIterator<Item = T>) -> Option<Self> {
        let mut items = items.into_iter();
        let first = items.next()?;
        Some(Self {
            first,
            rest: items.collect(),
        })
    }

    pub fn count(&self) -> NonZeroUsize {
        NonZeroUsize::MIN.saturating_add(self.rest.len())
    }

    pub fn iter(&self) -> impl Iterator<Item = &T> {
        std::iter::once(&self.first).chain(&self.rest)
    }

    pub fn into_vec(self) -> Vec<T> {
        let mut all = Vec::with_capacity(self.rest.len() + 1);
        all.push(self.first);
        all.extend(self.rest);
        all
    }
}

/// The marked agents, in the order the snapshot lists them.
pub type Marks = Several<SessionName>;

/// An agent a bulk action leaves alone, and why, as a status line or a
/// confirmation row says it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Skipped {
    pub name: SessionName,
    pub why: String,
}

/// The message written for every marked agent. Each agent's own box and
/// its quotes and review comments are separate from it.
#[derive(Default)]
pub enum Broadcast {
    #[default]
    Idle,
    /// Kept across the box closing, and after a send some agents refused.
    Editing(Message),
    Sending(Sending),
}

impl Broadcast {
    pub fn holds_work(&self) -> bool {
        match self {
            Self::Idle => false,
            Self::Editing(text) => !text.is_blank(),
            Self::Sending(_) => true,
        }
    }

    pub fn awaits(&self, to: &SessionName, ticket: Ticket) -> bool {
        match self {
            Self::Sending(sending) => sending
                .waiting
                .iter()
                .any(|(name, t)| name == to && *t == ticket),
            Self::Idle | Self::Editing(_) => false,
        }
    }
}

/// A broadcast with the worker: whom it still waits on and what the others
/// came to.
pub struct Sending {
    pub text: Message,
    pub waiting: Vec<(SessionName, Ticket)>,
    pub sent: Vec<SessionName>,
    pub refused: Vec<Skipped>,
    pub failed: Vec<Skipped>,
}

impl Sending {
    /// Records `to`'s answer. An answer nothing waits on is ignored.
    pub fn answer(&mut self, to: &SessionName, ticket: Ticket, result: Result<(), SendError>) {
        let Some(at) = self
            .waiting
            .iter()
            .position(|(name, t)| name == to && *t == ticket)
        else {
            return;
        };
        self.waiting.remove(at);
        let name = to.clone();
        match result {
            Ok(()) => self.sent.push(name),
            Err(SendError::Held(hold)) => self.refused.push(Skipped {
                why: hold.says(&name),
                name,
            }),
            Err(SendError::Failed(e)) => self.failed.push(Skipped {
                why: format!("couldn't send to {name}: {e}"),
                name,
            }),
        }
    }

    pub fn is_done(&self) -> bool {
        self.waiting.is_empty()
    }

    /// `sent 2 · x is asking (not sent)`, an error when any failed and a
    /// warning when any refused.
    pub fn summary(&self) -> (String, StatusKind) {
        let mut parts = Vec::new();
        if !self.sent.is_empty() {
            parts.push(format!("sent {}", self.sent.len()));
        }
        parts.extend(self.refused.iter().map(|r| format!("{} (not sent)", r.why)));
        parts.extend(self.failed.iter().map(|f| f.why.clone()));
        let kind = match (self.failed.is_empty(), self.refused.is_empty()) {
            (false, _) => StatusKind::Error,
            (true, false) => StatusKind::Warning,
            (true, true) => StatusKind::Info,
        };
        (parts.join(" · "), kind)
    }
}

/// The plans `r` or `D` asked for each marked agent, until the last
/// arrives and the confirmation replaces it.
pub enum Gathering {
    Restarts(Gather<RestartApproval>),
    Removals(Gather<RemovalPlan>),
}

impl Gathering {
    pub fn title(&self) -> String {
        match self {
            Self::Restarts(gather) => format!("Restart {} marked", gather.asked()),
            Self::Removals(gather) => format!("Remove {} marked", gather.asked()),
        }
    }

    pub fn checking(&self) -> &'static str {
        match self {
            Self::Restarts(_) => "checking what would be interrupted…",
            Self::Removals(_) => "checking what would be lost…",
        }
    }
}

pub struct Gather<T> {
    waiting: Vec<(Ticket, SessionName)>,
    pub planned: Vec<T>,
    pub skipped: Vec<Skipped>,
}

impl<T> Gather<T> {
    /// Waits on a plan for each of `asked`. Those in `skipped` aren't asked.
    pub fn new(asked: Vec<(Ticket, SessionName)>, skipped: Vec<Skipped>) -> Self {
        Self {
            waiting: asked,
            planned: Vec::new(),
            skipped,
        }
    }

    pub fn awaits(&self, ticket: Ticket) -> bool {
        self.waiting.iter().any(|(t, _)| *t == ticket)
    }

    fn asked(&self) -> usize {
        self.waiting.len() + self.planned.len() + self.skipped.len()
    }

    /// Records the plan `ticket` asked for, or why it couldn't be made. An
    /// answer nothing waits on is ignored.
    pub fn answer(&mut self, ticket: Ticket, result: Result<T, String>) {
        let Some(at) = self.waiting.iter().position(|(t, _)| *t == ticket) else {
            return;
        };
        let (_, name) = self.waiting.remove(at);
        match result {
            Ok(plan) => self.planned.push(plan),
            Err(why) => self.skipped.push(Skipped { name, why }),
        }
    }

    pub fn is_done(&self) -> bool {
        self.waiting.is_empty()
    }
}

/// What a bulk confirmation goes ahead with, and the marked agents it
/// leaves alone.
pub struct Bulk<T> {
    pub go: Several<T>,
    pub skipped: Vec<Skipped>,
}

impl Bulk<Proposal> {
    /// `y`, or `Y` when any of them would lose work.
    pub fn go_key(&self) -> char {
        if self.loses_work() { 'Y' } else { 'y' }
    }

    pub fn loses_work(&self) -> bool {
        self.go.iter().any(|p| matches!(p, Proposal::Hazardous(_)))
    }
}

/// `can't kill a: why · b: why`, for a bulk action nothing was left to do.
pub fn nothing_to_do(verb: &str, skipped: &[Skipped]) -> String {
    let reasons: Vec<String> = skipped
        .iter()
        .map(|s| format!("{}: {}", s.name, s.why))
        .collect();
    format!("can't {verb} {}", reasons.join(" · "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn several_is_never_empty_and_keeps_its_order() {
        assert!(Several::<u8>::of([]).is_none());
        let three = Several::of([3, 1, 2]).expect("three");
        assert_eq!(three.count().get(), 3);
        assert_eq!(three.iter().copied().collect::<Vec<_>>(), [3, 1, 2]);
        assert_eq!(three.into_vec(), [3, 1, 2]);
    }
}
