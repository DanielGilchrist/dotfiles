use std::cell::Cell;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::path::Path;
use std::time::{Duration, SystemTime};

use agent_core::actions::Kind;
use agent_core::config::KeyField;
use agent_core::model::{Entry, Head, Repo, Running};
use agent_core::names::{Checkout, NameLimit, SessionName};
use agent_core::ops::{Deletes, DoomedBranch};
use agent_core::ports::{BranchPullRequest, PullRequestState};
use agent_core::several::Several;
use ratatui::backend::Backend;
use ratatui::layout::{Constraint, Flex, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Clear, Padding, Paragraph, Wrap};
use ratatui::{Frame, Terminal};
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

use agent_core::activity::{BackgroundCommands, Busy, counted_commands};
use agent_core::ops::{End, Fleet, Interrupts, Restart, Stops, WouldStop};
use agent_term::{CommandsShown, Remainder, truncate_end};

use crate::cause::Cause;
use crate::keymap::{self, Situation, Spelling};
use crate::marks::{Broadcast, Bulk, Marks};
use crate::model::{
    AgentStatus, Areas, Blocked, Confirm, Derived, Drawn, Enter, Field, FleetAsk, Focus, FormKind,
    HelpState, Launchable, Load, Model, NameCheck, NameSource, NamingState, NewAgent, OfferEffect,
    Overlay, Pane, Peek, Phase, PrBranch, Proposal, Pulse, Query, Reach, RepoInput, RestartAsk,
    Screen, StatusKind, Submission, Tab, Unsent, View, Waiting, Watch, WatchView, Windows,
    WorkRoom, elsewhere_banner, elsewhere_note, fuzzy_match, invalid_chars, repo_matches,
};
use crate::palette::Palette;
use crate::switcher::{self, SearchField, Searchable, SwitchRow, Switcher};
use crate::track::Compose;
use crate::typed::{Columns, Message, Room, Wrapped, scrolled};
use crate::update::{Pick, Picks, Unusable, picker_matches};

mod log;
mod page;
mod sidebar;
pub(crate) use sidebar::activity_message;

const SIDEBAR_MAX: u16 = 60;
const SIDEBAR_MIN: u16 = 28;
/// The sidebar's share of the width, in percent, between the bounds above.
const SIDEBAR_SHARE: u32 = 28;

const TASK_ROWS: usize = 6;
const SPINNER: [&str; 8] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧"];
/// Below this width the agent needs every column. Space still switches agents.
const NARROW: u16 = 60;
/// A name keeps at least this many columns before row details give way.
const NAME_MIN: usize = 8;
thread_local! {
    /// Set from the model at the start of each draw. Styles are chosen deep
    /// in helpers that only see what they draw, and tests draw on their own
    /// threads.
    static PALETTE: Cell<Palette> = const { Cell::new(Palette::DEFAULT) };
}

fn palette() -> Palette {
    PALETTE.get()
}

fn dim() -> Style {
    palette().dim.style()
}

fn accent() -> Style {
    Style::new().fg(palette().accent)
}

fn warning() -> Style {
    Style::new().fg(palette().warning)
}

fn error() -> Style {
    Style::new().fg(palette().error)
}

fn success() -> Style {
    Style::new().fg(palette().success)
}

fn bold() -> Style {
    Style::new().add_modifier(Modifier::BOLD)
}

/// Marks background commands: after a name as `⌁n`, on a card's second line,
/// before each of [2]'s command rows and in the activity's status row.
const COMMAND_GLYPH: &str = "⌁";

/// Truncate keeping the end, for paths.
fn truncate_start(text: &str, width: usize) -> String {
    if text.width() <= width {
        return text.to_string();
    }
    if width == 0 {
        return String::new();
    }
    let mut kept = Vec::new();
    let mut used = 1;
    for c in text.chars().rev() {
        let w = c.width().unwrap_or(0);
        if used + w > width {
            break;
        }
        used += w;
        kept.push(c);
    }
    std::iter::once('…').chain(kept.into_iter().rev()).collect()
}

fn line_width(spans: &[Span<'_>]) -> usize {
    spans.iter().map(Span::width).sum()
}

/// `spans` cut to `room` columns, truncating the span that crosses the edge.
fn fit(mut spans: Vec<Span<'_>>, room: usize) -> Vec<Span<'_>> {
    let mut used = 0;
    let mut keep = spans.len();
    for (i, span) in spans.iter_mut().enumerate() {
        let w = span.width();
        if used + w > room {
            *span = Span::styled(truncate_end(&span.content, room - used), span.style);
            keep = i + 1;
            break;
        }
        used += w;
    }
    spans.truncate(keep);
    spans
}

/// Left spans, then right spans flush to `width`. The left side yields first,
/// and a right side wider than the line is cut too, so nothing overflows.
fn justify<'a>(left: Vec<Span<'a>>, right: Vec<Span<'a>>, width: usize) -> Line<'a> {
    let right = if line_width(&right) > width {
        fit(right, width)
    } else {
        right
    };
    let right_width = line_width(&right);
    let mut left = fit(
        left,
        width.saturating_sub(right_width + usize::from(right_width > 0)),
    );
    let pad = width.saturating_sub(line_width(&left) + right_width);
    left.push(Span::raw(" ".repeat(pad)));
    left.extend(right);
    Line::from(left)
}

/// One glyph per state: a spinner that stops when the agent goes quiet, and
/// attention glyphs that read without colour.
fn glyph(status: &AgentStatus, now: SystemTime) -> Span<'static> {
    match status {
        AgentStatus::NoSession => Span::styled("·", dim()),
        AgentStatus::Exited => Span::styled("○", dim()),
        AgentStatus::Idle => Span::raw("●"),
        AgentStatus::Starting { .. }
        | AgentStatus::Restarting
        | AgentStatus::Working {
            pulse: Pulse::Steady,
            ..
        } => Span::raw(spinner(now)),
        AgentStatus::Working {
            pulse: Pulse::Stale,
            ..
        } => Span::styled(SPINNER[0], dim()),
        AgentStatus::Asking { .. } => Span::styled("◆", warning().add_modifier(Modifier::BOLD)),
        AgentStatus::Failed { .. } => Span::styled("!", error().add_modifier(Modifier::BOLD)),
        AgentStatus::Done { .. } => Span::styled("✓", success().add_modifier(Modifier::BOLD)),
        AgentStatus::Interrupted { .. } => Span::styled("■", dim()),
    }
}

/// Agents waiting on the user read BOLD, like unread mail. Dead ones DIM.
fn name_style(status: &AgentStatus, selected: bool) -> Style {
    let base = match status {
        AgentStatus::NoSession | AgentStatus::Exited => dim(),
        AgentStatus::Asking { .. } | AgentStatus::Failed { .. } | AgentStatus::Done { .. } => {
            Style::new().add_modifier(Modifier::BOLD)
        }
        AgentStatus::Idle
        | AgentStatus::Starting { .. }
        | AgentStatus::Restarting
        | AgentStatus::Working { .. }
        | AgentStatus::Interrupted { .. } => Style::new(),
    };
    if selected {
        base.add_modifier(Modifier::BOLD)
    } else {
        base
    }
}

fn ago(since: SystemTime, now: SystemTime) -> String {
    age(now.duration_since(since).unwrap_or_default())
}

/// `38s`, `4m`, `2h`, `3d`.
fn age(elapsed: Duration) -> String {
    let secs = elapsed.as_secs();
    match secs {
        0..60 => format!("{secs}s"),
        60..3600 => format!("{}m", secs / 60),
        3600..86_400 => format!("{}h", secs / 3600),
        _ => format!("{}d", secs / 86_400),
    }
}

/// `4m+`: how long a background command has run at least, as of the latest
/// listing of it. An agent that has gone idle isn't listed again, so it may
/// have ended since.
fn at_least(elapsed: Duration) -> String {
    format!("{}+", age(elapsed))
}

fn hint<'a>(key: &'a str, desc: &'a str) -> [Span<'a>; 3] {
    [
        Span::raw(key),
        Span::styled(format!(" {desc}"), dim()),
        Span::raw("  "),
    ]
}

fn hints<'a>(pairs: &[(&'a str, &'a str)]) -> Vec<Span<'a>> {
    let mut spans: Vec<Span<'a>> = pairs.iter().flat_map(|(k, d)| hint(k, d)).collect();
    spans.pop();
    spans
}

/// Keeps `selected` at least `margin` rows from either edge of a `height`
/// tall viewport, moving `offset` only when it must.
fn scroll(offset: usize, selected: usize, height: usize, len: usize) -> usize {
    let margin = 2.min(height.saturating_sub(1) / 2);
    let offset = if selected < offset + margin {
        selected.saturating_sub(margin)
    } else if selected + margin >= offset + height {
        selected + margin + 1 - height
    } else {
        offset
    };
    offset.min(len.saturating_sub(height))
}

fn badge(text: &'static str) -> Span<'static> {
    Span::styled(
        text,
        Style::new()
            .fg(palette().accent)
            .add_modifier(Modifier::REVERSED | Modifier::BOLD),
    )
}

fn display_path(path: &Path, home: Option<&Path>) -> String {
    match home.and_then(|home| path.strip_prefix(home).ok()) {
        Some(rest) => format!("~/{}", rest.display()),
        None => path.display().to_string(),
    }
}

/// Where the screen's regions go, a function of its size alone.
pub struct Geometry {
    footer: Rect,
    left: Rect,
    right: Rect,
    /// Inside the main view's border and padding.
    pub terminal: Rect,
    /// The list's room inside the sidebar's border. As if the sidebar were
    /// there while it's hidden, so moving in the list still works.
    pub sidebar: Rect,
    pub sidebar_shown: bool,
}

/// The panel padding keeps the agent's own full-width rules off our border.
const PANE_PADDING: Padding = Padding::horizontal(1);

pub(crate) use page::command_heading_row;

pub fn geometry(area: Rect, screen: Screen) -> Geometry {
    let [body, footer] = Layout::vertical([Constraint::Min(0), Constraint::Length(1)]).areas(area);
    let borders = 2;
    let sidebar_width = if body.width < NARROW || screen == Screen::Full {
        0
    } else {
        let share = u32::from(body.width) * SIDEBAR_SHARE / 100;
        u16::try_from(share)
            .unwrap_or(u16::MAX)
            .clamp(SIDEBAR_MIN, SIDEBAR_MAX)
            + borders
    };
    let [left, right] =
        Layout::horizontal([Constraint::Length(sidebar_width), Constraint::Min(0)]).areas(body);
    let sidebar = if sidebar_width > 0 {
        Rect::new(
            left.x + 1,
            left.y + 1,
            left.width.saturating_sub(2),
            sidebar::list_room(left.height),
        )
    } else {
        Rect::new(0, 0, SIDEBAR_MIN, sidebar::list_room(body.height))
    };
    Geometry {
        footer,
        left,
        right,
        terminal: Block::bordered().padding(PANE_PADDING).inner(right),
        sidebar,
        sidebar_shown: sidebar_width > 0,
    }
}

/// Draws one frame from the model and hands back what the draw laid out.
pub fn paint<B: Backend>(terminal: &mut Terminal<B>, m: &mut Model) -> Result<(), B::Error> {
    let mut laid = None;
    terminal.draw(|frame| laid = Some(draw(frame, m)))?;
    if let Some(drawn) = laid {
        crate::update::drawn(m, drawn);
    }
    Ok(())
}

/// lazygit-style: two titled, rounded panels (the agents, and the selected
/// agent's terminal) with the focused one's border in Cyan, over a one-line
/// status bar carrying the mode badge and context hints.
///
/// The model is only read. What the draw learned about the screen comes
/// back as [`Drawn`], the one write-back, which [`crate::update::drawn`]
/// applies.
pub fn draw(frame: &mut Frame<'_>, m: &Model) -> Drawn {
    PALETTE.set(m.palette);
    let Geometry {
        footer,
        left,
        right,
        terminal,
        sidebar: list,
        sidebar_shown,
    } = geometry(frame.area(), m.screen);
    let (sidebar_style, pane_style) = focus_styles(m);
    let mut drawn = Drawn {
        areas: Areas {
            sidebar: list,
            terminal,
            ..Areas::default()
        },
        ..Drawn::default()
    };

    if sidebar_shown {
        sidebar::draw(frame, m, left, sidebar_style, &mut drawn);
    } else {
        // The panels keep the keys while the sidebar is out of sight.
        drawn.work_room = Some(WorkRoom::Fits);
    }

    let pane_focused = matches!(m.focus(), Focus::Agent(_)) || m.main_focused();
    // The terminal's rect never depends on what [0] shows, so switching
    // between it and a document never resizes the agent's pty.
    if let Some(page) = page::page(m, terminal, usize::from(right.width), pane_style) {
        let block = panel(page.title, page.corner, pane_style, pane_focused)
            .padding(PANE_PADDING)
            .title_top(Line::from(sidebar::pad_title(page.right)).right_aligned());
        frame.render_widget(Paragraph::new(page.lines).block(block), right);
        drawn.areas.main = Some(page.laid);
        drawn.rows = page.built;
    } else {
        let (title, path) = pane_title(m, usize::from(right.width));
        let block = panel(title, path, pane_style, pane_focused).padding(PANE_PADDING);
        frame.render_widget(block, right);
        draw_terminal(frame, m, terminal);
    }

    draw_status_bar(frame, m, footer);

    draw_peek(frame, m, terminal);

    match &m.overlay {
        Overlay::None => {}
        Overlay::New(form) => draw_new(frame, m, form),
        Overlay::Switcher(switcher) => drawn.overlay_offset = draw_switcher(frame, m, switcher),
        Overlay::Picker(query) => drawn.overlay_offset = Some(draw_picker(frame, m, query)),
        Overlay::Confirm(confirm) => draw_confirm(frame, confirm, m.clock.wall),
        Overlay::Help(help) => drawn.overlay_offset = Some(draw_help(frame, m, help)),
        Overlay::Actions(target) => draw_actions(frame, m, target),
        Overlay::Talk(to) => draw_talk(frame, m, to),
        Overlay::Comment(draft) => {
            draw_comment(
                frame,
                &draft.to,
                &draft.lines,
                &draft.text,
                draft.rev.as_ref(),
            );
        }
        Overlay::Planning { planning, .. } => {
            draw_checking(frame, m.clock.wall, &planning.title(), planning.checking());
        }
        Overlay::Gathering(gathering) => {
            draw_checking(
                frame,
                m.clock.wall,
                &gathering.title(),
                gathering.checking(),
            );
        }
        Overlay::Broadcast(to) => draw_broadcast(frame, m, to),
    }
    drawn
}

fn sidebar_focused(m: &Model) -> bool {
    matches!(m.focus(), Focus::Nav(_)) && !m.main_focused()
}

/// Border styles for the sidebar and pane: Cyan on the panel keys go to,
/// DIM elsewhere and while an overlay has the keys.
fn focus_styles(m: &Model) -> (Style, Style) {
    let accent = accent();
    match m.focus() {
        Focus::Agent(_) => (dim(), accent),
        Focus::Nav(_) if m.main_focused() => (dim(), accent),
        Focus::Nav(_) => (accent, dim()),
        Focus::Overlay(_) => (dim(), dim()),
    }
}

/// A rounded panel with `title` in the top border and `corner` (a count or
/// a path) tucked into the bottom-right, lazygit-style (`1 of 6─╯`). The
/// focused panel's title takes the accent, as lazygit's active title does.
fn panel<'a>(
    mut title: Vec<Span<'a>>,
    mut corner: Vec<Span<'a>>,
    border: Style,
    focused: bool,
) -> Block<'a> {
    if focused {
        for span in title
            .iter_mut()
            .filter(|s| !s.style.add_modifier.contains(Modifier::DIM) && s.style.fg.is_none())
        {
            span.style = span.style.fg(palette().accent);
        }
    }
    if !title.is_empty() {
        title.insert(0, Span::raw(" "));
        title.push(Span::raw(" "));
    }
    if !corner.is_empty() {
        corner.insert(0, Span::raw(" "));
        corner.push(Span::styled("─", border));
    }
    Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(border)
        .title(Line::from(title))
        .title_bottom(Line::from(corner).right_aligned())
}

/// The tab strip needs `[1] `, the repo name at its shortest, the three
/// fixed tabs with their separators, and room for a two-digit Inbox count.
const TABS_MIN: usize = 4 + NAME_MIN + FIXED_TABS + 3;

/// `Inbox`, `Agents`, `Pinned` and the three ` · ` between the four tabs.
const FIXED_TABS: usize = 26;

/// `[1]` then the tabs, lazygit-style: the active one BOLD, the others
/// plain with a DIM `·` between. The form follows the width alone, so
/// moving the cursor never flips it: below `TABS_MIN` only the active tab
/// shows, and above it the repo name yields to fit.
fn sidebar_title(m: &Model, width: usize) -> Vec<Span<'static>> {
    let Some(_) = m.snapshot() else {
        return vec![Span::raw("[1] "), Span::styled("Loading…", dim())];
    };
    let repo = m.selected().map(|(repo, _)| repo.name().into_owned());
    let waiting = m.needs_you().len();
    let name = |tab: Tab, room: usize| match tab {
        Tab::NeedsYou if waiting > 0 => Some(format!("Inbox {waiting}")),
        Tab::NeedsYou => Some("Inbox".into()),
        Tab::Focus => repo.as_deref().map(|r| truncate_end(r, room)),
        Tab::Overview => Some("Agents".into()),
        Tab::Pinned => Some("Pinned".into()),
    };
    if width < TABS_MIN || repo.is_none() {
        let mut title = vec![Span::raw("[1]")];
        if let Some(active) = name(m.view.tab(), width.saturating_sub(4)) {
            title.push(Span::raw(" "));
            title.push(Span::styled(active, bold()));
        }
        return title;
    }
    let mut tabs = vec![Span::raw("[1] ")];
    let counted = match waiting {
        0 => 0,
        n => n.to_string().len() + 1,
    };
    for (i, tab) in Tab::ALL.into_iter().enumerate() {
        if i > 0 {
            tabs.push(Span::styled(" · ", dim()));
        }
        // An explicit default colour keeps the inactive tabs out of the
        // focused panel's accent, which would read them as one title.
        let style = if tab == m.view.tab() {
            bold()
        } else {
            Style::new().fg(Color::Reset)
        };
        let room = width.saturating_sub(4 + FIXED_TABS + counted).max(1);
        tabs.extend(name(tab, room).map(|n| Span::styled(n, style)));
    }
    tabs
}

/// `3 of 7`: where the selection is in the list, in the border's colour.
/// While the filter hides entries, a DIM `+7 hidden` leads it when `width`
/// has room.
fn sidebar_count(m: &Model, border: Style, width: usize) -> Vec<Span<'static>> {
    let items = m.items();
    let mut corner = Vec::new();
    let hidden = m.hidden();
    if hidden > 0 && width >= HIDDEN_MIN {
        corner.push(Span::styled(format!("+{hidden} hidden"), dim()));
    }
    if let Some(i) = m.cursor().and_then(|c| items.iter().position(|i| i == c)) {
        if !corner.is_empty() {
            corner.push(Span::styled(" · ", dim()));
        }
        corner.push(Span::styled(
            format!("{} of {}", i + 1, items.len()),
            border,
        ));
    }
    corner
}

/// The narrowest list that shows `+n hidden` beside `i of n`.
const HIDDEN_MIN: usize = 26;

/// What [0] says while another window has the agent, over its activity or
/// alone.
pub(crate) fn banner(windows: &Windows) -> Line<'static> {
    Line::styled(elsewhere_banner(windows), dim())
}

/// The pane's title (the selected agent) and its corner (the path, or a
/// shared-session warning), cut to fit `width`.
/// The title names what the pane shows: the session it's connected or
/// connecting to, else the selection its placeholder describes.
fn pane_title(m: &Model, width: usize) -> (Vec<Span<'static>>, Vec<Span<'static>>) {
    let shown = match m.pane.session() {
        Some(name) => match m.snapshot().and_then(|s| s.entry(name)) {
            Some((repo, entry)) => Some((repo, Some(entry))),
            None => return (vec![Span::styled(name.to_string(), bold())], Vec::new()),
        },
        None => m.selected(),
    };
    let Some((repo, entry)) = shown else {
        return (Vec::new(), Vec::new());
    };
    let identifier = bold();
    let repo_name = repo.name().into_owned();
    let mut title = vec![Span::raw("[0] ")];
    let mut branch_extra = None;
    match entry {
        Some(e) if e.name().as_str() != repo_name => {
            title.push(Span::styled(repo_name, dim()));
            title.push(Span::styled(" / ", dim()));
            title.push(Span::styled(e.name().to_string(), identifier));
            branch_extra = e
                .head()
                .and_then(Head::branch)
                .filter(|b| b.as_str() != e.name().as_str())
                .map(|b| b.as_str().to_owned());
        }
        Some(e) => {
            title.push(Span::styled(repo_name, identifier));
            if let Some(Head::Branch(branch)) = e.head() {
                title.push(Span::styled(format!(" {branch}"), dim()));
            }
        }
        None => title.push(Span::styled(repo_name, identifier)),
    }
    let pull = entry
        .and_then(Entry::head)
        .and_then(Head::branch)
        .zip(repo.key().root())
        .and_then(|(branch, root)| m.pulls.for_branch(root, branch))
        .map(|p| pull_spans(p, dim()));
    let title = with_work(title, branch_extra, pull, width.saturating_sub(6));
    let corner = if let Focus::Agent(c) = m.focus()
        && let Some(windows) = m.squished(&c.name)
    {
        vec![Span::styled(elsewhere_note(windows), warning())]
    } else {
        let path = entry
            .and_then(Entry::path)
            .or_else(|| repo.key().root().map(agent_core::paths::RepoRoot::path));
        path.map(|p| {
            vec![Span::styled(
                truncate_start(&display_path(p, m.home.as_deref()), width.saturating_sub(7)),
                dim(),
            )]
        })
        .unwrap_or_default()
    };
    (title, corner)
}

/// The title with the checkout's branch and pull request after it, in
/// `room` columns. The title keeps its own columns first, then the pull
/// request, and the branch takes what is left, cut with `…`.
fn with_work(
    mut title: Vec<Span<'static>>,
    branch: Option<String>,
    pull: Option<Vec<Span<'static>>>,
    room: usize,
) -> Vec<Span<'static>> {
    let left = room.saturating_sub(line_width(&title));
    let pull_width = pull.as_deref().map_or(0, line_width);
    if line_width(&title) > room || pull_width > left {
        return fit(title, room);
    }
    let for_branch = left - pull_width;
    if let Some(branch) = branch
        && for_branch >= WORK_SEPARATOR.chars().count() + BRANCH_MIN
    {
        let text = truncate_end(&branch, for_branch - WORK_SEPARATOR.chars().count());
        title.push(Span::styled(format!("{WORK_SEPARATOR}{text}"), dim()));
    }
    title.extend(pull.into_iter().flatten());
    title
}

const WORK_SEPARATOR: &str = " · ";

/// ` #N`, then `merged` or `closed` DIM unless the pull request is open.
fn pull_spans(p: &BranchPullRequest, number: Style) -> Vec<Span<'static>> {
    let state = match p.state {
        PullRequestState::Open => None,
        PullRequestState::Merged => Some(" merged"),
        PullRequestState::Closed => Some(" closed"),
    };
    std::iter::once(Span::styled(format!(" #{}", p.pr.number), number))
        .chain(state.map(|s| Span::styled(s, dim())))
        .collect()
}

fn centered(frame: &mut Frame<'_>, area: Rect, lines: Vec<Line<'_>>) {
    let height = u16::try_from(lines.len()).unwrap_or(1);
    let [middle] = Layout::vertical([Constraint::Length(height)])
        .flex(Flex::Center)
        .areas(area);
    frame.render_widget(Paragraph::new(lines).centered(), middle);
}

fn draw_terminal(frame: &mut Frame<'_>, m: &Model, area: Rect) {
    if let Pane::Connected(c) = &m.pane {
        let show_cursor = matches!(m.focus(), Focus::Agent(_)) && c.term.modes().cursor_visible;
        c.term.render(area, frame.buffer_mut(), show_cursor);
        return;
    }
    // An overlay clears only its own area, so a centred line would show
    // through beside it.
    if !matches!(m.overlay, Overlay::None) {
        return;
    }
    let action = |key: &'static str, text: String| {
        Line::from(vec![
            Span::styled(key, bold()),
            Span::raw(format!(" {text}")),
        ])
    };
    let line = match (&m.load, &m.pane, m.selected()) {
        (_, Pane::Connecting { name, .. } | Pane::Checking { name, .. }, _) => {
            Line::styled(format!("attaching to {name}…"), dim())
        }
        (_, Pane::Elsewhere { name }, _) => m
            .company(name)
            .windows()
            .map_or_else(|| banner(&Windows::unknown()), banner),
        (Load::Pending, ..) => Line::styled("Loading…", dim()),
        (_, _, None) => match nothing_listed(&m.view) {
            Some(said) => Line::styled(said, dim()),
            None => action("n", "new agent".into()),
        },
        (_, _, Some((repo, None))) => action("⏎", format!("focus {}", repo.name())),
        (_, _, Some((_, Some(entry)))) => match m.reach(entry) {
            Reach::Own => Line::styled("this TUI runs here", dim()),
            Reach::Restarting => Line::styled(format!("restarting {}…", entry.name()), dim()),
            Reach::Other {
                enter: Enter::Attach,
                ..
            } => Line::styled(format!("attaching to {}…", entry.name()), dim()),
            Reach::Other {
                enter: Enter::Resurrect | Enter::Restart(_),
                ..
            } => action("⏎", format!("resurrect {}", entry.name())),
            Reach::Other {
                enter: Enter::Start(_),
                ..
            } => action("⏎", format!("start {} here", m.harness_label)),
            Reach::Other {
                enter: Enter::Refused(why),
                ..
            } => Line::styled(why.to_string(), error()),
        },
    };
    centered(frame, area, vec![line]);
}

/// What a tab that can list nothing says when it does.
fn nothing_listed(view: &View) -> Option<&'static str> {
    match view {
        View::Pinned => Some("Nothing pinned"),
        View::NeedsYou(_) => Some("Nothing needs you"),
        View::Overview | View::Focus => None,
    }
}

/// A status-bar hint. Lower `rank` is dropped first when space runs out.
struct Hint<'a> {
    spans: [Span<'a>; 3],
    rank: u8,
}

fn ranked<'a>(key: &'a str, desc: &'a str, rank: u8) -> Hint<'a> {
    Hint {
        spans: hint(key, desc),
        rank,
    }
}

fn hints_width(hints: &[Hint<'_>]) -> usize {
    hints
        .iter()
        .map(|h| line_width(&h.spans))
        .sum::<usize>()
        .saturating_sub(2)
}

/// Drops the lowest ranked hints until the rest fit in `room`, keeping one.
fn drop_to_fit(hints: &mut Vec<Hint<'_>>, room: usize) {
    while hints.len() > 1 && hints_width(hints) > room {
        let lowest = hints
            .iter()
            .enumerate()
            .min_by_key(|(_, h)| h.rank)
            .map_or(0, |(i, _)| i);
        hints.remove(lowest);
    }
}

/// What needs you, led by the key that goes there, then the drafted
/// count. It shows and hides as a block at the right edge, so the
/// hints never shift.
fn status_counts(m: &Model, focus: &Focus<'_>, nav: &str) -> Vec<Span<'static>> {
    let mut counts: Vec<Span<'static>> = Vec::new();
    for (kind, n) in m.attention().parts() {
        let colour = match kind {
            Waiting::Asking => palette().warning,
            Waiting::Failed => palette().error,
            Waiting::Done => palette().success,
        };
        counts.extend([
            Span::styled(
                format!("{} {n}", kind.glyph()),
                Style::new().fg(colour).add_modifier(Modifier::BOLD),
            ),
            Span::raw("  "),
        ]);
    }
    counts.pop();
    if !counts.is_empty() {
        let key = match focus {
            Focus::Agent(_) => format!("{nav} a"),
            Focus::Nav(_) | Focus::Overlay(_) => "a".to_string(),
        };
        counts.splice(0..0, [Span::raw(key), Span::raw(" ")]);
    }
    if let Some(marks) = m.marks() {
        counts.splice(
            0..0,
            [
                Span::styled(format!("{} marked", marks.count()), accent()),
                Span::raw("  "),
            ],
        );
        if counts.len() == 2 {
            counts.pop();
        }
    }
    let comments = m.drafted();
    if comments > 0 {
        let lead = [
            Span::styled(
                format!("{comments} comment{}", if comments == 1 { "" } else { "s" }),
                dim(),
            ),
            Span::raw("  "),
        ];
        counts.splice(0..0, lead);
        if counts.len() == 2 {
            counts.pop();
        }
    }
    counts
}

/// The mode badge, then context hints, then the status message on the
/// right. Hints that don't fit are dropped least important first (`? keys`
/// always stays). The status never pushes hints out, which made the row
/// jitter as messages came and went, it's cut to fit instead.
fn draw_status_bar(frame: &mut Frame<'_>, m: &Model, area: Rect) {
    let focus = m.focus();
    let spelling = Spelling::of(&m.keys);
    let nav = spelling.nav();
    let hatch = m.keys.escape_hatch().map(|hatch| hatch.to_string());
    let table = if matches!(focus, Focus::Agent(_) | Focus::Overlay(Overlay::New(_))) {
        Vec::new()
    } else {
        keymap::footer(&Situation::of(m), &spelling)
    };
    let mut hints: Vec<Hint<'_>> = Vec::new();
    if let Focus::Agent(_) = focus {
        hints.push(ranked(nav, "nav", 9));
        if let Some(left) = spelling.chord(KeyField::FocusLeft) {
            hints.push(ranked(left, "panels", 6));
        }
        if let Some(actions) = spelling.chord(KeyField::Actions) {
            hints.push(ranked(actions, "actions", 5));
        }
        if let Some(hatch) = hatch.as_deref() {
            hints.push(ranked(hatch, "also leaves", 7));
        }
    } else if let Focus::Overlay(Overlay::New(_)) = focus {
        hints.extend([
            ranked("⌃U", "clear field", 4),
            ranked("⌃W", "delete word", 3),
            ranked("⇧Tab", "previous field", 2),
            ranked("⌃R", "use suggestion", 1),
        ]);
    } else if let Focus::Overlay(
        Overlay::Switcher(_)
        | Overlay::Picker(_)
        | Overlay::Talk(_)
        | Overlay::Broadcast(_)
        | Overlay::Comment(_),
    ) = focus
    {
        // The overlay's border carries its keys, so the footer doesn't
        // compete with it.
        hints.push(ranked("?", "keys", 9));
    } else {
        hints.extend(table.iter().map(|h| ranked(&h.keys, &h.label, h.rank)));
    }

    hints.sort_by_key(|hint| hint.spans[0].content == "?");
    let counts = status_counts(m, &focus, nav);
    // The counts sit between a space, the right edge's space and the
    // column `justify` keeps between the sides.
    let badge_width = 9 + match line_width(&counts) {
        0 => 0,
        counts => counts + 3,
    };
    let width = usize::from(area.width);
    drop_to_fit(&mut hints, width.saturating_sub(badge_width));
    let room_for_status = width.saturating_sub(badge_width + hints_width(&hints) + 3);
    let mut status = match m.shown_status() {
        Some((text, kind)) if room_for_status > 0 => {
            let style = match kind {
                StatusKind::Error => error(),
                StatusKind::Warning => warning(),
                StatusKind::Info => Style::new(),
            };
            let mut spans = fit(vec![Span::styled(text, style)], room_for_status);
            spans.push(Span::raw(" "));
            spans
        }
        _ => Vec::new(),
    };
    if !counts.is_empty() {
        status.push(Span::raw(" "));
        status.extend(counts);
        status.push(Span::raw(" "));
    }
    let label = match focus {
        Focus::Agent(_) => " AGENT ",
        _ if m.peeking() => " PEEK  ",
        Focus::Nav(_) | Focus::Overlay(_) => "  NAV  ",
    };
    let mut left = vec![badge(label), Span::raw("  ")];
    left.extend(hints.into_iter().flat_map(|h| h.spans));
    left.pop();
    frame.render_widget(Paragraph::new(justify(left, status, width)), area);
}

/// A centred rect of at most `width` x `height` (at least 5 tall), leaving
/// a margin around it.
fn overlay_area(frame: &Frame<'_>, width: u16, height: u16) -> Rect {
    centred(frame, width, height.max(5))
}

/// The least a box is drawn at, margin or not: a border around one row.
const MIN_BOX: (u16, u16) = (8, 3);
const TALK_WIDTH: u16 = 72;
/// Columns of the `›` prompt before the message's text.
const TALK_PROMPT: usize = 3;
/// The most rows the message's text takes before it scrolls.
const TALK_MAX_INPUT: usize = 12;

fn box_width(screen: u16, width: u16) -> u16 {
    width
        .min(screen.saturating_sub(4))
        .max(width.min(MIN_BOX.0))
        .min(screen)
}

/// A centred rect of at most `width` x `height`, leaving a margin around it
/// while the screen has the room for [`MIN_BOX`] beside it.
fn centred(frame: &Frame<'_>, width: u16, height: u16) -> Rect {
    let area = frame.area();
    let width = box_width(area.width, width);
    let height = height
        .min(area.height.saturating_sub(2))
        .max(height.min(MIN_BOX.1))
        .min(area.height);
    let [area] = Layout::horizontal([Constraint::Length(width)])
        .flex(Flex::Center)
        .areas(area);
    let [area] = Layout::vertical([Constraint::Length(height)])
        .flex(Flex::Center)
        .areas(area);
    area
}

/// Clears one extra column each side so underlying text doesn't touch the border.
fn clear_around(frame: &mut Frame<'_>, area: Rect) {
    let bounds = frame.area();
    let x = area.x.saturating_sub(1);
    let right = (area.x + area.width + 1).min(bounds.x + bounds.width);
    frame.render_widget(Clear, Rect::new(x, area.y, right - x, area.height));
}

fn overlay_block<'a>(title: &str, mut hints: Vec<Span<'a>>, border: Style) -> Block<'a> {
    while hints.last().is_some_and(|s| s.content.trim().is_empty()) {
        hints.pop();
    }
    hints.insert(0, Span::raw(" "));
    hints.push(Span::raw(" "));
    Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(border)
        .title(Span::styled(format!(" {title} "), bold()))
        .title_bottom(Line::from(hints).right_aligned())
}

fn highlighted<'a>(text: &'a str, query: &str, base: Style) -> Vec<Span<'a>> {
    let matched = fuzzy_match(query, text).unwrap_or_default();
    text.char_indices()
        .map(|(i, c)| {
            let style = if matched.contains(&i) {
                base.add_modifier(Modifier::BOLD).fg(palette().accent)
            } else {
                base
            };
            Span::styled(c.to_string(), style)
        })
        .collect()
}

type Item<'a> = (Vec<Span<'a>>, Vec<Span<'a>>);

/// Columns of a query overlay's width that aren't a row's: the border,
/// the list margin, the gutter and its pad.
const QUERY_ROW_INSET: usize = 6;

/// A query overlay: the input, then `items` with the one under the cursor
/// marked. `verb` is what `⏎` does with it, left out when nothing is under
/// it. A long query keeps its end in view. Returns the first row shown.
fn draw_query_list(
    frame: &mut Frame<'_>,
    title: &str,
    verb: Option<&str>,
    query: &Query,
    items: Vec<Item<'_>>,
) -> usize {
    let len = items.len();
    let area = overlay_area(
        frame,
        60,
        u16::try_from(len).unwrap_or(u16::MAX).saturating_add(3),
    );
    clear_around(frame, area);
    let keys: Vec<(&str, &str)> = verb
        .map(|verb| ("⏎", verb))
        .into_iter()
        .chain([("Esc", "close")])
        .collect();
    let block = overlay_block(title, hints(&keys), dim());
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let [input, list] = Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(inner);
    let list = list.inner(ratatui::layout::Margin::new(1, 0));
    let room = usize::from(input.width).saturating_sub(" › ".width() + 1);
    let prompt = Line::from(vec![
        Span::styled(" › ", accent()),
        Span::raw(truncate_start(&query.text, room)),
        Span::styled("█", dim()),
    ]);
    frame.render_widget(Paragraph::new(prompt), input);

    let index = query.index(len);
    let marked = verb.map(|_| index);
    let height = usize::from(list.height);
    let width = usize::from(list.width).saturating_sub(2);
    let offset = scroll(query.offset, index, height, len);
    let lines: Vec<Line> = items
        .into_iter()
        .enumerate()
        .skip(offset)
        .take(height)
        .map(|(i, (left, right))| {
            let gutter = if marked == Some(i) {
                Span::styled("▌", accent())
            } else {
                Span::raw(" ")
            };
            let mut line = justify(left, right, width);
            line.spans.insert(0, gutter);
            line
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), list);
    offset
}

/// An agent's row: its name, then its branch and pull request number DIM
/// (with `merged` or `closed` when it isn't open),
/// and its repo on the right when the name isn't the repo's. The branch
/// yields first when the row is short. The field the query matched is
/// marked: the name's or branch's matched characters, or the number for a
/// match on the pull request.
fn draw_switcher(frame: &mut Frame<'_>, m: &Model, switcher: &Switcher) -> Option<usize> {
    let snapshot = m.snapshot()?;
    let query = &switcher.query;
    let width = usize::from(centred(frame, 60, 5).width).saturating_sub(QUERY_ROW_INSET);
    let rows = switcher::rows(m, switcher);
    let verb = query.pick(&rows).and_then(SwitchRow::verb);
    let items: Vec<Item<'_>> = rows
        .iter()
        .filter_map(|row| match row {
            SwitchRow::Agent { name, field } => {
                let (repo, entry) = snapshot.entry(name)?;
                Some(switcher_row(m, repo, entry, *field, &query.text, width))
            }
            SwitchRow::Finding(pr) => Some((
                vec![Span::styled(
                    format!("finding the branch of #{}", pr.number),
                    dim(),
                )],
                Vec::new(),
            )),
            SwitchRow::Checkout(pr) => Some((
                vec![Span::raw(format!("check out #{}", pr.number))],
                vec![Span::styled("no agent on it", dim())],
            )),
        })
        .collect();
    Some(draw_query_list(frame, "Switch", verb, query, items))
}

fn switcher_row<'a>(
    m: &'a Model,
    repo: &'a Repo,
    entry: &'a Entry,
    field: SearchField,
    query: &str,
    width: usize,
) -> Item<'a> {
    let found = Searchable::of(m, repo, entry);
    let status = m.status(entry);
    let name_style = name_style(&status, false);
    let mut left = vec![glyph(&status, m.clock.wall), Span::raw(" ")];
    left.extend(match field {
        SearchField::Name => highlighted(entry.name().as_str(), query, name_style),
        _ => vec![Span::styled(entry.name().as_str(), name_style)],
    });
    let number: Vec<Span<'a>> = found.pull.map_or_else(Vec::new, |p| {
        let style = match field {
            SearchField::Number | SearchField::Title | SearchField::Url => {
                accent().add_modifier(Modifier::BOLD)
            }
            _ => dim(),
        };
        pull_spans(p, style)
    });
    let right: Vec<Span<'a>> = (repo.name() != entry.name().as_str())
        .then(|| Span::styled(repo.name().into_owned(), dim()))
        .into_iter()
        .collect();
    if let Some(branch) = found.branch {
        let room = width
            .saturating_sub(line_width(&left) + 1)
            .saturating_sub(line_width(&number))
            .saturating_sub(line_width(&right) + usize::from(!right.is_empty()));
        let branch = truncate_end(branch.as_str(), room);
        if room >= BRANCH_MIN {
            left.push(Span::raw(" "));
            left.extend(match field {
                SearchField::Branch => highlighted_owned(&branch, query)
                    .into_iter()
                    .map(|s| s.patch_style(dim()))
                    .collect(),
                _ => vec![Span::styled(branch, dim())],
            });
        }
    }
    left.extend(number);
    (left, right)
}

/// Columns a branch needs to be worth showing cut.
const BRANCH_MIN: usize = 4;

/// Every row says where its repo is (DIM), since a name alone can't tell
/// two clones apart, and a listed row its live count before that. A typed
/// path keeps its end. With no rows, the one row says why.
fn draw_picker(frame: &mut Frame<'_>, m: &Model, query: &Query) -> usize {
    let matches = picker_matches(m, &query.text);
    let rows = matches.rows();
    let verb = query.pick(rows).map(Pick::verb);
    let width = usize::from(centred(frame, 60, 5).width).saturating_sub(QUERY_ROW_INSET);
    // A place never takes more than half the row, so the name stays legible.
    let place = |path: &Path| {
        truncate_start(
            &path
                .parent()
                .map_or_else(String::new, |p| display_path(p, m.home.as_deref())),
            width / 2,
        )
    };
    let mut items: Vec<Item<'_>> = rows
        .iter()
        .filter_map(|pick| {
            Some(match pick {
                Pick::Listed(key) => {
                    let repo = m.snapshot()?.repo(key)?;
                    let live = repo.counts().live;
                    let mut right = Vec::new();
                    if live > 0 {
                        right.push(Span::raw(format!("● {live}  ")));
                    }
                    right.push(Span::styled(
                        repo.key()
                            .root()
                            .map(|r| place(r.path()))
                            .unwrap_or_default(),
                        dim(),
                    ));
                    (highlighted_owned(&repo.name(), &query.text), right)
                }
                Pick::Found(root) => (
                    highlighted_owned(&root.name(), &query.text),
                    vec![Span::styled(place(root.path()), dim())],
                ),
                Pick::Path(path) => {
                    let right = Span::styled("add its repo", dim());
                    let room = width.saturating_sub(right.width() + 1);
                    (
                        vec![Span::raw(truncate_start(
                            &display_path(path, m.home.as_deref()),
                            room,
                        ))],
                        vec![right],
                    )
                }
            })
        })
        .collect();
    match matches {
        Picks::Rows(_) => {}
        Picks::NoMatch => items.push((vec![Span::styled("no match", dim())], Vec::new())),
        Picks::Unusable(why) => {
            let text = match why {
                Unusable::UserHome => "~user paths aren't supported",
                Unusable::NoHome => "~ needs HOME set",
            };
            items.push((vec![Span::styled(text, error())], Vec::new()));
        }
    }
    draw_query_list(frame, "Repos", verb, query, items)
}

fn highlighted_owned(text: &str, query: &str) -> Vec<Span<'static>> {
    highlighted(text, query, Style::new())
        .into_iter()
        .map(|s| Span::styled(s.content.into_owned(), s.style))
        .collect()
}

/// `text` split into rows of at most `width` columns, breaking at spaces
/// where it can and keeping its newlines.
pub(crate) fn wrap(text: &str, width: usize) -> Vec<String> {
    let columns = Columns::new(width).unwrap_or(Columns::ONE);
    Wrapped::of(text, columns)
        .rows()
        .iter()
        .map(|row| text[row.clone()].trim_end().to_string())
        .collect()
}

fn spinner(now: SystemTime) -> &'static str {
    let tick = now
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() / 100);
    SPINNER[usize::try_from(tick).unwrap_or(0) % SPINNER.len()]
}

fn draw_new(frame: &mut Frame<'_>, m: &Model, form: &NewAgent) {
    let width = 64.min(frame.area().width.saturating_sub(4));
    let inner = usize::from(width).saturating_sub(4);
    let field_width = inner.saturating_sub(9);
    let fields = Fields::of(form);
    let derived = m.derive(form);
    let mut lines = Vec::new();

    let task_rows = TASK_ROWS.min(usize::from(frame.area().height.saturating_sub(14)).max(1));
    lines.extend(task_lines(
        form,
        &fields,
        &m.harness_label,
        field_width,
        task_rows,
    ));
    let problem = target_problem(form, &derived);
    match &problem {
        Some(why) => lines.extend(
            wrap(why, inner.saturating_sub(8))
                .into_iter()
                .map(|row| Line::from(vec![form_indent(), Span::styled(row, error())])),
        ),
        None => lines.push(Line::raw("")),
    }
    let failure = form
        .error
        .as_ref()
        .filter(|e| problem.as_deref() != Some(e.to_string().as_str()));

    lines.push(name_line(m, form, &derived, &fields, inner));
    let message = name_message(form, &derived, failure);
    lines.extend(name_note(
        message.as_ref(),
        derived.name.len(),
        m.name_limit,
        inner,
    ));
    lines.push(Line::raw(""));

    lines.push(repo_line(m, form, &derived, &fields, inner));
    finish_form(frame, form, &derived, m.clock.wall, lines, width);
}

fn form_indent() -> Span<'static> {
    Span::raw(" ".repeat(8))
}

/// What's wrong with the branch sits under it, live for a pasted link and
/// after ⏎ for anything else, since a branch is invalid mid-word.
fn target_problem(form: &NewAgent, derived: &Derived) -> Option<String> {
    match (form.kind, &derived.submission) {
        (FormKind::Checkout, Submission::Blocked(Blocked::Target(why)))
            if derived.link_pasted || form.error.is_some() =>
        {
            Some(why.clone())
        }
        _ => None,
    }
}

/// The name row: the suggestion dim with where it came from until one is
/// typed. Typed characters that don't fit or aren't allowed are red.
fn name_line(
    m: &Model,
    form: &NewAgent,
    derived: &Derived,
    fields: &Fields,
    inner: usize,
) -> Line<'static> {
    let mut name = vec![fields.label(Field::Name, "name")];
    let mut source = Vec::new();
    if form.name.is_empty() {
        name.push(fields.cursor(Field::Name));
        match &derived.suggestion {
            Some(suggestion) => {
                name.push(Span::styled(suggestion.name.clone(), dim()));
                let from = match &suggestion.source {
                    NameSource::PullRequest(found) => {
                        let from = match found {
                            PrBranch::Asking => {
                                format!("{} looking up the PR's branch", spinner(m.clock.wall))
                            }
                            PrBranch::Found => "from the PR's branch".to_string(),
                            PrBranch::Failed(why) => format!("no PR branch: {}", why.first_line()),
                        };
                        if form.kind == FormKind::New
                            && matches!(derived.target, Some(Checkout::PullRequest(_)))
                        {
                            format!("{from} · Esc then c checks it out")
                        } else {
                            from
                        }
                    }
                    NameSource::Link => "from the link".to_string(),
                    NameSource::Words => "from the prompt".to_string(),
                    NameSource::Branch => "from the branch".to_string(),
                    NameSource::Model => format!("named by {}", m.harness_label),
                };
                source.push(Span::styled(from, dim()));
            }
            None => name.push(Span::styled(
                match form.kind {
                    FormKind::New => "from the prompt, or type one",
                    FormKind::Checkout => "from the branch, or type one",
                },
                dim(),
            )),
        }
        if let NamingState::Asking = form.naming.state {
            source = vec![Span::styled(
                format!("{} asking {}", spinner(m.clock.wall), m.harness_label),
                dim(),
            )];
        }
    } else {
        let bad: Vec<usize> = invalid_chars(&form.name)
            .into_iter()
            .map(|(i, _)| i)
            .collect();
        let max = m.name_limit.bytes();
        name.extend(form.name.char_indices().map(|(i, c)| {
            let wrong = i + c.len_utf8() > max || bad.contains(&i);
            Span::styled(c.to_string(), if wrong { error() } else { Style::new() })
        }));
        name.push(fields.cursor(Field::Name));
    }
    justify(name, source, inner)
}

/// What to say under the name: the form's own error, else what the name
/// check found.
fn name_message(
    form: &NewAgent,
    derived: &Derived,
    failure: Option<&Cause>,
) -> Option<(String, Style)> {
    let (red, yellow) = (error(), warning());
    match (&form.phase, failure, &derived.check) {
        (Phase::Submitting { .. }, ..) | (_, None, NameCheck::Empty | NameCheck::Free(_)) => None,
        (_, Some(failure), _) => Some((failure.to_string(), red)),
        (_, None, NameCheck::TooLong { over, .. }) => Some((
            format!(
                "{over} {} over the session host's limit",
                if over.get() == 1 {
                    "character"
                } else {
                    "characters"
                }
            ),
            red,
        )),
        (_, None, NameCheck::Invalid(why)) => Some((why.clone(), red)),
        (_, None, NameCheck::Own) => Some(("this TUI runs in that session".into(), yellow)),
        (_, None, NameCheck::MainCheckout { repo }) => Some((
            match form.kind {
                FormKind::New => {
                    format!("{repo}'s main checkout: select it in the list and press ⏎")
                }
                FormKind::Checkout => format!("{repo}'s main checkout: pick another name"),
            },
            yellow,
        )),
        (_, None, NameCheck::Live { .. } | NameCheck::Exited { .. } | NameCheck::Idle { .. }) => {
            let (text, style) = match &derived.submission {
                Submission::Ready(Launchable::Checkout {
                    target: Checkout::Branch(_),
                    ..
                }) => ("already on that branch · ⏎ shows it".to_string(), yellow),
                Submission::Ready(Launchable::Checkout {
                    target: Checkout::PullRequest(_),
                    ..
                }) => (
                    "already an agent · ⏎ shows it if its branch is the PR's".to_string(),
                    yellow,
                ),
                Submission::Blocked(Blocked::InAnotherRepo(repo)) => {
                    (format!("already an agent in {repo}"), red)
                }
                Submission::Blocked(Blocked::OnAnotherBranch(Some(on))) => {
                    (format!("already an agent on {on}"), red)
                }
                Submission::Blocked(Blocked::OnAnotherBranch(None)) => {
                    ("already an agent on a detached HEAD".to_string(), red)
                }
                Submission::Ready(Launchable::Attach { task: Some(_), .. }) => (
                    "already running: the prompt will be typed into it".to_string(),
                    yellow,
                ),
                Submission::Ready(Launchable::Attach { task: None, .. }) => {
                    ("already running · ⏎ shows it".to_string(), yellow)
                }
                Submission::Ready(Launchable::Resurrect(_)) => {
                    ("exited · ⏎ resurrects it".to_string(), yellow)
                }
                Submission::Blocked(Blocked::ExitedWithPrompt) => (
                    "exited, so clear the prompt to resurrect it".to_string(),
                    yellow,
                ),
                Submission::Ready(Launchable::Start { .. }) => {
                    ("an idle worktree · ⏎ starts it".to_string(), yellow)
                }
                Submission::Ready(Launchable::Create { .. }) | Submission::Blocked(_) => {
                    (String::new(), yellow)
                }
            };
            Some((text, style))
        }
    }
}

/// The message under the name with the name's length beside its first row.
/// Worker errors can be long, so they wrap rather than being cut.
fn name_note(
    message: Option<&(String, Style)>,
    length: usize,
    limit: NameLimit,
    inner: usize,
) -> Vec<Line<'static>> {
    let max = limit.bytes();
    let counter_style = if length > max { error() } else { dim() };
    let counter = vec![Span::styled(format!("{length}/{max}"), counter_style)];
    let rows: Vec<String> = match &message {
        Some((text, _)) => wrap(text, inner.saturating_sub(8 + counter[0].width() + 1)),
        None => Vec::new(),
    };
    if rows.is_empty() && length == 0 {
        return Vec::new();
    }
    let style = message.as_ref().map_or(dim(), |(_, style)| *style);
    let mut rows = rows.into_iter();
    let mut first = vec![form_indent()];
    first.extend(rows.next().map(|row| Span::styled(row, style)));
    let mut lines = vec![justify(first, counter, inner)];
    lines.extend(rows.map(|row| Line::from(vec![form_indent(), Span::styled(row, style)])));
    lines
}

/// Draws the assembled form, sized to its lines.
fn finish_form(
    frame: &mut Frame<'_>,
    form: &NewAgent,
    derived: &Derived,
    now: SystemTime,
    lines: Vec<Line<'static>>,
    width: u16,
) {
    let keys = form_keys(form, derived, now, usize::from(width).saturating_sub(4));
    let height = u16::try_from(lines.len())
        .unwrap_or(u16::MAX)
        .saturating_add(2);
    let area = overlay_area(frame, width, height);
    clear_around(frame, area);
    let title = match form.kind {
        FormKind::New => "New agent",
        FormKind::Checkout => "Check out for review",
    };
    let block = overlay_block(title, keys, dim()).padding(Padding::horizontal(1));
    frame.render_widget(Paragraph::new(lines).block(block), area);
}

/// The form's field labels and cursor, which show focus only while it
/// takes input.
struct Fields {
    focus: Option<Field>,
}

impl Fields {
    fn of(form: &NewAgent) -> Self {
        let focus = match form.phase {
            Phase::Editing => Some(form.focus),
            Phase::Submitting { .. } => None,
        };
        Self { focus }
    }

    fn label(&self, field: Field, text: &'static str) -> Span<'static> {
        let style = if self.focus == Some(field) {
            accent().add_modifier(Modifier::BOLD)
        } else {
            dim()
        };
        Span::styled(format!("{text:<8}"), style)
    }

    fn cursor(&self, field: Field) -> Span<'static> {
        if self.focus == Some(field) {
            Span::styled("█", dim())
        } else {
            Span::raw("")
        }
    }
}

/// The prompt, wrapped on words, its last `task_rows` rows shown with a
/// marker for the rest.
fn task_lines(
    form: &NewAgent,
    fields: &Fields,
    harness_label: &str,
    field_width: usize,
    task_rows: usize,
) -> Vec<Line<'static>> {
    let mut lines = Vec::new();
    let mut rows = if form.task.is_empty() {
        Vec::new()
    } else {
        wrap(&form.task, field_width)
    };
    if let Some(last) = rows.last_mut() {
        let typed = form.task.len() - form.task.trim_end_matches(' ').len();
        let room = field_width.saturating_sub(last.width());
        last.push_str(&" ".repeat(typed.min(room)));
    }
    let hidden = rows.len().saturating_sub(task_rows);
    rows.drain(..hidden);
    let (label, placeholder) = match form.kind {
        FormKind::New => (
            "prompt",
            format!("first message for {harness_label} (optional)"),
        ),
        FormKind::Checkout => ("branch", "a branch, or a GitHub PR link".to_string()),
    };
    if rows.is_empty() {
        lines.push(Line::from(vec![
            fields.label(Field::Task, label),
            fields.cursor(Field::Task),
            Span::styled(placeholder, dim()),
        ]));
    } else {
        let last = rows.len() - 1;
        for (i, row) in rows.into_iter().enumerate() {
            let lead = match (i, hidden) {
                (0, 0) => fields.label(Field::Task, label),
                (0, n) => Span::styled(format!("{:<8}", format!("↑{n}")), dim()),
                _ => Span::raw(" ".repeat(8)),
            };
            let mut spans = vec![lead, Span::raw(row)];
            if i == last {
                spans.push(fields.cursor(Field::Task));
            }
            lines.push(Line::from(spans));
        }
    }
    lines
}

/// The repo row: the default DIM, a search completed inline, a path checked.
fn repo_line(
    m: &Model,
    form: &NewAgent,
    derived: &Derived,
    fields: &Fields,
    inner: usize,
) -> Line<'static> {
    let red = error();
    let attaching = matches!(
        &derived.submission,
        Submission::Ready(
            Launchable::Attach { .. } | Launchable::Resurrect(_) | Launchable::Start { .. }
        ) | Submission::Blocked(Blocked::ExitedWithPrompt)
    );
    let mut repo = vec![fields.label(Field::Repo, "repo")];
    let mut right = Vec::new();
    match &derived.repo_input {
        _ if attaching => {
            repo.push(Span::styled(form.repo.text.clone(), dim()));
            repo.push(Span::styled("unused: it already exists", dim()));
        }
        RepoInput::Default(root) => {
            repo.push(fields.cursor(Field::Repo));
            match root {
                Some(root) => repo.push(Span::styled(root.name().into_owned(), dim())),
                None => repo.push(Span::styled("none selected", dim())),
            }
            let linked = match &derived.target {
                Some(Checkout::PullRequest(pr)) if form.kind == FormKind::Checkout => Some(pr),
                _ => None,
            };
            match linked {
                Some(pr) if root.as_ref().is_none_or(|root| root.name() != pr.repo) => {
                    right.push(Span::styled(
                        format!("the link is {}", pr.slug()),
                        warning(),
                    ));
                }
                _ if fields.focus == Some(Field::Repo) => {
                    right.push(Span::styled("type to search · ~/path", dim()));
                }
                _ => {}
            }
        }
        RepoInput::Search(found) => {
            repo.push(Span::raw(form.repo.text.clone()));
            match (derived.completion.clone(), found) {
                (Some(rest), _) => {
                    repo.push(fields.cursor(Field::Repo));
                    repo.push(Span::styled(rest, dim()));
                }
                (None, Some(root)) => {
                    repo.push(fields.cursor(Field::Repo));
                    repo.push(Span::styled(format!("  → {}", root.name()), dim()));
                }
                (None, None) => {
                    repo.push(fields.cursor(Field::Repo));
                    repo.push(Span::styled("  no repo matches", red));
                }
            }
            let count = repo_matches(m.snapshot(), &m.catalogue, &form.repo.text).len();
            if form.focus == Field::Repo && count > 1 {
                right.push(Span::styled(
                    format!("⌃N ⌃P {} of {count}", form.repo.index(count) + 1),
                    dim(),
                ));
            }
        }
        RepoInput::Checking(_) | RepoInput::Path(_) => {
            repo.push(Span::raw(form.repo.text.clone()));
            repo.push(fields.cursor(Field::Repo));
        }
        RepoInput::Missing(_) => {
            repo.push(Span::raw(form.repo.text.clone()));
            repo.push(fields.cursor(Field::Repo));
            repo.push(Span::styled("  no such directory", red));
        }
        RepoInput::Unsupported => {
            repo.push(Span::raw(form.repo.text.clone()));
            repo.push(fields.cursor(Field::Repo));
            repo.push(Span::styled("  ~user paths aren't supported", red));
        }
    }
    justify(repo, right, inner)
}

/// The form's bottom-border hints, dropped least important first to fit
/// `room` columns.
fn form_keys<'a>(
    form: &'a NewAgent,
    derived: &Derived,
    now: SystemTime,
    room: usize,
) -> Vec<Span<'a>> {
    if let Phase::Submitting { launch, .. } = &form.phase {
        return vec![
            Span::styled(
                format!(
                    "{} {} {}",
                    spinner(now),
                    launch.progress(),
                    launch.session()
                ),
                dim(),
            ),
            Span::raw("  "),
            Span::raw("Esc"),
            Span::styled(" background", dim()),
        ];
    }
    let enter = match &derived.submission {
        Submission::Ready(launch) => Some(launch.verb()),
        Submission::Blocked(_) => None,
    };
    let mut hints: Vec<Hint<'_>> = Vec::new();
    hints.extend(enter.map(|enter| ranked("⏎", enter, 9)));
    hints.push(
        match derived
            .completion
            .as_ref()
            .filter(|_| form.focus == Field::Repo)
        {
            Some(_) => ranked("Tab", "complete", 8),
            None => ranked("Tab", "next", 4),
        },
    );
    if form.kind == FormKind::New {
        if form.focus == Field::Task {
            hints.push(ranked("⌃J", "newline", 5));
        }
        hints.push(ranked("⌃E", "open in $EDITOR", 3));
    }
    hints.push(ranked("Esc", "cancel", 9));
    let used = |hints: &[Hint<'_>]| hints.iter().map(|h| line_width(&h.spans)).sum::<usize>();
    while hints.len() > 2 && used(&hints) > room {
        let lowest = hints
            .iter()
            .enumerate()
            .min_by_key(|(_, h)| h.rank)
            .map_or(0, |(i, _)| i);
        hints.remove(lowest);
    }
    hints.into_iter().flat_map(|h| h.spans).collect()
}

/// What a confirmation says: its title, the lines under it, the keys on
/// its border and the colour of that border.
struct ConfirmCard {
    title: String,
    body: Vec<Line<'static>>,
    keys: Vec<Span<'static>>,
    border: Style,
}

fn confirm_card(confirm: &Confirm, now: SystemTime) -> ConfirmCard {
    let warn = warning();
    let danger = error();
    let destructive = |key: &'static str, desc: &'static str| {
        vec![
            Span::styled(key, danger.add_modifier(Modifier::BOLD)),
            Span::styled(format!(" {desc}"), dim()),
            Span::raw("  "),
        ]
    };
    let (title, body, keys, border) = match confirm {
        Confirm::Kill(running) => (
            format!("Kill {}", running.name()),
            vec![
                Line::raw("Stops the session. The checkout and branch stay."),
                Line::styled("Resurrect it from the sidebar.", dim()),
            ],
            [destructive("y/⏎", "kill"), hints(&[("n/Esc", "cancel")])].concat(),
            warn,
        ),
        Confirm::Quit(unsent) => (
            "Quit with unsent work".to_string(),
            vec![
                Line::raw(format!(
                    "{} would be lost. Agents keep running.",
                    unsent_words(*unsent)
                )),
                Line::styled("They live in this TUI, not on disk.", dim()),
            ],
            [destructive("y/⏎", "quit"), hints(&[("n/Esc", "stay")])].concat(),
            warn,
        ),
        Confirm::Restart(ask) => restart_card(ask, now),
        Confirm::Restarts(ask) => restarts_card(ask, now),
        Confirm::MarkedKills(bulk) => marked_kills_card(bulk),
        Confirm::MarkedRemovals(bulk) => marked_removals_card(bulk),
        Confirm::MarkedRestarts(bulk) => marked_restarts_card(bulk, now),
        Confirm::Remove(proposal) => {
            let plan = proposal.plan();
            let mut body = match plan.deletes() {
                Deletes::Agent {
                    branches: Some(branches),
                    ..
                } => {
                    let mut lines = vec![Line::raw(format!(
                        "Deletes the session, the worktree and {}:",
                        branch_count(branches)
                    ))];
                    lines.extend(branch_rows(branches, danger.add_modifier(Modifier::BOLD)));
                    lines
                }
                Deletes::Agent { branches: None, .. } => vec![Line::raw(
                    "Deletes the session and the worktree. It created no branch.",
                )],
                Deletes::Session => vec![Line::raw(
                    "Deletes the session. No files or branches are touched.",
                )],
            };
            body.extend(
                plan.worktree_hazards()
                    .iter()
                    .map(|h| Line::styled(h.to_string(), danger.add_modifier(Modifier::BOLD))),
            );
            let mut keys: Vec<Span<'_>> = proposal
                .offers()
                .into_iter()
                .flat_map(|offer| {
                    let key = match offer.effect {
                        OfferEffect::Destroys => {
                            Span::styled(offer.key.to_string(), danger.add_modifier(Modifier::BOLD))
                        }
                        OfferEffect::Keeps => Span::raw(offer.key.to_string()),
                    };
                    [
                        key,
                        Span::styled(format!(" {}", offer.label), dim()),
                        Span::raw("  "),
                    ]
                })
                .collect();
            keys.extend(hints(&[("n/Esc", "cancel")]));
            let border = match proposal {
                Proposal::Clean(_) => warn,
                Proposal::Hazardous(_) => danger,
            };
            (format!("Remove {}", plan.name()), body, keys, border)
        }
    };
    ConfirmCard {
        title,
        body,
        keys,
        border,
    }
}

fn interrupt_glyph(stops: &Stops, now: SystemTime) -> Span<'static> {
    match stops.activity() {
        Some(Interrupts::Session(Busy::Asking)) => {
            Span::styled("◆", warning().add_modifier(Modifier::BOLD))
        }
        Some(Interrupts::Session(Busy::Delegating)) => Span::raw("↳"),
        Some(Interrupts::Session(Busy::Working | Busy::Booting) | Interrupts::Survivor) => {
            Span::raw(spinner(now))
        }
        None => Span::raw(COMMAND_GLYPH),
    }
}

type Card = (String, Vec<Line<'static>>, Vec<Span<'static>>, Style);

/// The key that goes ahead with something that interrupts or destroys, which
/// is BOLD Red so it differs from the border.
fn go_ahead(key: &'static str, what: &str) -> Vec<Span<'static>> {
    vec![
        Span::styled(key, error().add_modifier(Modifier::BOLD)),
        Span::styled(format!(" {what}"), dim()),
        Span::raw("  "),
    ]
}

/// What a restart may stop of the commands: a line for each that can be
/// named, and the rest counted so the total is never understated.
fn may_stop_lines(commands: &BackgroundCommands) -> Vec<Line<'static>> {
    let shown = CommandsShown::of(commands);
    let named = shown.named.iter().map(|command| {
        format!(
            "may stop {COMMAND_GLYPH} {} · {}",
            command.label(),
            at_least(command.running_at_least)
        )
    });
    let remainder = shown.remainder().map(|remainder| match remainder {
        Remainder::More(count) => format!("… and {count} more"),
        Remainder::Unnamed(count) => {
            format!("may stop {COMMAND_GLYPH} {}", counted_commands(count))
        }
    });
    named
        .chain(remainder)
        .map(|text| Line::styled(text, warning()))
        .collect()
}

fn restart_card(ask: &RestartAsk, now: SystemTime) -> Card {
    let plan = ask.plan();
    let stops = ask.stops();
    let mut body = Vec::new();
    match stops.and_then(|stops| Some((stops, stops.activity()?))) {
        Some((stops, interrupts)) => {
            body.push(Line::from(vec![
                interrupt_glyph(stops, now),
                Span::raw(format!(" {}", interrupts.label())),
            ]));
            body.push(Line::raw("The activity stops. The conversation resumes."));
        }
        None => body.push(Line::raw(format!(
            "Restarts {}. The conversation resumes.",
            plan.label()
        ))),
    }
    if let Some(commands) = stops.and_then(Stops::commands) {
        body.extend(may_stop_lines(commands));
    }
    if let Some(windows) = &ask.windows {
        body.push(Line::styled(
            format!("{} · its window disconnects", elsewhere_note(windows)),
            warning(),
        ));
    }
    let keys = [go_ahead("y/⏎", "restart"), hints(&[("n/Esc", "cancel")])].concat();
    (format!("Restart {}?", plan.name()), body, keys, warning())
}

const BUSY_LISTED: usize = 5;

/// One row per busy agent, up to [`BUSY_LISTED`].
fn busy_rows(fleet: &Fleet, now: SystemTime) -> Vec<Line<'static>> {
    let mut rows: Vec<Line<'static>> = fleet
        .would_stop()
        .iter()
        .take(BUSY_LISTED)
        .map(|b| {
            let plan = b.plan();
            let stops = b.stops();
            let what = match plan.end() {
                End::Started => stops.label(),
                End::LeftExited => format!(
                    "{}, stays exited",
                    stops.label_naming(|_| format!("{} working", plan.label()))
                ),
            };
            Line::from(vec![
                interrupt_glyph(b.stops(), now),
                Span::raw(format!(" {}  {what}", plan.name())),
            ])
        })
        .collect();
    if fleet.would_stop().len() > BUSY_LISTED {
        rows.push(Line::styled(
            format!("+{} more busy", fleet.would_stop().len() - BUSY_LISTED),
            dim(),
        ));
    }
    rows
}

/// The line after the busy rows: the idle agents, the exited ones whose
/// harness is stopped, and what else the user should know.
fn fleet_summary(ask: &FleetAsk) -> Option<String> {
    let mut parts = Vec::new();
    let (stopping, running): (Vec<_>, Vec<_>) = ask
        .fleet
        .idle()
        .iter()
        .map(Restart::plan)
        .partition(|plan| plan.end() == End::LeftExited);
    if !running.is_empty() {
        parts.push(format!("{} idle", running.len()));
    }
    if !stopping.is_empty() {
        let mut labels: Vec<_> = stopping.iter().map(|plan| plan.label()).collect();
        labels.sort_unstable();
        labels.dedup();
        parts.push(format!(
            "{} exited stop their {}",
            stopping.len(),
            labels.join("/")
        ));
    }
    if ask.elsewhere > 0 {
        parts.push(format!(
            "{} open in other windows, which disconnect",
            ask.elsewhere
        ));
    }
    if ask.fleet.own().is_some() {
        parts.push("this TUI's session stays".to_string());
    }
    let unplanned = ask.fleet.unplanned().len();
    if unplanned > 0 {
        parts.push(format!("{unplanned} can't be checked"));
    }
    (!parts.is_empty()).then(|| format!("{}.", parts.join(". ")))
}

/// What stopping the agents that would stop something costs, by what they
/// would stop, and that conversations resume.
fn fleet_warning(fleet: &Fleet) -> &'static str {
    let stops = || fleet.would_stop().iter().map(WouldStop::stops);
    match (
        stops().any(|stops| stops.activity().is_some()),
        stops().any(|stops| stops.commands().is_some()),
    ) {
        (false, false) => "Conversations resume.",
        (true, false) => "Busy ones stop mid-activity. Conversations resume.",
        (false, true) => "Busy ones may stop their commands. Conversations resume.",
        (true, true) => {
            "Busy ones stop mid-activity and may stop their commands. Conversations resume."
        }
    }
}

fn restarts_card(ask: &FleetAsk, now: SystemTime) -> Card {
    let fleet = &ask.fleet;
    let mut body = busy_rows(fleet, now);
    body.extend(fleet_summary(ask).map(Line::raw));
    body.push(Line::styled(fleet_warning(fleet), dim()));
    let mut keys = go_ahead("y", &format!("restart {}", fleet.total()));
    if !fleet.would_stop().is_empty() {
        keys.push(Span::raw("i"));
        keys.push(Span::styled(
            format!(" idle only ({})", fleet.idle().len()),
            dim(),
        ));
        keys.push(Span::raw("  "));
    }
    keys.extend(hints(&[("n/Esc", "cancel")]));
    (fleet.title(), body, keys, warning())
}

/// The most marked agents a bulk confirmation lists one by one.
const MARKED_LISTED: usize = 8;

/// One row or more per agent a bulk confirmation goes ahead with, up to
/// [`MARKED_LISTED`] agents, then a row per agent it leaves alone, after
/// `lead` so its name lines up with the others'.
fn branch_count(branches: &Several<DoomedBranch>) -> String {
    match branches.count().get() {
        1 => "1 branch".to_string(),
        n => format!("{n} branches"),
    }
}

/// One row per branch a removal deletes, with what deleting it loses.
fn branch_rows(branches: &Several<DoomedBranch>, danger: Style) -> Vec<Line<'static>> {
    branches
        .iter()
        .map(|branch| {
            let mut spans = vec![Span::raw(format!("  {}", branch.name()))];
            if let Some(loss) = branch.loss() {
                spans.push(Span::styled(format!("  {loss}"), danger));
            }
            Line::from(spans)
        })
        .collect()
}

fn marked_rows<T>(
    bulk: &Bulk<T>,
    lead: &str,
    rows: impl Fn(&T) -> Vec<Line<'static>>,
) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = bulk.go.iter().take(MARKED_LISTED).flat_map(rows).collect();
    let more = bulk.go.count().get().saturating_sub(MARKED_LISTED);
    if more > 0 {
        lines.push(Line::styled(format!("+{more} more"), dim()));
    }
    lines.extend(bulk.skipped.iter().map(|skipped| {
        Line::styled(
            format!("{lead}{}  skipped · {}", skipped.name, skipped.why),
            dim(),
        )
    }));
    lines
}

fn marked_kills_card(bulk: &Bulk<Running>) -> Card {
    let n = bulk.go.count();
    let mut body = marked_rows(bulk, "", |running| {
        vec![Line::raw(running.name().to_string())]
    });
    body.push(Line::styled(
        "Stops the sessions. Checkouts and branches stay.",
        dim(),
    ));
    let keys = [
        go_ahead("y/⏎", &format!("kill {n}")),
        hints(&[("n/Esc", "cancel")]),
    ]
    .concat();
    (format!("Kill {n} marked"), body, keys, warning())
}

fn marked_removals_card(bulk: &Bulk<Proposal>) -> Card {
    let n = bulk.go.count();
    let danger = error().add_modifier(Modifier::BOLD);
    let mut body = marked_rows(bulk, "", |proposal| {
        let plan = proposal.plan();
        let (deletes, branches) = match plan.deletes() {
            Deletes::Agent {
                branches: Some(branches),
                ..
            } => (
                format!("worktree and {}", branch_count(branches)),
                branch_rows(branches, danger),
            ),
            Deletes::Agent { branches: None, .. } => ("worktree".to_string(), Vec::new()),
            Deletes::Session => ("session only".to_string(), Vec::new()),
        };
        let mut rows = vec![Line::from(vec![
            Span::raw(plan.name().to_string()),
            Span::styled(format!("  {deletes}"), dim()),
        ])];
        rows.extend(branches);
        rows.extend(
            plan.worktree_hazards()
                .iter()
                .map(|h| Line::styled(format!("  {h}"), danger)),
        );
        rows
    });
    body.push(Line::styled(
        "Deletes each session, worktree and the branches listed.",
        dim(),
    ));
    let (key, label, border) = if bulk.loses_work() {
        ("Y", format!("discard and remove {n}"), error())
    } else {
        ("y", format!("remove {n}"), warning())
    };
    let keys = [go_ahead(key, &label), hints(&[("n/Esc", "cancel")])].concat();
    (format!("Remove {n} marked"), body, keys, border)
}

fn marked_restarts_card(bulk: &Bulk<RestartAsk>, now: SystemTime) -> Card {
    let n = bulk.go.count();
    let mut body = marked_rows(bulk, "  ", |ask| {
        let plan = ask.plan();
        let mut spans = match ask.stops() {
            Some(stops) => vec![
                interrupt_glyph(stops, now),
                Span::raw(format!(" {}  {}", plan.name(), stops.label())),
            ],
            None => vec![
                Span::raw(format!("  {}", plan.name())),
                Span::styled("  idle", dim()),
            ],
        };
        if let Some(windows) = &ask.windows {
            spans.push(Span::styled(
                format!("  {} · its window disconnects", elsewhere_note(windows)),
                warning(),
            ));
        }
        vec![Line::from(spans)]
    });
    body.push(Line::styled("Conversations resume.", dim()));
    let keys = [
        go_ahead("y/⏎", &format!("restart {n}")),
        hints(&[("n/Esc", "cancel")]),
    ]
    .concat();
    (format!("Restart {n} marked?"), body, keys, warning())
}

fn unsent_words(unsent: Unsent) -> String {
    let plural = |n: usize, what: &str| format!("{n} {what}{}", if n == 1 { "" } else { "s" });
    let mut parts = Vec::new();
    if unsent.restarts > 0 {
        parts.push(format!(
            "{} queued restart{} would not run",
            unsent.restarts,
            if unsent.restarts == 1 { "" } else { "s" }
        ));
    }
    if unsent.comments > 0 {
        parts.push(plural(unsent.comments, "draft comment"));
    }
    if unsent.messages > 0 {
        parts.push(plural(unsent.messages, "unsent message"));
    }
    parts.join(" and ")
}

fn draw_confirm(frame: &mut Frame<'_>, confirm: &Confirm, now: SystemTime) {
    let ConfirmCard {
        title,
        body,
        keys,
        border,
    } = confirm_card(confirm, now);
    let content = body
        .iter()
        .map(Line::width)
        .max()
        .unwrap_or(0)
        .max(line_width(&keys) + 4);
    let area = overlay_area(
        frame,
        u16::try_from(content + 6).unwrap_or(u16::MAX),
        u16::MAX,
    );
    let inner_width = usize::from(area.width).saturating_sub(6).max(1);
    let wrapped: usize = body
        .iter()
        .map(|l| l.width().div_ceil(inner_width).max(1))
        .sum();
    let height = u16::try_from(wrapped + 4).unwrap_or(u16::MAX);
    let area = overlay_area(frame, area.width, height);
    clear_around(frame, area);
    let mut lines = vec![Line::raw("")];
    lines.extend(body.into_iter().map(|mut l| {
        l.spans.insert(0, Span::raw("  "));
        l
    }));
    let paragraph = Paragraph::new(lines).wrap(ratatui::widgets::Wrap { trim: false });
    frame.render_widget(paragraph.block(overlay_block(&title, keys, border)), area);
}

fn draw_checking(frame: &mut Frame<'_>, now: SystemTime, title: &str, checking: &str) {
    let line = Line::from(vec![
        Span::raw(" "),
        Span::styled(format!("{} {checking}", spinner(now)), dim()),
    ]);
    let width = u16::try_from(line.width() + 6).unwrap_or(u16::MAX);
    let area = centred(frame, width.max(30), 3);
    clear_around(frame, area);
    let block = overlay_block(title, hints(&[("Esc", "cancel")]), warning());
    frame.render_widget(Paragraph::new(line).block(block), area);
}

fn draw_actions(frame: &mut Frame<'_>, m: &Model, target: &SessionName) {
    let actions = m.actions.all();
    let label_width = actions
        .iter()
        .map(|a| a.label.as_str().width())
        .max()
        .unwrap_or(0);
    let lines: Vec<Line<'_>> = actions
        .iter()
        .map(|action| {
            let detail = match &action.kind {
                Kind::Run(command) | Kind::Interactive(command) => command.program().to_string(),
                Kind::TerminalEvent { name, .. } => name.as_str().to_string(),
            };
            Line::from(vec![
                Span::styled(format!("   {}", action.key), bold()),
                Span::raw(format!("   {}", pad(action.label.as_str(), label_width))),
                Span::styled(format!("   {detail}"), dim()),
            ])
        })
        .collect();
    let width = lines.iter().map(Line::width).max().unwrap_or(0) + 3;
    let title = format!("Run on {target}");
    let width = width.max(title.width() + 6);
    let height = u16::try_from(lines.len())
        .unwrap_or(u16::MAX)
        .saturating_add(2);
    let area = centred(frame, u16::try_from(width).unwrap_or(u16::MAX), height);
    clear_around(frame, area);
    let block = overlay_block(&title, hints(&[("Esc", "close")]), dim());
    frame.render_widget(Paragraph::new(lines).block(block), area);
}

/// The room the send box gives a message on `screen`: its columns are the
/// box less its borders, the `›` prompt and a column for the caret, and its
/// rows at most half the screen or [`TALK_MAX_INPUT`]. None while the screen
/// leaves no column to type in. Draw and the key handler both ask it, so
/// they agree on where a row ends.
pub(crate) fn talk_room(screen: Rect) -> Option<Room> {
    let inner = usize::from(box_width(screen.width, TALK_WIDTH).saturating_sub(2));
    Some(Room {
        columns: Columns::new(inner.saturating_sub(TALK_PROMPT + 1))?,
        rows: NonZeroUsize::new(usize::from(screen.height / 2).min(TALK_MAX_INPUT))?,
    })
}

fn draw_talk(frame: &mut Frame<'_>, m: &Model, to: &SessionName) {
    let compose = m.tracked(to).and_then(|t| t.compose.as_ref());
    let empty = Message::default();
    let (quote, text, sending) = match compose {
        Some(Compose::Editing { quote, text }) => (quote.as_ref(), text, false),
        Some(Compose::Sending { text, .. }) => (None, text, true),
        None => (None, &empty, false),
    };
    let draft = m.draft(to);
    let shown = draft.len().min(3);
    let room = talk_room(frame.area());
    let wrapped = room.map(|r| Wrapped::of(text.as_str(), r.columns));
    let input_rows = room
        .zip(wrapped.as_ref())
        .map_or(1, |(r, w)| w.rows().len().clamp(1, r.rows.get()));
    let height = u16::try_from(
        2 + input_rows + shown + usize::from(draft.len() > shown) + usize::from(quote.is_some()),
    )
    .unwrap_or(u16::MAX);
    let area = centred(frame, TALK_WIDTH, height);
    clear_around(frame, area);
    let title_room = usize::from(area.width).saturating_sub(6);
    let inner_height = area.height.saturating_sub(2);
    let input_height = u16::try_from(input_rows)
        .unwrap_or(u16::MAX)
        .min(inner_height);
    let rows_above = inner_height - input_height;
    let quote_in_title = quote.is_some() && rows_above == 0;
    let (title, keys) = if sending {
        (format!("Sending to {to}…"), hints(&[("Esc", "close")]))
    } else {
        (
            talk_title(m, to, quote, quote_in_title.then_some(title_room)),
            hints(&[
                ("⏎", "send"),
                ("alt-⏎", "newline"),
                ("⌃E", "edit"),
                ("⌃V", "image"),
                ("Esc", "close"),
            ]),
        )
    };
    let block = overlay_block(&title, keys, dim());
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let lines = talk_rows(draft, shown, quote.filter(|_| !quote_in_title), title_room);
    let [above, input] = Layout::vertical([
        Constraint::Length(rows_above),
        Constraint::Length(input_height),
    ])
    .areas(inner);
    let hidden = u16::try_from(lines.len())
        .unwrap_or(u16::MAX)
        .saturating_sub(above.height);
    frame.render_widget(Paragraph::new(lines).scroll((hidden, 0)), above);
    let rows = wrapped.map_or_else(
        || vec![Line::from(Span::styled(" › ", accent()))],
        |w| input_rows_of(text, &w, usize::from(input.height), sending),
    );
    frame.render_widget(Paragraph::new(rows), input);
}

/// `Send to 3 · a, b, c`, the names cut to `room` columns.
fn broadcast_title(to: &Marks, room: usize) -> String {
    let names: Vec<String> = to.iter().map(ToString::to_string).collect();
    truncate_end(
        &format!("Send to {} · {}", to.count(), names.join(", ")),
        room,
    )
}

fn draw_broadcast(frame: &mut Frame<'_>, m: &Model, to: &Marks) {
    let empty = Message::default();
    let text = match &m.broadcast {
        Broadcast::Editing(text) => text,
        Broadcast::Idle | Broadcast::Sending(_) => &empty,
    };
    let room = talk_room(frame.area());
    let wrapped = room.map(|r| Wrapped::of(text.as_str(), r.columns));
    let input_rows = room
        .zip(wrapped.as_ref())
        .map_or(1, |(r, w)| w.rows().len().clamp(1, r.rows.get()));
    let height = u16::try_from(2 + input_rows).unwrap_or(u16::MAX);
    let area = centred(frame, TALK_WIDTH, height);
    clear_around(frame, area);
    let title = broadcast_title(to, usize::from(area.width).saturating_sub(6));
    let keys = hints(&[("⏎", "send"), ("alt-⏎", "newline"), ("Esc", "close")]);
    let block = overlay_block(&title, keys, dim());
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let rows = wrapped.map_or_else(
        || vec![Line::from(Span::styled(" › ", accent()))],
        |w| input_rows_of(text, &w, usize::from(inner.height), false),
    );
    frame.render_widget(Paragraph::new(rows), inner);
}

/// The rows of the message from the viewport's top, which `height` rows
/// are shown of. The first carries the prompt.
fn input_rows_of<'a>(
    text: &'a Message,
    wrapped: &Wrapped,
    height: usize,
    sending: bool,
) -> Vec<Line<'a>> {
    let caret_row = wrapped.row_of(text.caret());
    let first = scrolled(text.top(), caret_row, wrapped.rows().len(), height);
    wrapped
        .rows()
        .iter()
        .enumerate()
        .skip(first)
        .take(height)
        .map(|(i, row)| {
            let prompt = if i == first {
                Span::styled(" › ", accent())
            } else {
                Span::raw(" ".repeat(TALK_PROMPT))
            };
            let caret = (!sending && i == caret_row).then(|| text.caret() - row.start);
            input_row(prompt, &text.as_str()[row.clone()], caret, sending)
        })
        .collect()
}

/// One row of the message, with the caret drawn on the cluster it sits
/// before, or on a blank past the row's end.
fn input_row<'a>(prompt: Span<'a>, row: &'a str, caret: Option<usize>, sending: bool) -> Line<'a> {
    let style = if sending { dim() } else { Style::new() };
    let Some(at) = caret else {
        return Line::from(vec![prompt, Span::styled(row, style)]);
    };
    let (before, rest) = row.split_at(at);
    let under = rest.graphemes(true).next().unwrap_or(" ");
    let after = rest.get(under.len()..).unwrap_or_default();
    Line::from(vec![
        prompt,
        Span::styled(before, style),
        Span::styled(under, style.add_modifier(Modifier::REVERSED)),
        Span::styled(after, style),
    ])
}

/// What of a one-row `text` to show in `room` columns with its caret at
/// byte `caret`, and where the caret is in that. The caret's cluster and
/// some of what follows it stay in view.
fn windowed(text: &str, caret: usize, room: usize) -> (String, usize) {
    let (before, after) = text.split_at(caret);
    let one_line = |s: &str| s.replace('\n', " ");
    let after = truncate_end(&one_line(after), room.saturating_sub(1) / 2);
    let before = truncate_start(&one_line(before), room.saturating_sub(1 + after.width()));
    (format!("{before}{after}"), before.len())
}

/// The quote joins the title when the box has no row to show it above the
/// input, so a reply never hides what it answers.
fn talk_title(
    m: &Model,
    to: &SessionName,
    quote: Option<&crate::log::Quote>,
    quote_room: Option<usize>,
) -> String {
    let what = match (m.draft(to).is_empty(), quote) {
        (false, _) => "Send review",
        (true, Some(_)) => "Reply",
        (true, None) => "Send",
    };
    let mut title = format!("{what} to {to}");
    if let Some(hold) = m.hold(to) {
        let _ = write!(title, " · {}", hold.label());
    }
    if let (Some(quote), Some(room)) = (quote, quote_room) {
        let left = room.saturating_sub(title.width() + 5);
        let _ = write!(title, " · > {}", truncate_end(quote.as_str(), left));
    }
    title
}

fn talk_rows(
    draft: &[crate::review::Comment],
    shown: usize,
    quote: Option<&crate::log::Quote>,
    room: usize,
) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = draft
        .iter()
        .take(shown)
        .map(|comment| {
            Line::from(vec![
                Span::styled(" ✎ ", warning()),
                Span::styled(
                    truncate_end(
                        &format!("{}  {}", comment.label, comment.text),
                        room.saturating_sub(2),
                    ),
                    dim(),
                ),
            ])
        })
        .collect();
    if draft.len() > shown {
        lines.push(Line::styled(
            format!(" +{} more comments", draft.len() - shown),
            dim(),
        ));
    }
    if let Some(quote) = quote {
        lines.push(Line::styled(
            format!(
                " > {}",
                truncate_end(quote.as_str(), room.saturating_sub(2))
            ),
            dim(),
        ));
    }
    lines
}

/// The box that takes a comment on lines of a diff: the quoted lines DIM,
/// then the input.
fn draw_comment(
    frame: &mut Frame<'_>,
    to: &SessionName,
    selected: &[crate::review::LineInfo],
    text: &Message,
    rev: Option<&crate::review::Rev>,
) {
    let shown = selected.len().min(3);
    let height = u16::try_from(3 + shown + usize::from(selected.len() > shown)).unwrap_or(3);
    let area = centred(frame, 72, height);
    clear_around(frame, area);
    let refs: Vec<&crate::review::LineInfo> = selected.iter().collect();
    let place = selected
        .first()
        .map(|l| crate::review::label(&l.path, rev, &refs))
        .unwrap_or_default();
    let block = overlay_block(
        &format!("Comment · {place} · for {to}"),
        hints(&[("⏎", "add"), ("Esc", "cancel")]),
        dim(),
    );
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let room = usize::from(inner.width).saturating_sub(4);
    let mut lines: Vec<Line<'_>> = selected
        .iter()
        .take(shown)
        .map(|l| Line::styled(format!(" {}", truncate_end(&l.text, room)), dim()))
        .collect();
    if selected.len() > shown {
        lines.push(Line::styled(
            format!(" +{} more lines", selected.len() - shown),
            dim(),
        ));
    }
    let (row, caret) = windowed(text.as_str(), text.caret(), room);
    lines.push(input_row(
        Span::styled(" › ", accent()),
        &row,
        Some(caret),
        false,
    ));
    frame.render_widget(Paragraph::new(lines), inner);
}

/// The peek float: the agent's terminal at the pty's size, over everything
/// else, which is dimmed. A pty bigger than the screen is cropped.
fn draw_peek(frame: &mut Frame<'_>, m: &Model, terminal: Rect) {
    let (Some(peek), Some(name)) = (m.peek.as_ref().filter(|_| m.peeking()), m.peek_name()) else {
        return;
    };
    let shown = shown(m, peek);
    let screen = frame.area();
    for cell in &mut frame.buffer_mut().content {
        cell.modifier.insert(Modifier::DIM);
    }
    let size = match &shown {
        Shown::Live(term) => Some(term.size()),
        Shown::Watching | Shown::Attaching => None,
    };
    let (cols, rows) = size.map_or((terminal.width, terminal.height), |s| {
        (s.cols.get(), s.rows.get())
    });
    let PeekFrame { area, screen_crops } = PeekFrame::over(screen, (cols, rows));
    frame.render_widget(Clear, area);
    let title = m.snapshot().and_then(|s| s.entry(name)).map_or_else(
        || vec![Span::raw(name.to_string())],
        |(_, entry)| sidebar::status_line(m, entry, 0),
    );
    let mut keys = Vec::new();
    for hint in keymap::footer(&Situation::of(m), &Spelling::of(&m.keys)) {
        if !keys.is_empty() {
            keys.push(Span::styled(" · ", dim()));
        }
        keys.push(Span::raw(hint.keys));
        keys.push(Span::styled(format!(" {}", hint.label), dim()));
    }
    let mut title_spans = vec![Span::raw(" ")];
    title_spans.extend(title);
    if let Some(windows) = m.company(name).windows() {
        title_spans.push(Span::styled(
            format!("  {}", elsewhere_note(windows)),
            dim(),
        ));
    }
    title_spans.push(Span::raw(" "));
    let fits = line_width(&title_spans) + line_width(&keys) + 4 <= usize::from(area.width);
    let cropped = cols > area.width.saturating_sub(2) || rows > area.height.saturating_sub(2);
    let mut block = Block::bordered()
        .border_type(BorderType::Double)
        .border_style(accent())
        .title_top(Line::from(title_spans))
        .title_top(Line::from(if fits { keys } else { Vec::new() }).right_aligned());
    if screen_crops {
        block = block.title_bottom(Line::styled(" cropped, showing the bottom ", dim()));
    }
    let inner = block.inner(area);
    frame.render_widget(block, area);
    match shown {
        Shown::Live(term) if cropped => {
            render_bottom(term, (cols, rows), inner, frame.buffer_mut());
        }
        Shown::Live(term) => term.render(inner, frame.buffer_mut(), false),
        Shown::Watching => centered(
            frame,
            inner,
            vec![Line::styled(format!("watching {name}…"), dim())],
        ),
        Shown::Attaching => centered(
            frame,
            inner,
            vec![Line::styled(format!("attaching to {name}…"), dim())],
        ),
    }
}

/// What the float has to show.
enum Shown<'a> {
    Live(&'a agent_term::Terminal<Box<dyn agent_term::Emulator>>),
    Watching,
    Attaching,
}

/// Where the peek float sits: centred, and no taller than
/// three quarters of the screen so it reads as floating over the
/// TUI. A taller terminal is cropped to its bottom rows, where the prompt is.
struct PeekFrame {
    area: Rect,
    screen_crops: bool,
}

impl PeekFrame {
    fn over(screen: Rect, (cols, rows): (u16, u16)) -> Self {
        let max_height = screen.height - screen.height / 4;
        let wanted_width = cols.saturating_add(2);
        let wanted_height = rows.saturating_add(2);
        let width = wanted_width.min(screen.width);
        let height = wanted_height.min(max_height);
        Self {
            area: Rect::new(
                screen.x + (screen.width - width) / 2,
                screen.y + (screen.height - height) / 2,
                width,
                height,
            ),
            screen_crops: wanted_width > screen.width || wanted_height > screen.height,
        }
    }
}

fn shown<'a>(m: &'a Model, peek: &'a Peek) -> Shown<'a> {
    match peek {
        Peek::Watch(Watch {
            view: WatchView::Watched(watcher),
            ..
        }) => Shown::Live(&watcher.term),
        Peek::Watch(Watch {
            view: WatchView::Watching(_),
            ..
        }) => Shown::Watching,
        Peek::Pane => match &m.pane {
            Pane::Connected(c) => Shown::Live(&c.term),
            Pane::Empty
            | Pane::Checking { .. }
            | Pane::Connecting { .. }
            | Pane::Elsewhere { .. } => Shown::Attaching,
        },
    }
}

/// Draws a terminal of `size` into `area`, dropping rows from the top and
/// columns from the right so the bottom, where the prompt is, stays visible.
fn render_bottom(
    term: &agent_term::Terminal<Box<dyn agent_term::Emulator>>,
    (cols, rows): (u16, u16),
    area: Rect,
    buf: &mut ratatui::buffer::Buffer,
) {
    let full = Rect::new(0, 0, cols, rows);
    let mut scratch = ratatui::buffer::Buffer::empty(full);
    term.render(full, &mut scratch, false);
    let skip = rows.saturating_sub(area.height);
    for y in 0..area.height.min(rows) {
        for x in 0..area.width.min(cols) {
            if let (Some(from), Some(to)) = (
                scratch.cell((x, y + skip)),
                buf.cell_mut((area.x + x, area.y + y)),
            ) {
                *to = from.clone();
            }
        }
    }
}

fn pad(text: &str, width: usize) -> String {
    format!("{text}{}", " ".repeat(width.saturating_sub(text.width())))
}

/// The keybindings list: the focused context's keys, then the global ones,
/// one row each with the one under the cursor highlighted, and below it
/// a longer description of that row. Keys that do nothing here aren't
/// listed.
fn draw_help(frame: &mut Frame<'_>, m: &Model, state: &HelpState) -> usize {
    let situation = Situation::of(m);
    let help = keymap::help(&situation, &Spelling::of(&m.keys), &state.filter);
    let area = centred(frame, 78, 26);
    clear_around(frame, area);
    let describe = if area.height >= 12 { 5 } else { 0 };
    let [list_area, describe_area] =
        Layout::vertical([Constraint::Min(3), Constraint::Length(describe)]).areas(area);

    let selected = state.selected.min(help.len().saturating_sub(1));
    let block = help_block(state, help.len(), selected);
    let inner = block.inner(list_area);
    frame.render_widget(block, list_area);

    let notes = if state.filter.is_empty() {
        m.keys.notes()
    } else {
        Vec::new()
    };
    let (lines, selected_line) =
        help_lines(&help, &notes, situation.ctx.name(), selected, inner.width);
    let visible = usize::from(inner.height);
    let offset = scroll(state.offset, selected_line, visible, lines.len());
    frame.render_widget(
        Paragraph::new(
            lines
                .into_iter()
                .skip(offset)
                .take(visible)
                .collect::<Vec<_>>(),
        ),
        inner,
    );

    if describe > 0 {
        let text = help.get(selected).map_or("", |row| row.long);
        draw_description(frame, describe_area, state, text);
    }
    offset
}

fn help_block(state: &HelpState, rows: usize, selected: usize) -> Block<'static> {
    let mut block = Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(dim())
        .title_top(Line::styled(" Keybindings ", bold()).left_aligned())
        .title_top(Line::styled(" (type to filter) ", dim()).right_aligned())
        .title_bottom(
            Line::styled(
                format!(" {} of {rows} ", usize::from(rows > 0) + selected),
                dim(),
            )
            .right_aligned(),
        );
    if state.typing || !state.filter.is_empty() {
        block = block.title_bottom(
            Line::from(vec![
                Span::raw(format!(" filter: {}", state.filter)),
                Span::styled("█ ", dim()),
            ])
            .left_aligned(),
        );
    }
    block
}

/// The help's rows under their headers, and the line `selected` is on.
fn help_lines(
    help: &keymap::Help,
    notes: &[String],
    context: &str,
    selected: usize,
    width: u16,
) -> (Vec<Line<'static>>, usize) {
    let width = usize::from(width);
    let key_width = help
        .local
        .iter()
        .chain(&help.global)
        .map(|r| r.keys.width())
        .max()
        .unwrap_or(0)
        .min(20);
    let mut lines: Vec<Line<'static>> = Vec::new();
    let mut selected_line = 0;
    let mut index = 0;
    for (title, rows) in [("Local", &help.local), ("Global", &help.global)] {
        if rows.is_empty() {
            continue;
        }
        let mut header = vec![Span::styled(format!(" {title}"), bold())];
        if title == "Local" {
            header.push(Span::styled(format!("  {context}"), dim()));
        }
        lines.push(Line::from(header));
        for row in rows {
            let text = pad(
                &format!("  {}  {}", pad(&row.keys, key_width), row.label),
                width,
            );
            if index == selected {
                selected_line = lines.len();
                lines.push(Line::styled(
                    text,
                    Style::new().add_modifier(Modifier::REVERSED),
                ));
            } else {
                lines.push(Line::from(vec![
                    Span::raw(format!("  {}", pad(&row.keys, key_width))),
                    Span::raw(format!("  {}", row.label)),
                ]));
            }
            index += 1;
        }
    }
    if !notes.is_empty() {
        lines.push(Line::styled(" Keys", bold()));
        lines.extend(notes.iter().map(|note| Line::raw(format!("  {note}"))));
    }
    if lines.is_empty() {
        lines.push(Line::styled("  no key matches", dim()));
    }
    (lines, selected_line)
}

fn draw_description(frame: &mut Frame<'_>, area: Rect, state: &HelpState, text: &str) {
    let keys: &[(&str, &str)] = if state.typing {
        &[("⏎", "keep filter"), ("Esc", "clear filter")]
    } else {
        &[("/", "filter"), ("? q Esc", "close")]
    };
    let block = Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(dim())
        .title_top(Line::styled(" Description ", bold()).left_aligned())
        .title_bottom(Line::from(hints(keys)).right_aligned());
    let inner = block.inner(area);
    frame.render_widget(block, area);
    frame.render_widget(
        Paragraph::new(format!(" {text}")).wrap(Wrap { trim: true }),
        inner,
    );
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_space_typed_at_the_end_of_the_prompt_moves_the_caret() {
        use super::*;
        let mut form = NewAgent::new(FormKind::New, None);
        let shown = |form: &NewAgent| {
            let lines = task_lines(form, &Fields::of(form), "Claude", 40, 4);
            lines.last().expect("a row").to_string()
        };
        form.task = "can do for this".to_string();
        let before = shown(&form);
        form.task.push(' ');
        assert_eq!(shown(&form).len(), before.len() + 1);
    }

    #[test]
    fn the_peek_is_at_most_three_quarters_of_the_screen_tall_and_only_says_cropped_when_the_screen_crops()
     {
        use super::*;
        let screen = Rect::new(0, 0, 200, 60);
        let tall = PeekFrame::over(screen, (150, 57));
        assert_eq!(tall.area, Rect::new(24, 7, 152, 45));
        assert!(!tall.screen_crops);
        let short = PeekFrame::over(screen, (80, 20));
        assert_eq!(short.area, Rect::new(59, 19, 82, 22));
        assert!(!short.screen_crops);
        let huge = PeekFrame::over(screen, (220, 70));
        assert_eq!(huge.area, Rect::new(0, 7, 200, 45));
        assert!(huge.screen_crops);
    }

    #[test]
    fn the_spinner_turns_with_the_clock_it_is_given() {
        use std::time::{Duration, UNIX_EPOCH};

        use super::*;
        let at = |ms| UNIX_EPOCH + Duration::from_millis(ms);
        assert_eq!(spinner(at(0)), SPINNER[0]);
        assert_eq!(spinner(at(99)), SPINNER[0]);
        assert_eq!(spinner(at(100)), SPINNER[1]);
        assert_eq!(spinner(at(100 * SPINNER.len() as u64)), SPINNER[0]);
    }

    #[test]
    fn justify_cuts_a_right_side_wider_than_the_line_instead_of_overflowing() {
        use super::*;
        let line = justify(
            vec![Span::raw("Bash  cd")],
            vec![Span::raw("x".repeat(60))],
            20,
        );
        assert_eq!(line_width(&line.spans), 20);
        let roomy = justify(vec![Span::raw("ab")], vec![Span::raw("cd")], 10);
        assert_eq!(line_width(&roomy.spans), 10);
    }

    use super::*;

    fn removal_with_branches(world: &agent_core::testing::World, agent: &str) -> Proposal {
        use agent_core::model::Head;
        use agent_core::ports::BranchState;

        let at = world.agent(agent, agent_core::testing::Doing::Idle);
        let path = at.cwd().to_path_buf();
        let branch = |name: &str| name.parse().expect("a branch name");
        world.vcs.set_head(&path, Head::Branch(branch("fix")));
        world
            .vcs
            .set_created(&path, &[branch("first-try"), branch("fix")]);
        world.vcs.set_state(
            &branch("first-try"),
            BranchState::Unmerged {
                ahead: NonZeroUsize::new(2).expect("not zero"),
            },
        );
        world.vcs.dirty.lock().expect("lock").insert(path, 3);
        let name: SessionName = agent.parse().expect("a name");
        let target = agent_core::ops::removable(world.svc(), &name).expect("removable");
        Proposal::from(
            agent_core::ops::plan_removal(world.svc(), target)
                .expect("plans")
                .elsewhere()
                .expect("not own"),
        )
    }

    fn texts(lines: &[Line<'_>]) -> Vec<String> {
        lines.iter().map(ToString::to_string).collect()
    }

    #[test]
    fn the_removal_confirmation_lists_every_branch_it_deletes_with_what_each_loses() {
        let world = agent_core::testing::World::new();
        let card = confirm_card(
            &Confirm::Remove(removal_with_branches(&world, "payroll-fix")),
            SystemTime::UNIX_EPOCH,
        );
        assert_eq!(
            texts(&card.body),
            [
                "Deletes the session, the worktree and 2 branches:",
                "  first-try  2 unmerged commits",
                "  fix",
                "3 uncommitted files",
            ]
        );
        let loss = card.body[1].spans.last().expect("the loss");
        assert_eq!(loss.style.fg, error().fg);
    }

    #[test]
    fn the_marked_removal_confirmation_lists_each_agents_branches_with_what_each_loses() {
        let world = agent_core::testing::World::new();
        let bulk = crate::marks::Bulk {
            go: Several::of([
                removal_with_branches(&world, "payroll-fix"),
                removal_with_branches(&world, "auth-refresh"),
            ])
            .expect("two"),
            skipped: Vec::new(),
        };
        let card = confirm_card(
            &Confirm::MarkedRemovals(Box::new(bulk)),
            SystemTime::UNIX_EPOCH,
        );
        let body = texts(&card.body);
        for agent in ["payroll-fix", "auth-refresh"] {
            let at = body
                .iter()
                .position(|line| *line == format!("{agent}  worktree and 2 branches"))
                .expect("the agent's row");
            assert_eq!(
                body[at + 1..at + 4],
                [
                    "  first-try  2 unmerged commits",
                    "  fix",
                    "  3 uncommitted files"
                ]
            );
        }
    }

    #[test]
    fn times_read_in_the_largest_whole_unit() {
        let now = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000);
        let ago_secs = |secs| ago(now - std::time::Duration::from_secs(secs), now);
        assert_eq!(
            [
                ago_secs(38),
                ago_secs(240),
                ago_secs(7300),
                ago_secs(300_000)
            ],
            ["38s", "4m", "2h", "3d"]
        );
    }
}
