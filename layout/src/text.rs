// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Inline content: collecting words, and breaking them into lines.

use taffy::ContentSlot;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

/// Labels and long words are cut when a box has to be narrower than this, in cells.
pub const LONGEST_UNBROKEN: u16 = 30;
/// The same for a table that does not fit otherwise.
pub const LEAST_UNBROKEN: u16 = 8;

pub fn width(text: &str) -> u16 {
    text.width().min(u16::MAX as usize) as u16
}

/// How a word looks, and what activating it does.
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct Look {
    /// Index in `Snapshot::links`.
    pub link: Option<usize>,
    pub bold: bool,
    pub heading: bool,
    pub field: bool,
    pub dim: bool,
    pub button: bool,
    /// Takes room without being shown.
    pub hidden: bool,
}

/// The value of the CSS property `white-space`.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum WhiteSpace {
    Normal,
    NoWrap,
    Pre,
    PreWrap,
    PreLine,
    /// The label of a button.  Not a CSS value.
    Label,
}

impl WhiteSpace {
    pub fn parse(css: &str) -> Self {
        match css {
            "nowrap" => Self::NoWrap,
            "pre" => Self::Pre,
            "pre-wrap" | "break-spaces" => Self::PreWrap,
            "pre-line" => Self::PreLine,
            _ => Self::Normal,
        }
    }
}

#[derive(Debug, Clone)]
pub enum Content {
    Word { text: String, look: Look },
    /// A box in the line, such as an inline block: its index among the line's boxes.
    Box(usize),
    /// A forced line break.
    Break,
}

#[derive(Debug, Clone)]
pub struct Piece {
    pub content: Content,
    pub width: u16,
    /// Cells of white space before it.
    pub space: u16,
    /// Whether a line may end before it.
    pub breakable: bool,
    /// Whether the white space stays at the start of a line.
    pub keep_space: bool,
    /// Whether a line may end before it if there is no room otherwise.  Pages count on
    /// letters narrower than ours, so text that should not wrap sometimes has to.
    pub yields: bool,
    /// Index of the snapshot node it comes from.
    pub source: usize,
}

/// Collects the inline content of a block, collapsing white space.
#[derive(Default)]
pub struct Collector {
    pub pieces: Vec<Piece>,
    space: u16,
    breakable: bool,
    keep: bool,
    yields: bool,
}

impl Collector {
    fn push(&mut self, content: Content, width: u16, source: usize) {
        self.pieces.push(Piece {
            content,
            width,
            space: std::mem::take(&mut self.space),
            breakable: std::mem::take(&mut self.breakable),
            keep_space: std::mem::take(&mut self.keep),
            yields: std::mem::take(&mut self.yields),
            source,
        });
    }

    /// Margin or padding of an inline element.
    pub fn space(&mut self, cells: u16) {
        self.space = self.space.max(cells);
    }

    pub fn word(&mut self, text: String, look: Look, source: usize) {
        let w = width(&text);
        self.push(Content::Word { text, look }, w, source);
    }

    pub fn line_break(&mut self, source: usize) {
        self.push(Content::Break, 0, source);
    }

    /// Add the box with this index.  A line may break on either side of it.
    pub fn inline_box(&mut self, index: usize, source: usize) {
        self.breakable = true;
        self.push(Content::Box(index), 0, source);
        self.breakable = true;
    }

    pub fn text(&mut self, text: &str, look: Look, mode: WhiteSpace, source: usize) {
        use WhiteSpace::*;
        let wraps = !matches!(mode, NoWrap | Pre | Label);
        let keeps_lines = matches!(mode, Pre | PreWrap | PreLine);
        let keeps_spaces = matches!(mode, Pre | PreWrap);
        let mut word = String::new();
        // Column within preserved text, for tabs.
        let mut column = 0u16;
        for g in text.graphemes(true) {
            let first = g.chars().next().unwrap_or(' ');
            match first {
                '\n' | '\r' if keeps_lines => {
                    self.flush(&mut word, look, source);
                    self.line_break(source);
                    column = 0;
                }
                ' ' | '\t' | '\n' | '\r' | '\u{c}' => {
                    self.flush(&mut word, look, source);
                    self.breakable |= wraps;
                    self.yields |= mode == NoWrap;
                    if keeps_spaces {
                        let n = if first == '\t' { 8 - column % 8 } else { 1 };
                        self.space = self.space.saturating_add(n);
                        self.keep = true;
                        column = column.saturating_add(n);
                    } else {
                        self.space(1);
                    }
                }
                '\u{a0}' | '\u{202f}' | '\u{2007}' => {
                    self.flush(&mut word, look, source);
                    self.space = self.space.saturating_add(1);
                }
                '\u{200b}' => {
                    self.flush(&mut word, look, source);
                    self.breakable |= wraps;
                }
                // Controls, soft hyphens, joiners, and marks that change the direction of
                // text, which could make an address look like another.
                c if c.is_control()
                    || matches!(c, '\u{ad}' | '\u{200c}'..='\u{200f}' | '\u{202a}'..='\u{202e}'
                                 | '\u{2060}'..='\u{206f}' | '\u{feff}') => {}
                _ => {
                    let w = width(g);
                    column = column.saturating_add(w);
                    if w > 1 {
                        // East Asian text can break between any two characters.
                        self.flush(&mut word, look, source);
                        self.breakable |= wraps;
                        self.word(g.to_string(), look, source);
                        self.breakable |= wraps;
                    } else {
                        word.push_str(g);
                    }
                }
            }
        }
        self.flush(&mut word, look, source);
    }

    fn flush(&mut self, word: &mut String, look: Look, source: usize) {
        if !word.is_empty() {
            self.word(std::mem::take(word), look, source);
        }
    }
}

/// Part of a line: `piece`, or the bytes `range` of its text, at column `x`.
#[derive(Debug, Clone)]
pub struct Fragment {
    pub piece: usize,
    pub x: u16,
    pub width: u16,
    pub range: Option<std::ops::Range<usize>>,
}

#[derive(Debug, Clone, Default)]
pub struct TextLine {
    /// Position of the space available to the line, and its width.
    pub x: f32,
    pub y: f32,
    pub available: f32,
    pub width: u16,
    pub height: f32,
    pub fragments: Vec<Fragment>,
}

/// Runs of pieces between which a line cannot end.
fn units(pieces: &[Piece]) -> impl Iterator<Item = std::ops::Range<usize>> + '_ {
    let mut start = 0;
    std::iter::from_fn(move || {
        if start >= pieces.len() {
            return None;
        }
        let forced = |p: &Piece| matches!(p.content, Content::Break);
        let end = (start + 1..pieces.len())
            .find(|&i| pieces[i].breakable || forced(&pieces[i]) || forced(&pieces[i - 1]))
            .unwrap_or(pieces.len());
        Some(std::mem::replace(&mut start, end)..end)
    })
}

fn span(pieces: &[Piece]) -> u16 {
    pieces.iter().enumerate().fold(0u16, |sum, (i, p)| {
        sum.saturating_add(p.width).saturating_add(if i > 0 || p.keep_space { p.space } else { 0 })
    })
}

/// The narrowest width at which nothing has to be cut but what is longer than `longest`.
pub fn min_content(pieces: &[Piece], longest: u16) -> u16 {
    units(pieces)
        .map(|unit| {
            let unit = &pieces[unit];
            match span(unit) {
                w if w <= longest && !unit[1..].iter().any(|p| p.yields) => w,
                _ => unit
                    .iter()
                    .map(|p| if matches!(p.content, Content::Word { .. }) { p.width.min(longest) } else { p.width })
                    .max()
                    .unwrap_or(0),
            }
        })
        .max()
        .unwrap_or(0)
}

/// Break `pieces` into lines.  `heights` gives the height of each inline box, and `slot`
/// the space for a line of some height at some position, perhaps after a given segment.
pub fn break_lines(
    pieces: &[Piece],
    heights: &[f32],
    mut slot: impl FnMut(f32, f32, Option<usize>) -> ContentSlot,
) -> Vec<TextLine> {
    let mut lines: Vec<TextLine> = Vec::new();
    let mut here = slot(0.0, 1.0, None);
    let mut line = TextLine::default();
    let mut end_line = |line: &mut TextLine, here: &mut ContentSlot| {
        let mut done = std::mem::take(line);
        (done.x, done.y, done.available) = (here.x, here.y, here.width);
        done.height = done
            .fragments
            .iter()
            .filter_map(|f| if let Content::Box(i) = pieces[f.piece].content { heights.get(i).copied() } else { None })
            .fold(1.0, f32::max);
        let next = done.y + done.height;
        lines.push(done);
        *here = slot(next, 1.0, None);
        here.segment_id
    };
    // Room in a slot, forgiving rounding errors.
    let room = |s: &ContentSlot| (s.width + 0.01).floor().clamp(1.0, 10_000.0) as u16;

    for unit in units(pieces) {
        let first = &pieces[unit.start];
        if matches!(first.content, Content::Break) {
            end_line(&mut line, &mut here);
            continue;
        }
        let needed = span(&pieces[unit.clone()]);
        let gap = |line: &TextLine, p: &Piece| if line.fragments.is_empty() && !p.keep_space { 0 } else { p.space };
        let extra = if first.keep_space { 0 } else { gap(&line, first) };
        if !line.fragments.is_empty() && line.width.saturating_add(extra).saturating_add(needed) > room(&here) {
            end_line(&mut line, &mut here);
        }
        for (n, piece) in pieces[unit.clone()].iter().enumerate() {
            let index = unit.start + n;
            let mut x = line.width.saturating_add(gap(&line, piece));
            if x.saturating_add(piece.width) > room(&here) && !line.fragments.is_empty() {
                end_line(&mut line, &mut here);
                x = gap(&line, piece);
            }
            let Content::Word { text, .. } = &piece.content else {
                line.fragments.push(Fragment { piece: index, x, width: piece.width, range: None });
                line.width = x.saturating_add(piece.width);
                continue;
            };
            if x.saturating_add(piece.width) <= room(&here) {
                line.fragments.push(Fragment { piece: index, x, width: piece.width, range: None });
                line.width = x.saturating_add(piece.width);
                continue;
            }
            // Longer than a whole line: cut it.
            let mut x = x.min(room(&here) - 1);
            let (mut start, mut taken) = (0, 0u16);
            for (at, g) in text.grapheme_indices(true) {
                let w = width(g);
                if taken > 0 && x + taken + w > room(&here) {
                    line.fragments.push(Fragment { piece: index, x, width: taken, range: Some(start..at) });
                    line.width = x + taken;
                    end_line(&mut line, &mut here);
                    (start, taken, x) = (at, 0, 0);
                }
                taken += w;
            }
            line.fragments.push(Fragment { piece: index, x, width: taken, range: Some(start..text.len()) });
            line.width = x + taken;
        }
    }
    if !line.fragments.is_empty() {
        end_line(&mut line, &mut here);
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect(text: &str, mode: WhiteSpace) -> Vec<Piece> {
        let mut c = Collector::default();
        c.text(text, Look::default(), mode, 0);
        c.pieces
    }

    fn lines(text: &str, mode: WhiteSpace, width: f32) -> Vec<String> {
        let pieces = collect(text, mode);
        break_lines(&pieces, &[], |y, _, _| ContentSlot { y, width, height: f32::INFINITY, ..Default::default() })
            .iter()
            .map(|line| {
                let mut out = String::new();
                for f in &line.fragments {
                    let Content::Word { text, .. } = &pieces[f.piece].content else { continue };
                    out += &" ".repeat(f.x as usize - super::width(&out) as usize);
                    out += &text[f.range.clone().unwrap_or(0..text.len())];
                }
                out
            })
            .collect()
    }

    #[test]
    fn wraps_and_collapses() {
        assert_eq!(lines("  one\n two   three ", WhiteSpace::Normal, 8.0), ["one two", "three"]);
        assert_eq!(lines("a\u{a0}b c", WhiteSpace::Normal, 4.0), ["a b", "c"]);
    }

    #[test]
    fn cuts_what_cannot_fit() {
        assert_eq!(lines("ab abcdefgh", WhiteSpace::Normal, 5.0), ["ab", "abcde", "fgh"]);
        assert_eq!(lines("abc", WhiteSpace::Normal, 0.0), ["a", "b", "c"]);
    }

    #[test]
    fn wide_characters() {
        assert_eq!(lines("日本語テ", WhiteSpace::Normal, 5.0), ["日本", "語テ"]);
        assert_eq!(min_content(&collect("日本語", WhiteSpace::Normal), LONGEST_UNBROKEN), 2);
    }

    #[test]
    fn preformatted() {
        assert_eq!(lines("  if x:\n\n\ty = 1", WhiteSpace::Pre, 40.0), ["  if x:", "", "        y = 1"]);
        assert_eq!(lines("a  b\nc", WhiteSpace::PreLine, 40.0), ["a b", "c"]);
    }

    #[test]
    fn no_wrap_unless_there_is_no_room() {
        assert_eq!(lines("one two", WhiteSpace::NoWrap, 5.0), ["one", "two"]);
        assert_eq!(min_content(&collect("one two", WhiteSpace::NoWrap), LONGEST_UNBROKEN), 3);
        assert_eq!(min_content(&collect("one two", WhiteSpace::Label), LONGEST_UNBROKEN), 7);
        assert_eq!(min_content(&collect("one considerable", WhiteSpace::Normal), LEAST_UNBROKEN), 8);
        assert_eq!(min_content(&collect(&"word ".repeat(20), WhiteSpace::Label), LONGEST_UNBROKEN), 4);
    }

    #[test]
    fn drops_invisible_and_reordering_characters() {
        assert_eq!(lines("a\u{202e}b\u{ad}c\u{7}", WhiteSpace::Normal, 9.0), ["abc"]);
    }
}
