//! The switcher: what an agent is found by, the pull requests of the agents'
//! branches it is found through, and what a pasted pull request link
//! resolves to.

use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::time::{Duration, Instant};

use agent_core::model::{Entry, Repo};
use agent_core::names::{BranchName, Checkout, PullRequest, SessionName};
use agent_core::paths::RepoRoot;
use agent_core::ports::{BranchPullRequest, Unlisted};

use crate::cause::Cause;
use crate::model::{HeadLookup, Model, Query, fuzzy_match};

/// How old a repo's pull requests may be before opening the switcher asks
/// for them again.
pub const PULLS_STALE_ON_OPEN: Duration = Duration::from_mins(2);
/// How often a repo's pull requests are asked for while the switcher is shut.
pub const PULLS_REFRESH: Duration = Duration::from_mins(5);

/// What an agent can be found by. A field is added here and in the matches
/// below, which the compiler keeps complete.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchField {
    Name,
    Repo,
    Branch,
    /// The number of the pull request from its branch, `#` optional.
    Number,
    Title,
    /// Also how a pasted link to the pull request matches.
    Url,
}

/// Better matches list first. Within a rank the switcher's order holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Rank {
    Identity,
    Work,
    Detail,
}

/// How a field's text is compared with the query.
enum Matcher {
    /// The query's characters in order, ignoring case.
    Fuzzy,
    /// The query's digits start the number.
    Number,
    /// The query appears whole, ignoring case. Long text holds almost any
    /// short query as a subsequence, so fuzzy would match nearly everything.
    Contains,
}

impl SearchField {
    const ALL: [Self; 6] = [
        Self::Name,
        Self::Repo,
        Self::Branch,
        Self::Number,
        Self::Title,
        Self::Url,
    ];

    fn rank(self) -> Rank {
        match self {
            Self::Name | Self::Repo => Rank::Identity,
            Self::Branch | Self::Number => Rank::Work,
            Self::Title | Self::Url => Rank::Detail,
        }
    }

    fn matcher(self) -> Matcher {
        match self {
            Self::Name | Self::Repo | Self::Branch => Matcher::Fuzzy,
            Self::Number => Matcher::Number,
            Self::Title | Self::Url => Matcher::Contains,
        }
    }

    fn text<'a>(self, of: &Searchable<'a>) -> Option<Cow<'a, str>> {
        match self {
            Self::Name => Some(Cow::Borrowed(of.name)),
            Self::Repo => Some(of.repo.clone()),
            Self::Branch => of.branch.map(|b| Cow::Borrowed(b.as_str())),
            Self::Number => of.pull.map(|p| Cow::Owned(p.pr.number.to_string())),
            Self::Title => of.pull.map(|p| Cow::Borrowed(p.title.as_str())),
            Self::Url => of.pull.map(|p| Cow::Borrowed(p.url.as_str())),
        }
    }
}

impl Matcher {
    fn matches(&self, query: &str, text: &str) -> bool {
        match self {
            Self::Fuzzy => fuzzy_match(query, text).is_some(),
            Self::Number => {
                let digits = query.strip_prefix('#').unwrap_or(query);
                !digits.is_empty()
                    && digits.chars().all(|c| c.is_ascii_digit())
                    && text.starts_with(digits)
            }
            Self::Contains => text.to_lowercase().contains(&query.to_lowercase()),
        }
    }
}

/// Everything an agent is found by.
pub struct Searchable<'a> {
    pub name: &'a str,
    pub repo: Cow<'a, str>,
    pub branch: Option<&'a BranchName>,
    pub pull: Option<&'a BranchPullRequest>,
}

impl<'a> Searchable<'a> {
    pub fn of(m: &'a Model, repo: &'a Repo, entry: &'a Entry) -> Self {
        let branch = entry.head().and_then(|h| h.branch());
        Self {
            name: entry.name().as_str(),
            repo: repo.name(),
            branch,
            pull: repo
                .key()
                .root()
                .zip(branch)
                .and_then(|(root, branch)| m.pulls.for_branch(root, branch)),
        }
    }

    /// The best ranked field `query` matches, the first of [`SearchField::ALL`]
    /// among equals.
    pub fn best(&self, query: &str) -> Option<SearchField> {
        SearchField::ALL
            .into_iter()
            .filter(|field| {
                field
                    .text(self)
                    .is_some_and(|text| field.matcher().matches(query, &text))
            })
            .min_by_key(|field| field.rank())
    }
}

/// A row of the switcher.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SwitchRow {
    /// An agent, found by `field`.
    Agent {
        name: SessionName,
        field: SearchField,
    },
    /// A linked pull request whose branch is still being asked for.
    Finding(PullRequest),
    /// A linked pull request no agent is on: ⏎ opens the checkout form.
    Checkout(PullRequest),
}

impl SwitchRow {
    /// What ⏎ does with it, for the hint.
    pub fn verb(&self) -> Option<&'static str> {
        match self {
            Self::Agent { .. } => Some("switch"),
            Self::Checkout(_) => Some("check out"),
            Self::Finding(_) => None,
        }
    }
}

/// The switcher overlay: the query, and the lookup of the branch of a pull
/// request it links that no repo's list knows.
#[derive(Debug, Clone, Default)]
pub struct Switcher {
    pub query: Query,
    pub head: HeadLookup,
}

/// The pull request the query links, if it is a link to one.
pub fn linked(query: &str) -> Option<PullRequest> {
    match query.trim().parse() {
        Ok(Checkout::PullRequest(pr)) => Some(pr),
        Ok(Checkout::Branch(_)) | Err(_) => None,
    }
}

/// The switcher's rows: for a link, the agents on its pull request's branch
/// (or a row saying why there are none), else every agent `query` matches,
/// best ranked first.
pub fn rows(m: &Model, switcher: &Switcher) -> Vec<SwitchRow> {
    if let Some(pr) = linked(&switcher.query.text) {
        return link_rows(m, &pr, &switcher.head);
    }
    let query = switcher.query.text.as_str();
    let mut found: Vec<_> = m
        .switcher_items()
        .into_iter()
        .filter_map(|(repo, entry)| {
            let field = Searchable::of(m, repo, entry).best(query)?;
            Some(SwitchRow::Agent {
                name: entry.name().clone(),
                field,
            })
        })
        .collect();
    found.sort_by_key(|row| match row {
        SwitchRow::Agent { field, .. } => Some(field.rank()),
        SwitchRow::Finding(_) | SwitchRow::Checkout(_) => None,
    });
    found
}

fn link_rows(m: &Model, pr: &PullRequest, head: &HeadLookup) -> Vec<SwitchRow> {
    let (branch, repos) = if let Some((root, found)) = m.pulls.find(pr) {
        (found.local_branch(), Repos::Only(root))
    } else {
        match head {
            HeadLookup::Found { pr: asked, head } if asked == pr => {
                (head.fetch(pr.number).branch(), Repos::Hosting(pr))
            }
            HeadLookup::Failed { pr: asked, .. } if asked == pr => {
                return vec![SwitchRow::Checkout(pr.clone())];
            }
            HeadLookup::Unasked
            | HeadLookup::Asking { .. }
            | HeadLookup::Found { .. }
            | HeadLookup::Failed { .. } => return vec![SwitchRow::Finding(pr.clone())],
        }
    };
    let on_branch: Vec<(&Repo, &Entry)> = m
        .switcher_items()
        .into_iter()
        .filter(|(_, e)| e.head().and_then(|h| h.branch()) == Some(&branch))
        .collect();
    let chosen: Vec<SessionName> = match repos {
        Repos::Only(root) => on_branch
            .iter()
            .filter(|(repo, _)| repo.key().root() == Some(root))
            .map(|(_, e)| e.name().clone())
            .collect(),
        Repos::Hosting(pr) => {
            let hosted: Vec<SessionName> = on_branch
                .iter()
                .filter(|(repo, _)| {
                    repo.key()
                        .root()
                        .is_some_and(|root| m.pulls.hosts(root, pr))
                })
                .map(|(_, e)| e.name().clone())
                .collect();
            if hosted.is_empty() {
                on_branch.iter().map(|(_, e)| e.name().clone()).collect()
            } else {
                hosted
            }
        }
    };
    if chosen.is_empty() {
        return vec![SwitchRow::Checkout(pr.clone())];
    }
    chosen
        .into_iter()
        .map(|name| SwitchRow::Agent {
            name,
            field: SearchField::Url,
        })
        .collect()
}

/// Which repos an agent on the linked pull request's branch may be in.
enum Repos<'a> {
    /// The repo whose list has the pull request.
    Only(&'a RepoRoot),
    /// Those whose lists show they are the pull request's repo, or any when
    /// none do, since a repo whose agents have no pull requests can't be told.
    Hosting(&'a PullRequest),
}

/// The pull requests of each repo's agent branches, as last asked for, and
/// when to ask again. A repo still being asked about keeps what it had.
#[derive(Debug, Default)]
pub struct PullIndex {
    repos: HashMap<RepoRoot, Listing>,
    /// The kinds of failure already said, so each is said once.
    told: HashSet<Unlisted>,
}

#[derive(Debug)]
enum Listing {
    Asking {
        branches: BTreeSet<BranchName>,
        last: Option<Listed>,
    },
    Listed(Listed),
}

#[derive(Debug)]
struct Listed {
    at: Instant,
    /// The branches the answer is about.
    branches: BTreeSet<BranchName>,
    found: Result<Vec<BranchPullRequest>, Unlisted>,
}

impl Listing {
    fn listed(&self) -> Option<&Listed> {
        match self {
            Self::Asking { last, .. } => last.as_ref(),
            Self::Listed(listed) => Some(listed),
        }
    }

    fn found(&self) -> &[BranchPullRequest] {
        match self.listed().map(|l| &l.found) {
            Some(Ok(found)) => found,
            Some(Err(_)) | None => &[],
        }
    }
}

/// A repo whose agents' branches are due to be asked about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PullAsk {
    pub repo: RepoRoot,
    pub branches: BTreeSet<BranchName>,
}

/// An ask that failed, to say once per kind.
pub struct Unavailable {
    pub kind: Unlisted,
    pub cause: Cause,
}

impl PullIndex {
    /// The repos in `wanted` last answered longer ago than `max_age`, about
    /// other branches than the ones its agents are on now, or never, now
    /// marked as being asked about. One already being asked about isn't
    /// asked again, since every ask is answered.
    pub fn due(
        &mut self,
        wanted: impl IntoIterator<Item = PullAsk>,
        now: Instant,
        max_age: Duration,
    ) -> Vec<PullAsk> {
        let mut due = Vec::new();
        for ask in wanted {
            let stale = match self.repos.get(&ask.repo) {
                None => true,
                Some(Listing::Asking { .. }) => false,
                Some(Listing::Listed(listed)) => {
                    now >= listed.at + max_age || listed.branches != ask.branches
                }
            };
            if stale {
                let last = match self.repos.remove(&ask.repo) {
                    Some(Listing::Listed(listed)) => Some(listed),
                    Some(Listing::Asking { last, .. }) => last,
                    None => None,
                };
                self.repos.insert(
                    ask.repo.clone(),
                    Listing::Asking {
                        branches: ask.branches.clone(),
                        last,
                    },
                );
                due.push(ask);
            }
        }
        due
    }

    /// The forge answered for `root`. A failure is returned the first time
    /// its kind is heard, so the status bar says it once.
    pub fn answered(
        &mut self,
        root: RepoRoot,
        now: Instant,
        result: Result<Vec<BranchPullRequest>, Unavailable>,
    ) -> Option<Unavailable> {
        let Some(Listing::Asking { branches, .. }) = self.repos.remove(&root) else {
            return None;
        };
        let (found, failed) = match result {
            Ok(found) => (Ok(found), None),
            Err(failed) => (
                Err(failed.kind),
                self.told.insert(failed.kind).then_some(failed),
            ),
        };
        self.repos.insert(
            root,
            Listing::Listed(Listed {
                at: now,
                branches,
                found,
            }),
        );
        failed
    }

    /// Forgets the repos `keep` doesn't name.
    pub fn retain(&mut self, keep: &HashSet<RepoRoot>) {
        self.repos.retain(|root, _| keep.contains(root));
    }

    /// The pull request `branch` is checked out for in `root`.
    pub fn for_branch(&self, root: &RepoRoot, branch: &BranchName) -> Option<&BranchPullRequest> {
        self.repos
            .get(root)?
            .found()
            .iter()
            .find(|found| &found.local_branch() == branch)
    }

    /// The repo whose agents have `pr`, and its entry there.
    pub fn find(&self, pr: &PullRequest) -> Option<(&RepoRoot, &BranchPullRequest)> {
        self.repos.iter().find_map(|(root, listing)| {
            listing
                .found()
                .iter()
                .find(|found| found.pr.same_as(pr))
                .map(|found| (root, found))
        })
    }

    /// Whether `root`'s pull requests show it is the repo `pr` is in.
    pub fn hosts(&self, root: &RepoRoot, pr: &PullRequest) -> bool {
        self.repos.get(root).is_some_and(|listing| {
            listing
                .found()
                .iter()
                .any(|found| found.pr.is_in(&pr.owner, &pr.repo))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn searchable<'a>(
        name: &'a str,
        branch: Option<&'a BranchName>,
        pull: Option<&'a BranchPullRequest>,
    ) -> Searchable<'a> {
        Searchable {
            name,
            repo: Cow::Borrowed("api"),
            branch,
            pull,
        }
    }

    fn open(number: u64, branch: &str, title: &str) -> BranchPullRequest {
        BranchPullRequest {
            pr: PullRequest {
                owner: "acme".into(),
                repo: "api".into(),
                number,
            },
            head: agent_core::ports::PullRequestHead {
                branch: branch.parse().expect("parses"),
                cross_repository: false,
            },
            state: agent_core::ports::PullRequestState::Open,
            title: title.into(),
            url: format!("https://github.com/acme/api/pull/{number}"),
        }
    }

    #[test]
    fn a_name_match_outranks_a_branch_match_and_a_title_match_ranks_last() {
        let branch: BranchName = "fix-login".parse().expect("parses");
        let pull = open(69181, "fix-login", "Refresh tokens on 401");
        let s = searchable("auth", Some(&branch), Some(&pull));
        assert_eq!(s.best("auth"), Some(SearchField::Name));
        assert_eq!(s.best("api"), Some(SearchField::Repo));
        assert_eq!(s.best("login"), Some(SearchField::Branch));
        assert_eq!(s.best("tokens on"), Some(SearchField::Title));
        assert_eq!(s.best("refresh"), Some(SearchField::Title));
        assert_eq!(s.best("zzz"), None);
    }

    #[test]
    fn a_number_matches_with_or_without_its_hash_from_its_start() {
        let pull = open(69181, "fix", "t");
        let s = searchable("auth", None, Some(&pull));
        assert_eq!(s.best("69181"), Some(SearchField::Number));
        assert_eq!(s.best("#69181"), Some(SearchField::Number));
        assert_eq!(s.best("#691"), Some(SearchField::Number));
        assert_eq!(s.best("181"), Some(SearchField::Url), "not a number match");
        assert_eq!(s.best("#"), None);
    }

    #[test]
    fn an_agent_with_no_pull_request_is_found_by_its_local_fields_only() {
        let s = searchable("auth", None, None);
        assert_eq!(s.best("69181"), None);
        assert_eq!(s.best("au"), Some(SearchField::Name));
    }
}
