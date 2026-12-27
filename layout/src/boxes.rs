// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! From the elements of a page to the boxes that are laid out.

use crate::css::{self, Axis, Expressions, Rgb};
use crate::snapshot::{Css, Node as Source, Snapshot, Traits};
use crate::text::{Collector, Look, Piece, TextLine, WhiteSpace, width};
use serde_json::Value;
use taffy::prelude::*;
use taffy::style::{Float, Overflow, Position};
use taffy::{Cache, Layout, NodeId};

/// Elements nested deeper than this are treated as if they were not nested.
const MAX_DEPTH: usize = 400;
/// Frames around less text than this cost more room than they are worth.
const SHORT_TEXT: usize = 20;

/// Which boxes get a frame.
#[derive(Clone, Copy, PartialEq, Default, serde::Deserialize, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Frames {
    /// Those that the page gives a border.
    #[default]
    Page,
    /// Every box with more than one thing in it, to see how a page is built.
    All,
    None,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum TextAlign {
    Start,
    Center,
    End,
}

pub enum Kind {
    /// A block, flex or grid container.
    Container,
    /// Lines of words and inline boxes; the latter are the children.
    Text { pieces: Vec<Piece>, align: TextAlign, lines: Vec<TextLine> },
    /// A form control, drawn as wide as it is laid out.
    Control { index: usize, natural: u16 },
}

pub struct Node {
    pub kind: Kind,
    pub style: Style,
    pub children: Vec<usize>,
    /// Which sides have a line, in the order left, right, top, bottom.
    pub frame: [bool; 4],
    /// Whether it would hide what is behind it; see `Boxes::uncover`.
    pub opaque: bool,
    pub layer: i32,
    /// The width and greatest width that it had before `Boxes::widen` made it wider.
    pub planned: Option<(Dimension, LengthPercentageAuto)>,
    /// Turned upside down; see `Boxes::flip`.
    pub flipped: bool,
    /// Whether the contents, on one line, are the least and the greatest width.
    pub by_contents: [bool; 2],
    pub marker: Option<String>,
    pub look: Look,
    /// Index of the snapshot node it comes from.
    pub source: usize,
    pub cache: Cache,
    /// For a table: its least width for each limit tried for the length of words.
    pub least: Vec<(u16, f32)>,
    /// For a table: the limit that the caches of its contents are for.
    pub cached_for: Option<u16>,
    pub unrounded: Layout,
    pub layout: Layout,
    pub hoisted: Vec<NodeId>,
}

impl Node {
    fn new(kind: Kind, style: Style, source: usize) -> Self {
        Node {
            kind,
            style,
            children: Vec::new(),
            frame: [false; 4],
            opaque: false,
            layer: 0,
            planned: None,
            flipped: false,
            by_contents: [false; 2],
            marker: None,
            look: Look::default(),
            source,
            cache: Cache::new(),
            least: Vec::new(),
            cached_for: None,
            unrounded: Layout::with_order(0),
            layout: Layout::with_order(0),
            hoisted: Vec::new(),
        }
    }

    /// Forget its measurements, as after a change of its style or contents.
    pub fn forget(&mut self) {
        self.cache.clear();
        self.least.clear();
        self.cached_for = None;
    }
}

pub struct Boxes {
    pub nodes: Vec<Node>,
    pub root: usize,
    /// While a table is laid out: words longer than this may be cut to make it narrower.
    pub longest: Option<u16>,
    pub expressions: Expressions,
}

/// What an element passes on to its contents.
#[derive(Clone, Copy)]
struct Context {
    look: Look,
    white_space: WhiteSpace,
    align: TextAlign,
    behind: Rgb,
    /// Main axis of the enclosing flex container.
    main_axis: Axis,
    depth: usize,
}

struct Builder<'a> {
    page: &'a Snapshot,
    frames: Frames,
    /// Children of each snapshot node.
    contents: Vec<Vec<usize>>,
    /// Number of characters inside each snapshot node.
    lengths: Vec<usize>,
    /// Whether a snapshot node contains anything laid out as a block.
    has_blocks: Vec<bool>,
    nodes: Vec<Node>,
    expressions: Expressions,
    /// Boxes fixed to the window, shown before or after the page.
    before: Vec<usize>,
    after: Vec<usize>,
}

/// The words being collected for a container, with the inline boxes among them.
#[derive(Default)]
struct Run {
    words: Collector,
    boxes: Vec<usize>,
}

fn default_css() -> &'static Css {
    static EMPTY: std::sync::OnceLock<Css> = std::sync::OnceLock::new();
    EMPTY.get_or_init(Css::default)
}

pub fn build(page: &Snapshot, frames: Frames) -> Boxes {
    let n = page.nodes.len();
    let mut contents = vec![Vec::new(); n];
    let (mut lengths, mut has_blocks) = (vec![0; n], vec![false; n]);
    for (i, node) in page.nodes.iter().enumerate() {
        // A parent always comes first, so there can be no cycles.
        if let Ok(parent) = usize::try_from(node.parent())
            && parent < i
        {
            contents[parent].push(i);
        }
    }
    for i in (0..n).rev() {
        let block = match &page.nodes[i] {
            Source::Text(parent, text) => {
                let holder = usize::try_from(*parent).ok().and_then(|p| page.nodes.get(p));
                if !matches!(holder, Some(Source::Element(_, _, traits)) if traits.hidden) {
                    lengths[i] += text.trim().chars().count();
                }
                false
            }
            Source::Element(_, style, traits) => {
                if let Some(label) = &traits.label {
                    lengths[i] += label.chars().count();
                }
                let display = page.styles.get(*style).map_or("", |s| s.get("display"));
                !display.starts_with("inline") && display != "contents"
            }
        };
        if let Ok(parent) = usize::try_from(page.nodes[i].parent())
            && parent < i
        {
            lengths[parent] += lengths[i];
            has_blocks[parent] |= block || has_blocks[i];
        }
    }
    let mut builder = Builder {
        page,
        frames,
        contents,
        lengths,
        has_blocks,
        nodes: Vec::new(),
        expressions: Expressions::default(),
        before: Vec::new(),
        after: Vec::new(),
    };
    let context = Context {
        look: Look::default(),
        white_space: WhiteSpace::Normal,
        align: TextAlign::Start,
        behind: [255.0; 3],
        main_axis: Axis::X,
        depth: 0,
    };
    let body = if n > 0 { builder.element(0, context) } else { None };
    let root = builder.push(Node::new(Kind::Container, Style { display: Display::Block, ..Style::default() }, 0));
    let mut children = std::mem::take(&mut builder.before);
    children.extend(body);
    children.append(&mut builder.after);
    builder.nodes[root].children = children;
    Boxes { nodes: builder.nodes, root, longest: None, expressions: builder.expressions }
}

impl Builder<'_> {
    fn push(&mut self, node: Node) -> usize {
        self.nodes.push(node);
        self.nodes.len() - 1
    }

    fn css(&self, i: usize) -> &Css {
        match &self.page.nodes[i] {
            Source::Element(_, style, _) => self.page.styles.get(*style).unwrap_or(default_css()),
            Source::Text(..) => default_css(),
        }
    }

    fn enter(&self, css: &Css, traits: &Traits, outer: Context) -> Context {
        let mut inner = outer;
        inner.depth += 1;
        inner.look.link = traits.link.or(outer.look.link);
        inner.look.button = traits.button || (outer.look.button && traits.link.is_none());
        inner.look.heading |= traits.heading;
        inner.look.hidden = traits.hidden;
        inner.look.bold = css.get("fontWeight").parse::<f32>().is_ok_and(|w| w >= 600.0);
        inner.white_space = WhiteSpace::parse(css.get("whiteSpace"));
        inner.align = match css.get("textAlign") {
            "center" | "-webkit-center" | "-moz-center" => TextAlign::Center,
            "right" | "end" | "-webkit-right" | "-moz-right" => TextAlign::End,
            _ => TextAlign::Start,
        };
        inner.behind = css::background(css).unwrap_or(outer.behind);
        inner
    }

    /// Make the box of element `i`, with its contents.
    fn element(&mut self, i: usize, outer: Context) -> Option<usize> {
        let page = self.page;
        let Source::Element(_, _, traits) = &page.nodes[i] else { return None };
        let css = self.css(i).clone();
        if traits.control {
            return self.control(i, &css, traits, outer);
        }
        let display = css.get("display");
        if matches!(display, "table" | "inline-table") {
            return Some(self.table(i, &css, traits, outer));
        }
        let mode = match display.trim_start_matches("inline-") {
            "flex" => Display::Flex,
            "grid" => Display::Grid,
            "flow-root" | "table-cell" | "table-caption" => Display::FlowRoot,
            _ if display == "inline-block" || !matches!(css.get("overflowX"), "" | "visible") => Display::FlowRoot,
            _ => Display::Block,
        };
        let mut inner = self.enter(&css, traits, outer);
        let node = self.framed(i, &css, mode, traits, outer);
        self.nodes[node].marker = traits.marker.clone();
        self.nodes[node].look = Look { link: None, ..inner.look };
        inner.main_axis = if css.get("flexDirection").starts_with("column") { Axis::Y } else { Axis::X };
        if traits.hr {
            return Some(node);
        }
        if traits.button && self.is_short_button(i) {
            self.button(node, i, traits, inner);
            return Some(node);
        }
        if let Some(label) = traits.label.as_ref().filter(|label| self.lengths[i] <= label.chars().count()) {
            let mut run = Run::default();
            run.words.text(&format!("[{label}]"), inner.look, WhiteSpace::Label, i);
            self.flush(&mut run, node, inner.align);
            self.fit_to_label(node);
            return Some(node);
        }
        let mut run = Run::default();
        self.contents_of(i, node, &mut run, inner, matches!(mode, Display::Flex | Display::Grid));
        self.flush(&mut run, node, inner.align);
        if let [table] = self.nodes[node].children[..]
            && self.is_table_part(self.nodes[table].source)
            && self.nodes[table].frame != [false; 4]
        {
            // The element is the table, but was made a block: its lines are those of the cells.
            self.nodes[node].frame = [false; 4];
            self.nodes[node].style.border = Rect::zero();
        }
        Some(node)
    }

    /// Make an empty container for element `i` with its style and frame.
    fn framed(&mut self, i: usize, css: &Css, mode: Display, traits: &Traits, outer: Context) -> usize {
        let mut style = css::style(css, mode, outer.main_axis, &mut self.expressions);
        let mut frame = match self.frames {
            Frames::Page => css::borders(css, outer.behind),
            Frames::All => [self.things_in(i) > 1 && !traits.button; 4],
            Frames::None => [false; 4],
        };
        let sides = frame.iter().filter(|side| **side).count();
        let cell = css.get("display").starts_with("table");
        let short = self.lengths[i] <= SHORT_TEXT && (sides == 4 || !self.has_blocks[i]) && !traits.heading && !cell;
        if traits.hr {
            // Drawn as one line, whatever borders it is made of.
            frame = [false, false, true, false];
            style.size.height = Dimension::auto();
            style.min_size.height = LengthPercentageAuto::auto();
        } else if traits.button || traits.hidden || short || (sides == 4 && self.lengths[i] == 0) {
            frame = [false; 4];
        }
        let line = |side: bool| LengthPercentage::length(if side { 1.0 } else { 0.0 });
        style.border = Rect { left: line(frame[0]), right: line(frame[1]), top: line(frame[2]), bottom: line(frame[3]) };
        // A frame already keeps text apart from what is above and below.
        if frame[2] {
            style.padding.top = LengthPercentage::length(0.0);
        }
        if frame[3] {
            style.padding.bottom = LengthPercentage::length(0.0);
        }
        let fixed = css.get("position") == "fixed";
        if fixed {
            // Fixed to the window, which text does not have: see `place_fixed`.
            style.position = Position::Relative;
            style.inset = Rect::auto();
            style.float = Float::None;
            style.margin = Rect::zero();
        }
        let positioned = fixed || matches!(style.position, Position::Absolute | Position::Relative);
        let mut node = Node::new(Kind::Container, style, i);
        node.frame = frame;
        node.flipped = traits.flipped;
        node.by_contents = ["minWidth", "maxWidth"].map(|limit| css::limited_by_contents(css, limit));
        node.opaque = node.style.position == Position::Absolute && !traits.hidden && css::background(css).is_some();
        node.layer = if positioned { css.get("zIndex").parse().unwrap_or(0) } else { 0 };
        self.push(node)
    }

    /// How many children of element `i` have anything to show.
    fn things_in(&self, i: usize) -> usize {
        let shows = |&&child: &&usize| {
            self.lengths[child] > 0 || matches!(&self.page.nodes[child], Source::Element(_, _, t) if t.control)
        };
        self.contents[i].iter().filter(shows).count()
    }

    /// Put the contents of element `i` into `parent`, inline content going through `run`.
    fn contents_of(&mut self, i: usize, parent: usize, run: &mut Run, context: Context, items: bool) {
        let children = std::mem::take(&mut self.contents[i]);
        let mut rest = &children[..];
        while let Some((&child, others)) = rest.split_first() {
            // Flex and grid items are never parts of a table.
            let parts = if items { 0 } else { self.table_parts(rest) };
            if parts == 0 {
                self.content(child, parent, run, context, items);
                rest = others;
                continue;
            }
            let table = self.missing_table(&rest[..parts], context);
            if self.css(i).get("display") == "inline" {
                run.words.inline_box(run.boxes.len(), child);
                run.boxes.push(table);
            } else {
                self.flush(run, parent, context.align);
                self.nodes[parent].children.push(table);
            }
            rest = &rest[parts..];
        }
    }

    /// Put snapshot node `i` into `parent`.  Its children are flex or grid items if `items`.
    fn content(&mut self, i: usize, parent: usize, run: &mut Run, context: Context, items: bool) {
        let page = self.page;
        let traits = match &page.nodes[i] {
            Source::Text(_, text) => {
                run.words.text(text, context.look, context.white_space, i);
                return;
            }
            Source::Element(_, _, traits) => traits,
        };
        if traits.br {
            run.words.line_break(i);
            return;
        }
        let css = self.css(i).clone();
        let display = css.get("display");
        let out_of_flow = matches!(css.get("position"), "absolute" | "fixed");
        if (display == "contents" || context.depth >= MAX_DEPTH) && !traits.control {
            let inner = self.enter(&css, traits, context);
            self.contents_of(i, parent, run, inner, items);
        } else if css.get("position") == "fixed" {
            self.place_fixed(i, &css, context);
        } else if items {
            self.flush(run, parent, context.align);
            if let Some(node) = self.element(i, context) {
                self.nodes[parent].children.push(node);
            }
        } else if out_of_flow || !matches!(css.get("float"), "" | "none") {
            // Goes before the text around it, which is not interrupted.
            if let Some(node) = self.element(i, context) {
                self.nodes[parent].children.push(node);
            }
        } else if display == "inline" && !traits.control {
            let inner = self.enter(&css, traits, context);
            run.words.space(css::inline_space(&css, "Left"));
            if traits.button && self.is_short_button(i) {
                self.button_words(i, traits, inner, run);
            } else if let Some(label) = &traits.label {
                run.words.text(&format!("[{label}]"), inner.look, WhiteSpace::Label, i);
            } else {
                self.contents_of(i, parent, run, Context { align: context.align, ..inner }, false);
            }
            run.words.space(css::inline_space(&css, "Right"));
        } else if display.starts_with("inline") || traits.control {
            if display == "inline-block" && !traits.control && self.flows_as_text(i, &css) {
                let inner = self.enter(&css, traits, context);
                run.words.space(css::inline_space(&css, "Left"));
                if traits.button && self.is_short_button(i) {
                    self.button_words(i, traits, inner, run);
                } else if let Some(label) = &traits.label {
                    run.words.text(&format!("[{label}]"), inner.look, WhiteSpace::Label, i);
                } else {
                    self.contents_of(i, parent, run, inner, false);
                }
                run.words.space(css::inline_space(&css, "Right"));
            } else if let Some(node) = self.element(i, context) {
                run.words.inline_box(run.boxes.len(), i);
                run.boxes.push(node);
            }
        } else {
            self.flush(run, parent, context.align);
            if let Some(node) = self.element(i, context) {
                self.nodes[parent].children.push(node);
            }
        }
    }

    /// Whether an inline block would look the same as plain inline text.
    fn flows_as_text(&self, i: usize, css: &Css) -> bool {
        !self.has_blocks[i]
            && matches!(css.get("width"), "" | "auto")
            && matches!(css.get("minWidth"), "" | "auto" | "0px")
            && css.get("position") != "relative"
            && (self.lengths[i] <= SHORT_TEXT || css::borders(css, [255.0; 3]) == [false; 4])
    }

    /// A page as text has no window to fix things to.  What is fixed at the bottom goes
    /// after the page and the rest before it, so that nothing covers anything.
    fn place_fixed(&mut self, i: usize, css: &Css, context: Context) {
        let context = Context { main_axis: Axis::X, align: TextAlign::Start, ..context };
        if let Some(node) = self.element(i, context) {
            let unset = |side| matches!(css.get(side), "" | "auto");
            if unset("top") && !unset("bottom") { self.after.push(node) } else { self.before.push(node) }
        }
    }

    /// End a run of inline content: put it into `parent` as a box of lines.
    fn flush(&mut self, run: &mut Run, parent: usize, align: TextAlign) {
        let Run { words, boxes } = std::mem::take(run);
        if words.pieces.is_empty() {
            return;
        }
        let source = words.pieces[0].source;
        let kind = Kind::Text { pieces: words.pieces, align, lines: Vec::new() };
        let mut node = Node::new(kind, Style { display: Display::Block, ..Style::default() }, source);
        node.children = boxes;
        let node = self.push(node);
        self.nodes[parent].children.push(node);
    }

    // Buttons --------------------------------------------------------------

    /// Whether a button can be written as "[label]".  Some are whole cards.
    fn is_short_button(&self, i: usize) -> bool {
        self.lengths[i] <= 3 * SHORT_TEXT
    }

    fn button(&mut self, node: usize, i: usize, traits: &Traits, context: Context) {
        let mut run = Run::default();
        self.button_words(i, traits, context, &mut run);
        self.flush(&mut run, node, context.align);
        self.nodes[node].style.display = Display::Block;
        self.fit_to_label(node);
    }

    /// The page made room for an icon, but a label is shown.
    fn fit_to_label(&mut self, node: usize) {
        let style = &mut self.nodes[node].style;
        style.padding = Rect::zero();
        style.size = Size::auto();
        style.min_size = Size::auto();
        style.max_size = Size::auto();
        self.nodes[node].by_contents = [false; 2];
        let style = &mut self.nodes[node].style;
        style.overflow = taffy::Point { x: Overflow::Visible, y: Overflow::Visible };
    }

    fn button_words(&mut self, i: usize, traits: &Traits, context: Context, run: &mut Run) {
        let mut text = String::new();
        self.gather(i, &mut text);
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let text = if text.is_empty() { traits.label.clone().unwrap_or_default() } else { text };
        if !text.is_empty() {
            let look = Look { button: true, ..context.look };
            run.words.text(&format!("[{text}]"), look, WhiteSpace::Label, i);
        }
    }

    /// Append all text inside snapshot node `i` to `out`.
    fn gather(&self, i: usize, out: &mut String) {
        let mut todo = vec![i];
        while let Some(i) = todo.pop() {
            match &self.page.nodes[i] {
                Source::Text(_, text) => out.push_str(text),
                Source::Element(_, _, traits) if traits.hidden => {
                    // What is inside may be visible all the same.
                    todo.extend(self.contents[i].iter().rev().filter(|&&c| matches!(self.page.nodes[c], Source::Element(..))));
                }
                Source::Element(..) => {
                    if !self.css(i).get("display").starts_with("inline") {
                        out.push(' ');
                    }
                    todo.extend(self.contents[i].iter().rev());
                }
            }
        }
    }

    // Form controls --------------------------------------------------------

    fn control(&mut self, i: usize, css: &Css, traits: &Traits, outer: Context) -> Option<usize> {
        let index = traits.link?;
        let control = self.page.links.get(index)?;
        let kind = control["kind"].as_str().unwrap_or("text");
        let natural = natural_width(control, kind);
        let mut style = css::style(css, Display::Block, outer.main_axis, &mut self.expressions);
        style.size.height = Dimension::length(1.0);
        style.min_size.height = LengthPercentageAuto::auto();
        style.max_size.height = LengthPercentageAuto::auto();
        style.box_sizing = BoxSizing::BorderBox;
        style.padding = Rect::zero();
        style.overflow = taffy::Point { x: Overflow::Visible, y: Overflow::Visible };
        if matches!(kind, "check" | "radio" | "file" | "button") {
            style.size.width = Dimension::length(natural as f32);
            style.min_size.width = LengthPercentageAuto::length(natural as f32);
            style.flex_grow = 0.0;
        } else {
            style.min_size.width = LengthPercentageAuto::length(natural.min(8) as f32);
        }
        let mut node = Node::new(Kind::Control { index, natural }, style, i);
        node.look = Look { link: Some(index), ..outer.look };
        Some(self.push(node))
    }

    // Tables ---------------------------------------------------------------

    /// How many of `children`, from the first on, are parts of a table, such as rows, and
    /// the blanks between them.
    fn table_parts(&self, children: &[usize]) -> usize {
        let mut parts = 0;
        for (n, &child) in children.iter().enumerate() {
            if self.is_table_part(child) {
                parts = n + 1;
            } else if !self.is_blank(child) {
                break;
            }
        }
        if children.first().is_some_and(|&first| self.is_table_part(first)) { parts } else { 0 }
    }

    fn is_table_part(&self, i: usize) -> bool {
        let css = self.css(i);
        css.get("display").starts_with("table-")
            && !matches!(css.get("position"), "absolute" | "fixed")
            && matches!(css.get("float"), "" | "none")
    }

    fn is_row_group(&self, i: usize) -> bool {
        matches!(self.css(i).get("display"), "table-header-group" | "table-row-group" | "table-footer-group")
    }

    fn is_blank(&self, i: usize) -> bool {
        matches!(&self.page.nodes[i], Source::Text(_, text) if text.trim().is_empty())
    }

    fn table(&mut self, i: usize, css: &Css, traits: &Traits, outer: Context) -> usize {
        let context = self.enter(css, traits, outer);
        let table = self.framed(i, css, Display::Grid, traits, outer);
        let children = std::mem::take(&mut self.contents[i]);
        self.fill_table(table, &children, context);
        table
    }

    /// CSS puts a table around `parts` that are in none.  Pages rely on it, for instance
    /// those that make the table itself a block, so that it can scroll.
    fn missing_table(&mut self, parts: &[usize], context: Context) -> usize {
        let style = css::style(default_css(), Display::Grid, context.main_axis, &mut self.expressions);
        let table = self.push(Node::new(Kind::Container, style, parts[0]));
        self.fill_table(table, parts, context);
        table
    }

    /// The rows among `children` of a table or row group: each with its element, if it has
    /// one, and its cells.  Neighbouring cells outside a row share one.
    fn rows(&mut self, children: &[usize]) -> Vec<(Option<usize>, Vec<usize>)> {
        let mut rows: Vec<(Option<usize>, Vec<usize>)> = Vec::new();
        let mut loose = false;
        for &child in children {
            if self.is_blank(child) {
                continue;
            }
            let display = self.css(child).get("display");
            let (is_row, is_cell) = (display == "table-row", display == "table-cell");
            if is_row {
                rows.push((Some(child), std::mem::take(&mut self.contents[child])));
            } else if let Some((_, cells)) = rows.last_mut().filter(|_| loose && is_cell) {
                cells.push(child);
            } else {
                rows.push((None, vec![child]));
            }
            loose = is_cell;
        }
        rows
    }

    /// Taffy has no tables, but a table is a grid whose cells know their place.
    fn fill_table(&mut self, table: usize, children: &[usize], context: Context) {
        let (mut captions, mut head, mut body, mut foot) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        let mut loose = Vec::new();
        // Row groups may come in any order in the source.
        for &child in children {
            if self.is_row_group(child) {
                // Rows outside a group stay in order with those of the groups.
                body.append(&mut self.rows(&std::mem::take(&mut loose)));
            }
            let group = match self.css(child).get("display") {
                "table-header-group" => &mut head,
                "table-footer-group" => &mut foot,
                "table-row-group" => &mut body,
                other => {
                    match other {
                        "table-caption" => captions.push(child),
                        "table-column-group" | "table-column" => {}
                        _ => loose.push(child),
                    }
                    continue;
                }
            };
            let contents = std::mem::take(&mut self.contents[child]);
            group.append(&mut self.rows(&contents));
        }
        body.append(&mut self.rows(&loose));

        let mut row = 1i16;
        let mut items: Vec<(usize, i16, i16, [u16; 2])> = Vec::new();
        // For each column, the first row in which it is free.
        let mut free: Vec<i16> = Vec::new();
        let mut columns: Vec<Option<TrackSizingFunction>> = Vec::new();
        let mut captioned = 0;
        for caption in captions {
            if let Some(node) = self.element(caption, context) {
                items.push((node, row, 0, [1, 1]));
                row += 1;
                captioned += 1;
            }
        }
        let mut padded = true;
        for (source, cells) in head.into_iter().chain(body).chain(foot) {
            // A row's own background, link and alignment reach its cells.
            let inner = match source.map(|source| (self.css(source), &self.page.nodes[source])) {
                Some((css, Source::Element(_, _, t))) => self.enter(css, t, context),
                _ => context,
            };
            let mut column = 0usize;
            for cell in cells {
                if self.is_blank(cell) || row >= i16::MAX - 1 {
                    continue;
                }
                let page = self.page;
                let span = match &page.nodes[cell] {
                    Source::Element(_, _, t) => t.span.unwrap_or([1, 1]).map(|n| n.clamp(1, 200)),
                    Source::Text(..) => [1, 1],
                };
                while free.get(column).is_some_and(|&until| until > row) {
                    column += 1;
                }
                if column + span[0] as usize > 500 {
                    break;
                }
                let end = column + span[0] as usize;
                if free.len() < end {
                    free.resize(end, 0);
                    columns.resize(end, None);
                }
                free[column..end].fill(row.saturating_add(span[1] as i16));
                let style = self.css(cell).clone();
                if span[0] == 1 && columns[column].is_none() {
                    columns[column] = css::column_width(&style, &mut self.expressions);
                }
                let blank_padding = |side| css::inline_space(&style, side) == 0;
                padded &= !(blank_padding("Left") && blank_padding("Right"));
                let node = match &page.nodes[cell] {
                    Source::Element(..) => self.element(cell, inner),
                    Source::Text(..) => {
                        let holder = self.push(Node::new(Kind::Container, Style { display: Display::Block, ..Style::default() }, cell));
                        let mut run = Run::default();
                        self.content(cell, holder, &mut run, inner, false);
                        self.flush(&mut run, holder, inner.align);
                        Some(holder)
                    }
                };
                if let Some(node) = node {
                    items.push((node, row, column as i16 + 1, span));
                }
                column = end;
            }
            row = row.saturating_add(1);
        }

        let count = columns.len().max(1) as i16;
        let framed = items.iter().any(|item| self.nodes[item.0].frame != [false; 4]);
        for &(node, row, column, [across, down]) in &items {
            let item = &mut self.nodes[node];
            let column = if column == 0 { line(1)..line(-1) } else { line(column)..span(across) };
            item.style.grid_column = Line { start: column.start, end: column.end };
            item.style.grid_row = Line { start: line(row), end: span(down) };
            // The columns give a cell its width.
            item.style.size.width = Dimension::auto();
            item.style.min_size.width = LengthPercentageAuto::auto();
            item.style.max_size.width = LengthPercentageAuto::auto();
            item.style.margin = Rect::zero();
            item.style.position = Position::Relative;
            item.style.float = Float::None;
            // Neighbours share one line: each cell draws its left and upper ones.
            if framed && row > captioned {
                let last = item.style.grid_column.start == line(count - across as i16 + 1);
                item.frame = [true, last, true, false];
                let side = |on| LengthPercentage::length(if on { 1.0 } else { 0.0 });
                item.style.border = Rect { left: side(true), right: side(last), top: side(true), bottom: side(false) };
                item.style.padding.top = LengthPercentage::length(0.0);
                item.style.padding.bottom = LengthPercentage::length(0.0);
            }
        }
        let table_node = &mut self.nodes[table];
        table_node.children = items.iter().map(|item| item.0).collect();
        if framed {
            // The outer lines are those of the cells, and the table's own below them.
            table_node.frame = [false, false, false, true];
            table_node.style.border = Rect {
                left: LengthPercentage::length(0.0),
                right: LengthPercentage::length(0.0),
                top: LengthPercentage::length(0.0),
                bottom: LengthPercentage::length(1.0),
            };
            table_node.style.padding = Rect::zero();
        }
        let style = &mut table_node.style;
        style.item_is_table = true;
        style.grid_template_columns =
            columns.into_iter().map(|c| GridTemplateComponent::Single(c.unwrap_or(auto()))).collect();
        style.grid_template_rows = Default::default();
        style.grid_template_areas = None;
        style.gap = Size { width: LengthPercentage::length(if padded || framed { 0.0 } else { 1.0 }), height: zero() };
    }
}

// Drawing form controls ------------------------------------------------------

fn clean(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn natural_width(control: &Value, kind: &str) -> u16 {
    match kind {
        "check" | "radio" => 3,
        "file" => 13,
        "button" => width(&clean(control["label"].as_str().unwrap_or(""))) + 2,
        "select" => {
            let options = control["options"].as_array().map_or(&[][..], Vec::as_slice);
            options.iter().filter_map(Value::as_str).map(|o| width(&clean(o))).max().unwrap_or(0).min(40) + 3
        }
        "area" => 40,
        _ => control["size"].as_u64().unwrap_or(20).clamp(1, 60) as u16 + 2,
    }
}

/// `text` cut or filled to exactly `cells`.
fn fit(text: &str, cells: u16) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    if width(text) <= cells {
        return text.to_string() + &" ".repeat((cells - width(text)) as usize);
    }
    let mut out = String::new();
    for g in text.graphemes(true) {
        if width(&out) + width(g) + 1 > cells {
            break;
        }
        out.push_str(g);
    }
    out.push('…');
    let missing = cells.saturating_sub(width(&out));
    out + &" ".repeat(missing as usize)
}

/// The text that shows `control` in `cells` cells, and how it looks.
pub fn draw_control(control: &Value, cells: u16, look: Look) -> (String, Look) {
    let text = |name: &str| control[name].as_str().unwrap_or("");
    let inside = cells.saturating_sub(2).max(1);
    let mut look = Look { field: true, dim: control["disabled"].as_bool().unwrap_or(false), ..look };
    let shown = match text("kind") {
        "check" => if control["checked"].as_bool().unwrap_or(false) { "[x]" } else { "[ ]" }.to_string(),
        "radio" => if control["checked"].as_bool().unwrap_or(false) { "(•)" } else { "( )" }.to_string(),
        "file" => {
            look.dim = true;
            "[file upload]".to_string()
        }
        "button" => {
            (look.field, look.button) = (false, true);
            format!("[{}]", clean(text("label")))
        }
        "select" => {
            let options = control["options"].as_array().map_or(&[][..], Vec::as_slice);
            let chosen: Vec<String> = control["selected"]
                .as_array()
                .map_or(&[][..], Vec::as_slice)
                .iter()
                .filter_map(|i| options.get(i.as_u64()? as usize)?.as_str().map(clean))
                .collect();
            format!("[{}▾]", fit(&chosen.join(", "), inside.saturating_sub(1).max(1)))
        }
        kind => {
            let value = match kind {
                "password" => "•".repeat(control["length"].as_u64().unwrap_or(0).min(inside as u64) as usize),
                _ => text("value").replace("\r\n", "\n").replace('\n', "↵"),
            };
            let value = if value.is_empty() && !text("placeholder").is_empty() {
                look.dim = true;
                clean(text("placeholder"))
            } else {
                value
            };
            format!("[{}]", fit(&value, inside))
        }
    };
    (shown.chars().filter(|c| !c.is_control()).collect(), look)
}
