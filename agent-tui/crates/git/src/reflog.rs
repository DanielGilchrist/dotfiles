//! Which branches a worktree created, read from git's reflogs: the
//! worktree's own HEAD log (`.git/worktrees/<id>/logs/HEAD`) and each
//! branch's log (`.git/logs/refs/heads/<branch>`).

use std::collections::BTreeSet;

use agent_core::names::BranchName;
use agent_core::ports::BranchAge;

/// What `git reflog show` prints per entry: the selector with its time
/// (`HEAD@{1700000000}` under `--date=unix`), the commit, the subject.
pub const FORMAT: &str = "--format=%gd%x09%H%x09%gs";

/// The branch's creation, as `git branch`, `git checkout -b`, `git switch -c`
/// and `git worktree add -b` record it.
const CREATED: &str = "branch: Created from ";
const CHECKOUT: &str = "checkout: moving from ";
const RENAMED: &str = "Branch: renamed refs/heads/";

/// A branch's creation and HEAD's arrival on it are written by one command,
/// a ref at a time, so a second can tick over between them.
const SAME_COMMAND_SECS: u64 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    at: u64,
    commit: String,
    subject: String,
}

/// `git reflog show` output, which is newest first, oldest first.
pub fn parse(out: &str) -> Result<Vec<Entry>, String> {
    let mut entries = out
        .lines()
        .filter(|line| !line.is_empty())
        .map(|line| {
            let mut fields = line.splitn(3, '\t');
            let (Some(selector), Some(commit), subject) =
                (fields.next(), fields.next(), fields.next())
            else {
                return Err(format!("unreadable reflog entry {line:?}"));
            };
            let at = selector
                .rsplit_once("@{")
                .and_then(|(_, rest)| rest.strip_suffix('}'))
                .and_then(|secs| secs.parse().ok())
                .ok_or_else(|| format!("no time in reflog selector {selector:?}"))?;
            Ok(Entry {
                at,
                commit: commit.to_string(),
                subject: subject.unwrap_or_default().to_string(),
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    entries.reverse();
    Ok(entries)
}

enum Move<'a> {
    Checkout { from: &'a str, to: &'a str },
    Rename { from: &'a str, to: &'a str },
    Other,
}

fn classify(subject: &str) -> Move<'_> {
    if let Some((from, to)) = subject
        .strip_prefix(CHECKOUT)
        .and_then(|rest| rest.rsplit_once(" to "))
    {
        return Move::Checkout { from, to };
    }
    if let Some((from, to)) = subject
        .strip_prefix(RENAMED)
        .and_then(|rest| rest.split_once(" to refs/heads/"))
    {
        return Move::Rename { from, to };
    }
    Move::Other
}

/// A detached HEAD is named by its full commit id in a checkout's subject.
fn is_commit_id(name: &str) -> bool {
    matches!(name.len(), 40 | 64) && name.bytes().all(|b| b.is_ascii_hexdigit())
}

/// HEAD arriving on a branch, under the name the branch has now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Arrival {
    name: String,
    commit: String,
    at: u64,
}

/// Every arrival of the worktree's HEAD on a branch, from its HEAD log
/// (oldest first). `git worktree add` writes the first entry with no
/// subject, and the branch it was made on is named by the first move off
/// it, or is `current` if HEAD never moved.
pub fn arrivals(head: &[Entry], current: Option<&BranchName>) -> Vec<Arrival> {
    let mut found: Vec<Arrival> = Vec::new();
    let mut entries = head.iter();
    let mut birth = head.first().filter(|e| e.subject.is_empty());
    if birth.is_some() {
        entries.next();
    }
    let mut name_birth = |from: &str, found: &mut Vec<Arrival>| {
        if let Some(born) = birth.take() {
            found.push(Arrival {
                name: from.to_string(),
                commit: born.commit.clone(),
                at: born.at,
            });
        }
    };
    for entry in entries {
        match classify(&entry.subject) {
            Move::Checkout { from, to } => {
                name_birth(from, &mut found);
                found.push(Arrival {
                    name: to.to_string(),
                    commit: entry.commit.clone(),
                    at: entry.at,
                });
            }
            Move::Rename { from, to } => {
                name_birth(from, &mut found);
                for arrival in found.iter_mut().filter(|a| a.name == from) {
                    arrival.name = to.to_string();
                }
            }
            Move::Other => {}
        }
    }
    if let Some(branch) = current {
        name_birth(branch.as_str(), &mut found);
    }
    found
}

/// The branches HEAD arrived on, the only ones that can have been created
/// in the worktree.
pub fn candidates(arrivals: &[Arrival]) -> BTreeSet<BranchName> {
    arrivals
        .iter()
        .filter(|a| !is_commit_id(&a.name))
        .filter_map(|a| a.name.parse().ok())
        .collect()
}

/// Whether `log`, `branch`'s own reflog (oldest first), starts with its
/// creation at the commit and time of one of HEAD's `arrivals` on it.
pub fn created_by(arrivals: &[Arrival], branch: &BranchName, log: &[Entry]) -> bool {
    let Some(created) = log.first().filter(|e| e.subject.starts_with(CREATED)) else {
        return false;
    };
    arrivals.iter().any(|a| {
        a.name == branch.as_str()
            && a.commit == created.commit
            && (created.at..=created.at + SAME_COMMAND_SECS).contains(&a.at)
    })
}

/// Whether `log`, a branch's own reflog (oldest first), reaches back before
/// the worktree's birth, the first entry of its `head` log. A branch's log
/// goes when the branch is deleted, so an older entry is this branch's. A
/// `head` log that no longer starts with the birth was cut short by expiry
/// and proves nothing.
pub fn age(head: &[Entry], log: &[Entry]) -> BranchAge {
    let birth = head.first().filter(|e| e.subject.is_empty());
    match (birth, log.first()) {
        (Some(birth), Some(oldest)) if oldest.at + SAME_COMMAND_SECS < birth.at => {
            BranchAge::PredatesWorktree
        }
        _ => BranchAge::Unproven,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(at: u64, commit: &str, subject: &str) -> Entry {
        Entry {
            at,
            commit: commit.into(),
            subject: subject.into(),
        }
    }

    fn branch(name: &str) -> BranchName {
        name.parse().expect("a branch name")
    }

    const DETACHED: &str = "b7954207c7d12e567f1c715fa7393e0fe74b7f7a";

    #[test]
    fn reflog_output_parses_oldest_first_with_tabs_kept_in_the_subject() {
        let out = format!("HEAD@{{20}}\tc2\tcommit: a\tb\nHEAD@{{10}}\t{DETACHED}\t\n");
        assert_eq!(
            parse(&out).expect("parses"),
            [entry(10, DETACHED, ""), entry(20, "c2", "commit: a\tb")]
        );
        assert!(parse("HEAD\tc\tx\n").is_err());
    }

    #[test]
    fn a_branch_created_by_checkout_is_created_and_one_checked_out_later_is_not() {
        let head = [
            entry(10, DETACHED, ""),
            entry(
                11,
                DETACHED,
                &format!("checkout: moving from {DETACHED} to a"),
            ),
            entry(20, DETACHED, "checkout: moving from a to old"),
        ];
        let arrivals = arrivals(&head, Some(&branch("old")));
        assert_eq!(
            candidates(&arrivals),
            BTreeSet::from([branch("a"), branch("old")])
        );
        let a = [entry(11, DETACHED, "branch: Created from HEAD")];
        assert!(created_by(&arrivals, &branch("a"), &a));
        let old = [entry(1, DETACHED, "branch: Created from main")];
        assert!(!created_by(&arrivals, &branch("old"), &old));
    }

    #[test]
    fn a_creation_more_than_a_second_from_the_arrival_or_at_another_commit_is_not_this_worktrees() {
        let head = [entry(13, "c1", "checkout: moving from x to a")];
        let arrivals = arrivals(&head, None);
        let early = [entry(11, "c1", "branch: Created from HEAD")];
        assert!(!created_by(&arrivals, &branch("a"), &early));
        let other_commit = [entry(13, "c0", "branch: Created from HEAD")];
        assert!(!created_by(&arrivals, &branch("a"), &other_commit));
        let just_before = [entry(12, "c1", "branch: Created from HEAD")];
        assert!(created_by(&arrivals, &branch("a"), &just_before));
    }

    #[test]
    fn a_branch_whose_log_no_longer_starts_with_its_creation_is_not_created() {
        let head = [entry(10, "c1", "checkout: moving from x to a")];
        let log = [entry(10, "c1", "commit: something")];
        assert!(!created_by(&arrivals(&head, None), &branch("a"), &log));
    }

    #[test]
    fn a_rename_of_the_checked_out_branch_carries_its_arrival_to_the_new_name() {
        let head = [
            entry(10, "c1", "checkout: moving from x to r1"),
            entry(12, "c2", "commit: work"),
            entry(13, "c2", "Branch: renamed refs/heads/r1 to refs/heads/r2"),
        ];
        let arrivals = arrivals(&head, Some(&branch("r2")));
        assert_eq!(candidates(&arrivals), BTreeSet::from([branch("r2")]));
        let r2 = [
            entry(10, "c1", "branch: Created from HEAD"),
            entry(12, "c2", "commit: work"),
        ];
        assert!(created_by(&arrivals, &branch("r2"), &r2));
    }

    #[test]
    fn the_branch_a_worktree_was_born_on_is_named_by_the_first_move_off_it_or_by_head() {
        let born = entry(10, "c1", "");
        let moved = [
            born.clone(),
            entry(11, "c1", "checkout: moving from wb to a"),
        ];
        let stayed = [born];
        let log = [entry(10, "c1", "branch: Created from origin/main")];
        assert!(created_by(
            &arrivals(&moved, Some(&branch("a"))),
            &branch("wb"),
            &log
        ));
        assert!(created_by(
            &arrivals(&stayed, Some(&branch("wb"))),
            &branch("wb"),
            &log
        ));
        assert!(candidates(&arrivals(&stayed, None)).is_empty());
    }

    #[test]
    fn only_a_branch_entry_older_than_the_worktrees_birth_proves_the_branch_older() {
        let born = entry(100, "c1", "");
        let moved = entry(110, "c1", "checkout: moving from x to pre");
        let head = [born.clone(), moved.clone()];
        let pre = [entry(50, "c0", "branch: Created from main")];
        assert_eq!(age(&head, &pre), BranchAge::PredatesWorktree);
        let made_here = [entry(105, "c1", "branch: Created from HEAD")];
        assert_eq!(age(&head, &made_here), BranchAge::Unproven);
        let with_birth = [entry(99, "c1", "branch: Created from origin/main")];
        assert_eq!(age(&head, &with_birth), BranchAge::Unproven);
        assert_eq!(age(&head, &[]), BranchAge::Unproven);
        assert_eq!(age(&[moved], &pre), BranchAge::Unproven);
        assert_eq!(age(&[], &pre), BranchAge::Unproven);
    }
}
