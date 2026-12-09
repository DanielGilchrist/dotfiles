/// The selections a program may set, as xterm names them: the clipboard,
/// the primary selection, the secondary selection, the default and the cut
/// buffers. The session host forwards a write to these and nothing else.
pub const CLIPBOARD_SELECTIONS: &[u8] = b"cpqs01234567";
/// The longest `OSC 52` string kept, so a program can't make a reader hold
/// more than this while it waits for the terminator.
pub const CLIPBOARD_LIMIT: usize = 256 * 1024;

const PREFIX: &[u8] = b"52;";
const BEL: u8 = 0x07;
const ESC: u8 = 0x1b;
const CAN: u8 = 0x18;
const SUB: u8 = 0x1a;

/// The selections an `OSC 52` write names, each one of
/// [`CLIPBOARD_SELECTIONS`]. Empty is xterm's default selection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selections(String);

impl Selections {
    pub fn clipboard() -> Self {
        Self("c".to_owned())
    }

    fn parse(raw: &[u8]) -> Option<Self> {
        raw.iter()
            .all(|byte| CLIPBOARD_SELECTIONS.contains(byte))
            .then(|| Self(raw.iter().copied().map(char::from).collect()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A program asked its terminal to set the clipboard to `text`. Only a write
/// of text is one: a read (`?`) would have the terminal answer with the
/// clipboard as if the user had typed it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClipboardWrite {
    selections: Selections,
    text: String,
}

impl ClipboardWrite {
    pub fn new(selections: Selections, text: String) -> Self {
        Self { selections, text }
    }

    pub fn selections(&self) -> &Selections {
        &self.selections
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    /// `Pc ; Pd` after `OSC 52 ;`, as the session host admits it: known
    /// selections and non-empty base64 that decodes to UTF-8.
    fn parse(body: &[u8]) -> Option<Self> {
        let split = body.iter().position(|&byte| byte == b';')?;
        let (selections, data) = (&body[..split], &body[split + 1..]);
        let selections = Selections::parse(selections)?;
        if data.is_empty() {
            return None;
        }
        let text = String::from_utf8(decode_base64(data)?).ok()?;
        Some(Self { selections, text })
    }
}

fn sextet(byte: u8) -> Option<u32> {
    let value = match byte {
        b'A'..=b'Z' => byte - b'A',
        b'a'..=b'z' => byte - b'a' + 26,
        b'0'..=b'9' => byte - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => return None,
    };
    Some(u32::from(value))
}

/// Standard base64, padded or not. `None` for anything else, `?` included.
fn decode_base64(data: &[u8]) -> Option<Vec<u8>> {
    let unpadded = data.strip_suffix(b"==").or_else(|| data.strip_suffix(b"="));
    let digits = unpadded.unwrap_or(data);
    if (unpadded.is_some() && !data.len().is_multiple_of(4)) || digits.len() % 4 == 1 {
        return None;
    }
    let mut out = Vec::with_capacity(digits.len() / 4 * 3 + 2);
    for group in digits.chunks(4) {
        let mut bits = 0u32;
        for (i, &byte) in group.iter().enumerate() {
            bits |= sextet(byte)? << (18 - 6 * i);
        }
        let [_, first, second, third] = bits.to_be_bytes();
        out.extend_from_slice(&[first, second, third][..group.len() - 1]);
    }
    Some(out)
}

#[derive(Debug, Default)]
enum Scan {
    #[default]
    Ground,
    Escape,
    /// Inside an OSC whose start still matches `52;`.
    Number(usize),
    Collecting(Vec<u8>),
    CollectingEscape(Vec<u8>),
    /// Inside a string that isn't a clipboard write, or is too long to be
    /// kept, up to its terminator.
    Skipping,
    SkippingEscape,
}

/// Finds the `OSC 52` clipboard writes in a program's output, wherever the
/// reads split them. Ends with BEL or ST, and CAN or SUB cancel, as a
/// terminal reads them.
#[derive(Debug, Default)]
pub(crate) struct ClipboardScanner {
    scan: Scan,
}

impl ClipboardScanner {
    pub(crate) fn feed(&mut self, bytes: &[u8], found: &mut Vec<ClipboardWrite>) {
        for &byte in bytes {
            if let Some(write) = self.byte(byte) {
                found.push(write);
            }
        }
    }

    fn byte(&mut self, byte: u8) -> Option<ClipboardWrite> {
        let (next, write) = match (std::mem::take(&mut self.scan), byte) {
            (Scan::Escape | Scan::CollectingEscape(_) | Scan::SkippingEscape, b']') => {
                (Scan::Number(0), None)
            }
            (Scan::CollectingEscape(body), b'\\') | (Scan::Collecting(body), BEL) => {
                (Scan::Ground, ClipboardWrite::parse(&body))
            }
            (scan, ESC) => (Self::escaped(scan), None),
            (Scan::Number(_) | Scan::Collecting(_) | Scan::Skipping, BEL | CAN | SUB)
            | (Scan::Ground | Scan::Escape | Scan::CollectingEscape(_) | Scan::SkippingEscape, _) => {
                (Scan::Ground, None)
            }
            (Scan::Number(matched), byte) if PREFIX[matched] == byte => {
                if matched + 1 == PREFIX.len() {
                    (Scan::Collecting(Vec::new()), None)
                } else {
                    (Scan::Number(matched + 1), None)
                }
            }
            (Scan::Number(_) | Scan::Skipping, _) => (Scan::Skipping, None),
            (Scan::Collecting(mut body), byte) => {
                if body.len() < CLIPBOARD_LIMIT {
                    body.push(byte);
                    (Scan::Collecting(body), None)
                } else {
                    (Scan::Skipping, None)
                }
            }
        };
        self.scan = next;
        write
    }

    fn escaped(scan: Scan) -> Scan {
        match scan {
            Scan::Collecting(body) => Scan::CollectingEscape(body),
            Scan::Number(_) | Scan::Skipping => Scan::SkippingEscape,
            Scan::Ground | Scan::Escape | Scan::CollectingEscape(_) | Scan::SkippingEscape => {
                Scan::Escape
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan(chunks: &[&[u8]]) -> Vec<ClipboardWrite> {
        let mut scanner = ClipboardScanner::default();
        let mut found = Vec::new();
        for chunk in chunks {
            scanner.feed(chunk, &mut found);
        }
        found
    }

    fn write(selections: &str, text: &str) -> ClipboardWrite {
        ClipboardWrite {
            selections: Selections(selections.to_owned()),
            text: text.to_owned(),
        }
    }

    #[test]
    fn a_write_ended_by_bel_or_st_is_found_with_its_text_decoded() {
        assert_eq!(
            scan(&[b"before\x1b]52;c;aGVsbG8=\x07after"]),
            [write("c", "hello")]
        );
        assert_eq!(scan(&[b"\x1b]52;pc;aGk=\x1b\\"]), [write("pc", "hi")]);
        assert_eq!(scan(&[b"\x1b]52;;aGk\x07"]), [write("", "hi")]);
    }

    #[test]
    fn a_read_is_not_a_write() {
        assert_eq!(scan(&[b"\x1b]52;c;?\x07", b"\x1b]52;c;?\x1b\\"]), []);
    }

    #[test]
    fn a_write_split_across_reads_is_still_found() {
        let whole = b"x\x1b]52;c;aGVsbG8gd29ybGQ=\x1b\\y";
        for at in 1..whole.len() {
            let (head, tail) = whole.split_at(at);
            assert_eq!(
                scan(&[head, tail]),
                [write("c", "hello world")],
                "split at {at}"
            );
        }
        let singly: Vec<&[u8]> = whole.chunks(1).collect();
        assert_eq!(scan(&singly), [write("c", "hello world")]);
    }

    #[test]
    fn malformed_or_unknown_writes_and_other_strings_are_ignored() {
        for output in [
            &b"\x1b]52;x;aGk=\x07"[..],
            b"\x1b]52;c;\x07",
            b"\x1b]52;c;a!b=\x07",
            b"\x1b]52;c;a\x07",
            b"\x1b]52c;aGk=\x07",
            b"\x1b]520;c;aGk=\x07",
            b"\x1b]2;52;c;aGk=\x07",
            b"\x1b]52;c;/w==\x07",
            b"\x1b]52;c;aG\x18k=\x07",
        ] {
            assert_eq!(scan(&[output]), [], "{output:?}");
        }
    }

    #[test]
    fn an_escape_inside_a_write_drops_it_and_starts_what_follows() {
        assert_eq!(
            scan(&[b"\x1b]52;c;aGk=\x1b[0m\x1b]52;c;aGk=\x07"]),
            [write("c", "hi")]
        );
        assert_eq!(
            scan(&[b"\x1b]2;title\x1b]52;c;aGk=\x07"]),
            [write("c", "hi")]
        );
    }

    #[test]
    fn a_write_longer_than_the_limit_is_skipped_to_its_end() {
        let mut long = b"\x1b]52;c;".to_vec();
        long.extend(std::iter::repeat_n(b'A', CLIPBOARD_LIMIT));
        long.extend_from_slice(b"\x07\x1b]52;c;aGk=\x07");
        assert_eq!(scan(&[&long]), [write("c", "hi")]);
    }
}
