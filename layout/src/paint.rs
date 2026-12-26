// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Drawing the placed boxes on a sheet of character cells.

use crate::boxes::{Boxes, Kind, Node, draw_control};
use crate::snapshot::Snapshot;
use crate::text::{Content, Look, width};
use std::collections::{BTreeMap, HashMap};
use unicode_segmentation::UnicodeSegmentation;

/// Anything further to the right or below is not shown.
const MAX_COLUMN: i32 = 1000;
const MAX_ROW: i32 = 200_000;

/// Sides of a cell from which a line leaves its centre.
const UP: u8 = 1;
const RIGHT: u8 = 2;
const DOWN: u8 = 4;
const LEFT: u8 = 8;

const LINES: [char; 16] = [' ', '│', '─', '└', '│', '│', '┌', '├', '─', '┘', '─', '┴', '┐', '┤', '┬', '┼'];

#[derive(Default, Clone, Copy)]
struct Cell {
    /// Number of the word shown here, plus one, or 0.
    word: u32,
    line: u8,
}

/// A word, or part of one, to be shown.
struct Word {
    row: i32,
    column: i32,
    text: String,
    look: Look,
    source: usize,
}

#[derive(Clone, Copy)]
struct Area {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

impl Area {
    const ALL: Area = Area { left: 0, top: 0, right: MAX_COLUMN, bottom: MAX_ROW };

    fn and(self, other: Area) -> Area {
        Area {
            left: self.left.max(other.left),
            top: self.top.max(other.top),
            right: self.right.min(other.right),
            bottom: self.bottom.min(other.bottom),
        }
    }
}

#[derive(Default)]
struct Sheet {
    rows: BTreeMap<i32, Vec<Cell>>,
    words: Vec<Word>,
    /// Words for which there was no room.
    lost: Vec<String>,
}

impl Sheet {
    fn cell(&mut self, row: i32, column: i32) -> &mut Cell {
        let cells = self.rows.entry(row).or_default();
        if cells.len() <= column as usize {
            cells.resize(column as usize + 1, Cell::default());
        }
        &mut cells[column as usize]
    }

    fn is_free(&self, row: i32, from: i32, to: i32) -> bool {
        self.rows.get(&row).is_none_or(|cells| {
            let end = (to.max(0) as usize).min(cells.len());
            let start = (from.max(0) as usize).min(end);
            cells[start..end].iter().all(|c| c.word == 0)
        })
    }

    fn write(&mut self, row: i32, column: i32, text: &str, look: Look, source: usize, clip: Area) {
        let cells = width(text) as i32;
        if cells == 0 || row < clip.top || row >= clip.bottom || column < clip.left || column + cells > clip.right {
            return;
        }
        // Boxes may overlap because letters here are wider than the page expects.
        // Then move aside rather than hide something.
        let place = (column..(column + 60).min(clip.right - cells + 1)).find(|&c| {
            let before = if c > column { c - 1 } else { c };
            self.is_free(row, before, c + cells)
        });
        let Some(column) = place else {
            self.lost.push(text.to_string());
            return;
        };
        let id = self.words.len() as u32 + 1;
        for c in column..column + cells {
            *self.cell(row, c) = Cell { word: id, line: 0 };
        }
        self.words.push(Word { row, column, text: text.to_string(), look, source });
    }

    fn erase(&mut self, area: Area) {
        for (_, cells) in self.rows.range_mut(area.top..area.bottom.max(area.top)) {
            let end = (area.right.max(0) as usize).min(cells.len());
            let start = (area.left.max(0) as usize).min(end);
            cells[start..end].fill(Cell::default());
        }
    }

    /// Connect lines that meet, and cut what leads nowhere.
    fn join(&mut self) {
        let at = |rows: &BTreeMap<i32, Vec<Cell>>, row: i32, column: i32| {
            let cells = rows.get(&row)?;
            cells.get(usize::try_from(column).ok()?).map(|cell| cell.line).filter(|&line| line != 0)
        };
        let mut joined = Vec::new();
        for (&row, cells) in &self.rows {
            for (column, cell) in cells.iter().enumerate().filter(|(_, cell)| cell.line != 0) {
                let c = column as i32;
                let around = [(UP, DOWN, row - 1, c), (DOWN, UP, row + 1, c), (LEFT, RIGHT, row, c - 1), (RIGHT, LEFT, row, c + 1)];
                let sides = around
                    .into_iter()
                    .filter(|&(side, back, r, c)| at(&self.rows, r, c).is_some_and(|l| cell.line & side != 0 || l & back != 0))
                    .fold(0, |sum, (side, ..)| sum | side);
                if sides != 0 && sides != cell.line {
                    joined.push((row, column, sides));
                }
            }
        }
        for (row, column, sides) in joined {
            if let Some(cells) = self.rows.get_mut(&row) {
                cells[column].line = sides;
            }
        }
    }

    fn line(&mut self, row: i32, column: i32, sides: u8, clip: Area) {
        if row >= clip.top && row < clip.bottom && column >= clip.left && column < clip.right {
            let cell = self.cell(row, column);
            if cell.word == 0 {
                cell.line |= sides;
            }
        }
    }

    /// Draw the wanted sides (left, right, top, bottom) just inside `area`.
    fn frame(&mut self, area: Area, [left, right, top, bottom]: [bool; 4], clip: Area) {
        let (x0, y0) = (area.left, area.top);
        let (x1, y1) = (area.right.min(MAX_COLUMN) - 1, area.bottom.min(MAX_ROW) - 1);
        if x1 < x0 || y1 < y0 {
            return;
        }
        for (wanted, row) in [(top, y0), (bottom, y1)] {
            if wanted {
                for c in x0..=x1 {
                    let sides = if c > x0 || !left { LEFT } else { 0 } | if c < x1 || !right { RIGHT } else { 0 };
                    self.line(row, c, sides, clip);
                }
            }
        }
        for (wanted, column) in [(left, x0), (right, x1)] {
            if wanted {
                for r in y0..=y1 {
                    let sides = if r > y0 || !top { UP } else { 0 } | if r < y1 || !bottom { DOWN } else { 0 };
                    self.line(r, column, sides, clip);
                }
            }
        }
    }
}

struct Painter<'a> {
    page: &'a Snapshot,
    boxes: &'a Boxes,
    sheet: Sheet,
}

impl Painter<'_> {
    fn paint(&mut self, index: usize, x: i32, y: i32, clip: Area) {
        let node: &Node = &self.boxes.nodes[index];
        let layout = &node.layout;
        let (x, y) = (x + layout.location.x as i32, y + layout.location.y as i32);
        let area = Area {
            left: x,
            top: y,
            right: x.saturating_add(layout.size.width as i32),
            bottom: y.saturating_add(layout.size.height as i32),
        };
        match &node.kind {
            Kind::Text { pieces, lines, .. } => {
                for line in lines {
                    for fragment in &line.fragments {
                        let piece = &pieces[fragment.piece];
                        if let Content::Word { text, look } = &piece.content {
                            let part = fragment.range.clone().map_or(text.as_str(), |range| &text[range]);
                            let row = y + (line.y + line.height).round() as i32 - 1;
                            let column = x + line.x.round() as i32 + fragment.x as i32;
                            self.sheet.write(row, column, part, *look, piece.source, clip);
                        }
                    }
                }
            }
            Kind::Control { index, .. } => {
                if let Some(control) = self.page.links.get(*index) {
                    let cells = (area.right - area.left).clamp(3, MAX_COLUMN) as u16;
                    let (text, look) = draw_control(control, cells, node.look);
                    self.sheet.write(y, x, &text, look, node.source, clip);
                }
            }
            Kind::Container => {
                if node.opaque {
                    self.sheet.erase(area.and(clip));
                }
                self.sheet.frame(area, node.frame, clip);
                if let Some(marker) = &node.marker {
                    let inside = x + (layout.border.left + layout.padding.left) as i32;
                    let top = y + (layout.border.top + layout.padding.top) as i32;
                    self.sheet.write(top, inside - width(marker) as i32 - 1, marker, node.look, node.source, clip);
                }
            }
        }
        let clip = {
            let hidden = |overflow| overflow == taffy::Overflow::Clip;
            let mut inner = Area { left: i32::MIN, top: i32::MIN, right: i32::MAX, bottom: i32::MAX };
            if hidden(node.style.overflow.x) {
                (inner.left, inner.right) = (area.left, area.right);
            }
            if hidden(node.style.overflow.y) {
                (inner.top, inner.bottom) = (area.top, area.bottom);
            }
            clip.and(inner)
        };
        // Boxes out of the flow are painted by the box they are placed in, over its contents.
        let in_flow = node.children.iter().copied().filter(|&c| !self.boxes.nodes[c].style.position.is_out_of_flow());
        let mut children: Vec<usize> = in_flow.chain(node.hoisted.iter().map(|&id| usize::from(id))).collect();
        children.sort_by_key(|&c| self.boxes.nodes[c].layer);
        for child in children {
            self.paint(child, x, y, clip);
        }
    }
}

/// Text at a place: row, column, text, link or -1, and flags.
#[derive(serde::Serialize, Debug, PartialEq)]
pub struct Item(pub i32, pub i32, pub String, pub i64, pub u8);

#[derive(serde::Serialize)]
pub struct Page<'a> {
    /// The words, in document order.
    pub items: Vec<Item>,
    /// Pieces of frames: row, column, text.
    pub frames: Vec<(i32, i32, String)>,
    pub links: &'a [serde_json::Value],
    pub anchors: HashMap<&'a str, i64>,
    pub target: i64,
    pub token: &'a str,
    pub title: &'a str,
    pub url: &'a str,
    /// Words that could not be shown.  There should be none.
    pub lost: Vec<String>,
}

fn flags(look: Look) -> u8 {
    let bit = |on: bool, value: u8| if on { value } else { 0 };
    bit(look.bold, 1) | bit(look.heading, 2) | bit(look.field, 8) | bit(look.dim, 16) | bit(look.button, 32)
}

pub fn paint<'a>(page: &'a Snapshot, boxes: &Boxes) -> Page<'a> {
    let mut painter = Painter { page, boxes, sheet: Sheet::default() };
    painter.paint(boxes.root, 0, 0, Area::ALL);
    let mut sheet = painter.sheet;
    sheet.join();

    // Leave out rows without words that only repeat the row above.
    let mut rows: BTreeMap<i32, i32> = BTreeMap::new();
    let mut frames = Vec::new();
    let (mut next, mut last_row) = (0, -1);
    let mut above: Option<Vec<u8>> = Some(Vec::new());
    for (&row, cells) in &sheet.rows {
        if cells.iter().all(|c| c.word == 0 && c.line == 0) {
            continue;
        }
        if row > last_row + 1 && above.as_ref().is_none_or(|lines| !lines.is_empty()) {
            // Rows that nothing was drawn on.
            next += 1;
            above = Some(Vec::new());
        }
        last_row = row;
        let mut lines: Vec<u8> = cells.iter().map(|c| c.line).collect();
        while lines.last() == Some(&0) {
            lines.pop();
        }
        let wordless = cells.iter().all(|c| c.word == 0);
        if wordless && above.as_ref() == Some(&lines) {
            continue;
        }
        let mut start = 0;
        while start < lines.len() {
            let end = (start..lines.len()).find(|&i| lines[i] == 0).unwrap_or(lines.len());
            if end > start {
                let text = lines[start..end].iter().map(|&sides| LINES[sides as usize & 15]).collect();
                frames.push((next, start as i32, text));
            }
            start = end + 1;
        }
        rows.insert(row, next);
        above = wordless.then_some(lines);
        next += 1;
    }

    // Keep what later boxes did not cover, in document order.
    let mut order: Vec<usize> = (0..sheet.words.len()).collect();
    order.sort_by_key(|&i| sheet.words[i].source);
    let mut items = Vec::new();
    let mut sources = Vec::new();
    for i in order {
        let word = &sheet.words[i];
        let (Some(&row), Some(cells)) = (rows.get(&word.row), sheet.rows.get(&word.row)) else { continue };
        let mut column = word.column;
        let mut part = (column, String::new());
        let mut keep = |part: &mut (i32, String), at: i32| {
            let (from, text) = std::mem::replace(part, (at, String::new()));
            if !text.is_empty() {
                items.push(Item(row, from, text, word.look.link.map_or(-1, |l| l as i64), flags(word.look)));
                sources.push(word.source);
            }
        };
        for g in word.text.graphemes(true) {
            let end = column + width(g) as i32;
            if (column..end).all(|c| cells.get(c as usize).is_some_and(|cell| cell.word == i as u32 + 1)) {
                part.1.push_str(g);
            } else {
                keep(&mut part, end);
            }
            column = end;
        }
        keep(&mut part, column);
    }
    // The first item at or after a node.
    let locate = |node: i64| match usize::try_from(node) {
        Ok(node) => match sources.partition_point(|&s| s < node) {
            i if i < items.len() => i as i64,
            _ => -1,
        },
        Err(_) => -1,
    };
    Page {
        frames,
        links: &page.links,
        anchors: page.anchors.iter().map(|(url, &node)| (url.as_str(), locate(node))).collect(),
        target: locate(page.target),
        token: &page.token,
        title: &page.title,
        url: &page.url,
        lost: sheet.lost,
        items,
    }
}
