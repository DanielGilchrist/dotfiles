use std::borrow::Cow;
use std::io;
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::complete::{SOURCE_BUDGET, bounded};
use crate::names::AgentName;

const TRASH_DIR: &str = ".trash";

#[derive(Debug, thiserror::Error)]
pub enum PathError {
    #[error("{0} is not an absolute path")]
    NotAbsolute(PathBuf),
    #[error("{0} has no final component")]
    NoName(PathBuf),
    #[error("HOME is not set")]
    NoHome,
}

/// How text that starts like a path reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Typed {
    /// `/`, `~`, `~/`, `.`, `./` or `..`, made absolute against `base`.
    Path(PathBuf),
    /// `~user/...`, which isn't supported.
    Unsupported,
    /// `~` with no home directory to stand for.
    NoHome,
}

/// `text` as a path when it starts like one, with `~` as the home
/// directory and `.` or `..` relative to `base`. Anything else is a name.
pub fn typed_path(text: &str, base: &Path, home: Option<&Path>) -> Option<Typed> {
    let text = text.trim();
    if let Some(rest) = text.strip_prefix('~') {
        if !(rest.is_empty() || rest.starts_with('/')) {
            return Some(Typed::Unsupported);
        }
        return Some(match home {
            Some(home) => Typed::Path(home.join(rest.trim_start_matches('/'))),
            None => Typed::NoHome,
        });
    }
    if text.starts_with('/') {
        return Some(Typed::Path(PathBuf::from(text)));
    }
    if text.starts_with("./") || text.starts_with("../") || text == "." || text == ".." {
        return Some(Typed::Path(base.join(text)));
    }
    None
}

/// `path` with `.` dropped and `..` folded into the component before it,
/// without touching the filesystem, so a path that no longer exists still
/// compares equal to how it was stored.
pub fn normalise(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if !matches!(
                    out.components().next_back(),
                    Some(Component::RootDir) | None
                ) {
                    out.pop();
                }
            }
            other => out.push(other),
        }
    }
    out
}

/// `path` with the links in the part of it that exists followed.
fn resolved(path: &Path) -> PathBuf {
    path.ancestors()
        .find_map(|existing| {
            let real = existing.canonicalize().ok()?;
            let rest = path.strip_prefix(existing).ok()?;
            Some(real.components().chain(rest.components()).collect())
        })
        .unwrap_or_else(|| path.to_path_buf())
}

pub fn home() -> Result<PathBuf, PathError> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or(PathError::NoHome)?;
    absolute(home)
}

fn absolute(path: PathBuf) -> Result<PathBuf, PathError> {
    if path.is_absolute() {
        Ok(path)
    } else {
        Err(PathError::NotAbsolute(path))
    }
}

/// The main worktree of a git repository: the identity of a repo.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct RepoRoot(PathBuf);

impl RepoRoot {
    pub fn new(path: PathBuf) -> Result<Self, PathError> {
        let path = absolute(path)?;
        if path.file_name().is_none() {
            return Err(PathError::NoName(path));
        }
        Ok(Self(path))
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    pub fn name(&self) -> Cow<'_, str> {
        self.0
            .file_name()
            .map_or(Cow::Borrowed(""), |n| n.to_string_lossy())
    }
}

/// `<root>/<repo dir>/<agent name>`. Only [`Layout`] constructs these, so the
/// path always lies directly under the worktrees root.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AgentWorktree {
    path: PathBuf,
    name: AgentName,
}

impl AgentWorktree {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn name(&self) -> &AgentName {
        &self.name
    }

    /// What's at the worktree's path.
    pub fn state(&self) -> WorktreeState {
        let dot_git = self.path.join(".git");
        if dot_git.is_dir() {
            // A clone placed under the worktrees root rather than a linked
            // worktree. It's a checkout all the same.
            return WorktreeState::Ready;
        }
        let Ok(link) = std::fs::read_to_string(&dot_git) else {
            return WorktreeState::Gone;
        };
        let Some(admin) = link
            .lines()
            .find_map(|line| line.strip_prefix("gitdir: "))
            .map(|dir| self.path.join(dir.trim()))
        else {
            return WorktreeState::Unlinked(Unlink::RepoUnreachable);
        };
        if !admin.is_dir() {
            let repo_reachable = admin
                .parent()
                .and_then(Path::parent)
                .is_some_and(Path::is_dir);
            return WorktreeState::Unlinked(if repo_reachable {
                Unlink::RepoReachable
            } else {
                Unlink::RepoUnreachable
            });
        }
        // `git worktree add` writes `locked` with this reason into the
        // admin dir while it checks the files out (builtin/worktree.c,
        // add_worktree), so the directory fills in behind a `.git` file
        // that's already there. The reason is translated, so this holds
        // for adds run under the C locale, which `agent`'s own are.
        let initialising = std::fs::read_to_string(admin.join("locked"))
            .is_ok_and(|reason| reason.trim() == "initializing");
        if initialising {
            WorktreeState::Initialising
        } else {
            WorktreeState::Ready
        }
    }
}

/// Why a worktree's admin dir can't be found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unlink {
    /// The repo's `.git` is there but has no entry for this worktree: it was
    /// pruned or half removed, so the directory is leftover junk.
    RepoReachable,
    /// The repo's `.git` can't be reached, as when the repo moved or its
    /// drive isn't mounted, so the agent may be live.
    RepoUnreachable,
}

/// What an agent worktree's directory holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorktreeState {
    /// A finished checkout.
    Ready,
    /// `git worktree add` is still filling it in.
    Initialising,
    /// A `.git` file whose admin dir is gone: pruned, or the repo moved
    /// without a repair.
    Unlinked(Unlink),
    /// No `.git`: a directory left behind by a removal.
    Gone,
}

/// Where agent worktrees live on disk.
#[derive(Debug, Clone)]
pub struct Layout {
    root: PathBuf,
}

impl Layout {
    pub fn new(root: PathBuf) -> Result<Self, PathError> {
        Ok(Self {
            root: absolute(root)?,
        })
    }

    /// `$AGENT_WORKTREES`, defaulting to `~/worktrees`.
    pub fn from_env() -> Result<Self, PathError> {
        let root = match std::env::var_os("AGENT_WORKTREES") {
            Some(root) => PathBuf::from(root),
            None => home()?.join("worktrees"),
        };
        Self::linked(root)
    }

    /// A root that may be reached through links. Git and the kernel name
    /// what is under it by its real path, so that is the one kept.
    fn linked(root: PathBuf) -> Result<Self, PathError> {
        Self::followed(root, SOURCE_BUDGET, resolved)
    }

    /// The root as `follow` finds it, or as it was given when that takes
    /// longer than `limit`: every command starts here, and a root on a hung
    /// mount must not hang them all.
    fn followed(
        root: PathBuf,
        limit: Duration,
        follow: impl FnOnce(&Path) -> PathBuf + Send + 'static,
    ) -> Result<Self, PathError> {
        let given = absolute(root)?;
        let path = given.clone();
        let root =
            bounded("resolving the worktrees root", limit, move || follow(&path)).unwrap_or(given);
        Ok(Self { root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// The directory for a repo's agents. A leading `.` becomes `_`, so
    /// dot-named repos (`~/.config`) aren't hidden and can't be `.trash`.
    fn repo_dir(repo: &RepoRoot) -> String {
        let name = repo.name();
        match name.strip_prefix('.') {
            Some(rest) => format!("_{rest}"),
            None => name.into_owned(),
        }
    }

    pub fn worktree(&self, repo: &RepoRoot, name: AgentName) -> AgentWorktree {
        let path = self.root.join(Self::repo_dir(repo)).join(name.as_str());
        AgentWorktree { path, name }
    }

    /// The agent worktree whose directory is exactly `path`.
    pub fn worktree_at(&self, path: &Path) -> Option<AgentWorktree> {
        self.enclosing(path).filter(|wt| wt.path == path)
    }

    /// The agent worktree containing `path`, with what's there.
    pub fn enclosing_state(&self, path: &Path) -> Option<(AgentWorktree, WorktreeState)> {
        self.enclosing(path).map(|wt| {
            let state = wt.state();
            (wt, state)
        })
    }

    /// The agent worktree containing `path` (or equal to it), by its path
    /// alone.
    pub fn enclosing(&self, path: &Path) -> Option<AgentWorktree> {
        let mut components = path.strip_prefix(&self.root).ok()?.components();
        let (Some(Component::Normal(repo)), Some(Component::Normal(name))) =
            (components.next(), components.next())
        else {
            return None;
        };
        if repo.to_string_lossy().starts_with('.') {
            return None;
        }
        let name: AgentName = name.to_str()?.parse().ok()?;
        Some(AgentWorktree {
            path: self.root.join(repo).join(name.as_str()),
            name,
        })
    }

    /// Every agent worktree that's there: finished, or unlinked from a
    /// moved repo, which is still the agent's directory to list, attach
    /// and remove. One git is still creating isn't listed yet.
    pub fn scan(&self) -> io::Result<Vec<AgentWorktree>> {
        Ok(self
            .scan_states()?
            .into_iter()
            .filter(|(_, state)| matches!(state, WorktreeState::Ready | WorktreeState::Unlinked(_)))
            .map(|(wt, _)| wt)
            .collect())
    }

    /// Every directory shaped like an agent worktree, with what's there.
    pub fn scan_states(&self) -> io::Result<Vec<(AgentWorktree, WorktreeState)>> {
        let repos = match std::fs::read_dir(&self.root) {
            Ok(repos) => repos,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut found = Vec::new();
        for repo in repos {
            let repo = repo?;
            if !repo.file_type()?.is_dir() {
                continue;
            }
            for agent in std::fs::read_dir(repo.path())? {
                let path = agent?.path();
                found.extend(self.worktree_at(&path).map(|wt| {
                    let state = wt.state();
                    (wt, state)
                }));
            }
        }
        found.sort_by(|a, b| a.0.path.cmp(&b.0.path));
        Ok(found)
    }

    /// Every directory named `name` under any repo, with what's there.
    pub fn named(&self, name: &AgentName) -> io::Result<Vec<(AgentWorktree, WorktreeState)>> {
        Ok(self
            .scan_states()?
            .into_iter()
            .filter(|(wt, _)| &wt.name == name)
            .collect())
    }

    pub fn trash(&self) -> PathBuf {
        self.root.join(TRASH_DIR)
    }

    /// A fresh path in the trash dir. It shares a filesystem with every
    /// worktree, so moving a worktree there is an atomic rename.
    pub fn trash_slot(&self, name: &AgentName) -> TrashSlot {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        TrashSlot(self.trash().join(format!("{name}-{nanos}")))
    }
}

/// A path inside [`Layout::trash`]. Only the layout constructs these.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrashSlot(PathBuf);

impl TrashSlot {
    pub fn path(&self) -> &Path {
        &self.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn layout() -> Layout {
        Layout::new("/w".into()).expect("absolute")
    }

    fn repo(path: &str) -> RepoRoot {
        RepoRoot::new(path.into()).expect("absolute")
    }

    #[test]
    fn worktree_paths_stay_under_the_root() {
        let wt = layout().worktree(&repo("/src/api"), "fix".parse().expect("parses"));
        assert_eq!(wt.path(), Path::new("/w/api/fix"));
    }

    #[test]
    fn enclosing_finds_the_agent_worktree_around_a_path() {
        let wt = layout()
            .enclosing(Path::new("/w/api/fix/src/main.rs"))
            .expect("succeeds");
        assert_eq!(wt.path(), Path::new("/w/api/fix"));
        assert_eq!(wt.name().as_str(), "fix");
    }

    #[test]
    fn a_root_behind_a_link_is_known_by_its_real_path_before_and_after_it_exists() {
        let tmp = tempfile::tempdir().expect("a temp dir");
        let real = tmp.path().canonicalize().expect("exists").join("real");
        std::fs::create_dir(&real).expect("creates");
        let link = tmp.path().join("link");
        std::os::unix::fs::symlink(&real, &link).expect("links");
        let root = || Layout::linked(link.join("w")).expect("absolute").root;
        assert_eq!(root(), real.join("w"));
        std::fs::create_dir(real.join("w")).expect("creates");
        assert_eq!(root(), real.join("w"));
        assert!(Layout::linked("w".into()).is_err());
    }

    #[test]
    fn a_root_that_never_resolves_is_kept_as_given() {
        let (release, held) = std::sync::mpsc::channel::<()>();
        let layout = Layout::followed("/w".into(), Duration::from_millis(20), move |path| {
            let _ = held.recv();
            path.join("late")
        })
        .expect("absolute");
        assert_eq!(layout.root(), Path::new("/w"));
        drop(release);
    }

    #[test]
    fn a_worktree_git_is_still_creating_isnt_scanned() {
        let tmp = tempfile::tempdir().expect("a temp dir");
        let layout = Layout::new(tmp.path().join("w")).expect("absolute");
        let admin = tmp.path().join("repo/.git/worktrees/new");
        std::fs::create_dir_all(&admin).expect("creates");
        let new = layout.root().join("api/new");
        std::fs::create_dir_all(&new).expect("creates");
        let link = |gitdir: &str| {
            std::fs::write(new.join(".git"), format!("gitdir: {gitdir}\n")).expect("writes");
        };
        link(&admin.display().to_string());
        std::fs::write(admin.join("locked"), "initializing\n").expect("writes");
        let wt = layout.worktree_at(&new).expect("an agent worktree");
        assert_eq!(wt.state(), WorktreeState::Initialising);
        assert!(layout.scan().expect("scans").is_empty(), "not listed yet");
        assert_eq!(
            layout
                .named(&"new".parse().expect("parses"))
                .expect("scans"),
            vec![(wt.clone(), WorktreeState::Initialising)],
            "but findable by name, with its state"
        );

        // A relative gitdir, as `--relative-paths` writes, resolves from
        // the worktree.
        link("../../../repo/.git/worktrees/new");
        assert_eq!(wt.state(), WorktreeState::Initialising);

        std::fs::write(admin.join("locked"), "added with --lock\n").expect("writes");
        assert_eq!(wt.state(), WorktreeState::Ready, "other locks don't count");
        std::fs::write(admin.join("locked"), "").expect("writes");
        assert_eq!(wt.state(), WorktreeState::Ready);
        std::fs::remove_file(admin.join("locked")).expect("removes");
        assert_eq!(wt.state(), WorktreeState::Ready);
        assert_eq!(layout.scan().expect("scans").len(), 1);

        std::fs::remove_dir_all(&admin).expect("removes");
        assert_eq!(
            wt.state(),
            WorktreeState::Unlinked(Unlink::RepoReachable),
            "the admin dir is gone and the repo isn't"
        );
        std::fs::remove_dir_all(tmp.path().join("repo")).expect("removes");
        assert_eq!(
            wt.state(),
            WorktreeState::Unlinked(Unlink::RepoUnreachable),
            "the repo is gone too"
        );
        std::fs::remove_file(new.join(".git")).expect("removes");
        assert_eq!(wt.state(), WorktreeState::Gone);
        std::fs::create_dir(new.join(".git")).expect("creates");
        assert_eq!(
            wt.state(),
            WorktreeState::Ready,
            "a clone is a checkout too"
        );
    }

    #[test]
    fn worktree_at_only_matches_the_worktree_itself() {
        assert!(layout().worktree_at(Path::new("/w/api/fix")).is_some());
        assert!(layout().worktree_at(Path::new("/w/api/fix/src")).is_none());
    }

    #[test]
    fn paths_outside_agent_worktrees_are_rejected() {
        for path in [
            "/elsewhere/api/fix",
            "/w/api",
            "/w/.trash/fix-1",
            "/w/api/.hidden",
        ] {
            assert!(layout().enclosing(Path::new(path)).is_none(), "{path}");
        }
    }

    #[test]
    fn dot_named_repos_get_visible_directories() {
        let wt = layout().worktree(&repo("/home/d/.config"), "fix".parse().expect("parses"));
        assert_eq!(wt.path(), Path::new("/w/_config/fix"));
        assert_eq!(layout().worktree_at(wt.path()), Some(wt));
        let trash = layout().worktree(&repo("/src/.trash"), "x".parse().expect("parses"));
        assert!(!trash.path().starts_with(layout().trash()));
    }

    #[test]
    fn typed_paths_expand_home_and_anchor_relative_ones() {
        let home = home().expect("HOME");
        let base = Path::new("/w/api/fix");
        assert_eq!(
            typed_path("~/code", base, Some(&home)),
            Some(Typed::Path(home.join("code")))
        );
        assert_eq!(
            typed_path("~", base, Some(&home)),
            Some(Typed::Path(home.clone()))
        );
        assert_eq!(
            typed_path("~bob/x", base, Some(&home)),
            Some(Typed::Unsupported)
        );
        assert_eq!(
            typed_path("../other", base, Some(&home)),
            Some(Typed::Path(base.join("../other")))
        );
        assert_eq!(
            typed_path("/srv", base, Some(&home)),
            Some(Typed::Path("/srv".into()))
        );
        assert_eq!(typed_path("api", base, Some(&home)), None);
    }

    #[test]
    fn normalising_folds_dots_without_the_filesystem() {
        assert_eq!(normalise(Path::new("/a/b/../c/./d")), Path::new("/a/c/d"));
        assert_eq!(normalise(Path::new("/../a")), Path::new("/a"));
        assert_eq!(normalise(Path::new("a/../../b")), Path::new("b"));
    }

    #[test]
    fn relative_roots_are_rejected() {
        assert!(Layout::new("worktrees".into()).is_err());
        assert!(RepoRoot::new("src/api".into()).is_err());
    }
}
