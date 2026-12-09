mod clipboard;
mod commands;
mod escapes;
mod handoff;
mod hosted;
mod input;
mod kitty;
mod pty;
mod vt;

pub use clipboard::{CLIPBOARD_LIMIT, CLIPBOARD_SELECTIONS, ClipboardWrite, Selections};
pub use commands::{
    CommandsShown, Remainder, ShownCommand, ShownName, command_lines, printable_id,
    skipped_because, truncate_end,
};
pub use escapes::{Lines, output_lines, printable, strip_escapes};
pub use handoff::{Ended, hand_over};
pub use hosted::{Hosted, HostedChild, HostedCommand, HostedExit, HostedPty, spawn_hosted};
pub use input::{CellPos, encode_key, encode_mouse};
pub use kitty::KittyFlags;
pub use pty::{Closed, Liveness, Pumped, Terminal};
pub use vt::Vt100;

use std::num::NonZeroU16;

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

pub use agent_core::size::TermSize;

pub fn area_size(area: Rect) -> Option<TermSize> {
    Some(TermSize {
        rows: NonZeroU16::new(area.height)?,
        cols: NonZeroU16::new(area.width)?,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum MouseReporting {
    #[default]
    Off,
    /// The program asked for mouse events in SGR encoding.
    Sgr,
}

/// The terminal modes that change how input must be encoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Modes {
    pub application_cursor: bool,
    pub bracketed_paste: bool,
    pub mouse: MouseReporting,
    pub cursor_visible: bool,
    pub screen: Screen,
    /// The kitty keyboard flags the program last asked for, 0 when none.
    pub keyboard_flags: u32,
}

/// Which of a terminal's two screens a program is drawing on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Screen {
    #[default]
    Main,
    Alternate,
}

/// Parses program output into a screen. Implementations need not be `Send`:
/// a [`Terminal`] feeds its emulator on the thread that owns it.
pub trait Emulator {
    fn feed(&mut self, bytes: &[u8]);
    fn resize(&mut self, size: TermSize);
    fn modes(&self) -> Modes;
    fn render(&self, area: Rect, buf: &mut Buffer, show_cursor: bool);
}

impl<E: Emulator + ?Sized> Emulator for Box<E> {
    fn feed(&mut self, bytes: &[u8]) {
        (**self).feed(bytes);
    }

    fn resize(&mut self, size: TermSize) {
        (**self).resize(size);
    }

    fn modes(&self) -> Modes {
        (**self).modes()
    }

    fn render(&self, area: Rect, buf: &mut Buffer, show_cursor: bool) {
        (**self).render(area, buf, show_cursor);
    }
}

/// Builds an emulator for a new terminal. Lets the TUI swap emulators.
pub type EmulatorFactory = fn(TermSize) -> Box<dyn Emulator>;

pub fn vt100(size: TermSize) -> Box<dyn Emulator> {
    Box::new(Vt100::new(size))
}
