// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Whole pages, from snapshot to characters.

use cellpage::{Frames, Snapshot, lay_out};
use serde_json::{Value, json};
use unicode_width::UnicodeWidthChar;

/// Builds snapshots the way `snapshot.js` does.
struct Page {
    styles: Vec<Value>,
    nodes: Vec<Value>,
    links: Vec<Value>,
}

impl Page {
    fn new(body: Value) -> Self {
        let mut page = Page { styles: vec![], nodes: vec![], links: vec![] };
        page.element(-1, body, json!({}));
        page
    }

    fn element(&mut self, parent: i64, css: Value, traits: Value) -> i64 {
        self.styles.push(css);
        self.nodes.push(json!([parent, self.styles.len() - 1, traits]));
        self.nodes.len() as i64 - 1
    }

    fn text(&mut self, parent: i64, text: &str) {
        self.nodes.push(json!([parent, text]));
    }

    /// An element with only text in it.
    fn block(&mut self, parent: i64, css: Value, text: &str) -> i64 {
        let element = self.element(parent, css, json!({}));
        self.text(element, text);
        element
    }

    fn snapshot(&self) -> Snapshot {
        serde_json::from_value(json!({"url": "", "title": "", "token": "", "links": self.links,
                                      "styles": self.styles, "nodes": self.nodes}))
        .unwrap()
    }

    fn draw(&self, columns: u16, frames: Frames) -> String {
        let snapshot = self.snapshot();
        let page = lay_out(&snapshot, columns, frames);
        assert!(page.lost.is_empty(), "lost {:?}", page.lost);
        let mut rows: Vec<Vec<char>> = Vec::new();
        let items = page.items.iter().map(|i| (i.0, i.1, &i.2));
        for (row, column, text) in items.chain(page.frames.iter().map(|f| (f.0, f.1, &f.2))) {
            rows.resize(rows.len().max(row as usize + 1), Vec::new());
            let (line, mut at) = (&mut rows[row as usize], column as usize);
            for c in text.chars() {
                line.resize(line.len().max(at + 1), ' ');
                assert_eq!(line[at], ' ', "two characters at row {row}, column {at}");
                line[at] = c;
                at += c.width().unwrap_or(0);
            }
        }
        rows.iter().map(|r| r.iter().collect::<String>().trim_end().to_string()).collect::<Vec<_>>().join("\n")
    }
}

fn bordered(mut css: Value) -> Value {
    for side in ["Top", "Right", "Bottom", "Left"] {
        css[format!("border{side}Width")] = json!("1px");
        css[format!("border{side}Style")] = json!("solid");
        css[format!("border{side}Color")] = json!("rgb(0, 0, 0)");
    }
    css
}

#[test]
fn columns_of_a_grid() {
    let mut page = Page::new(json!({}));
    let grid = page.element(0, json!({"display": "grid", "gridTemplateColumns": "80px minmax(0px, 1fr)", "columnGap": "20px"}), json!({}));
    page.block(grid, json!({}), "Menu");
    page.block(grid, json!({}), "some longer text beside it");
    assert_eq!(page.draw(26, Frames::Page), "Menu      some longer text\n          beside it");
}

#[test]
fn flexible_items_share_the_room() {
    let mut page = Page::new(json!({}));
    let row = page.element(0, json!({"display": "flex", "justifyContent": "space-between"}), json!({}));
    page.block(row, json!({}), "left");
    page.block(row, json!({}), "right");
    assert_eq!(page.draw(20, Frames::Page), "left           right");
}

#[test]
fn frames_have_room_of_their_own() {
    let mut page = Page::new(json!({}));
    page.block(0, bordered(json!({"paddingLeft": "10px", "paddingRight": "10px"})), "a frame around several words");
    let expected = "┌──────────────────┐\n│ a frame around   │\n│ several words    │\n└──────────────────┘";
    assert_eq!(page.draw(20, Frames::Page), expected);
    assert_eq!(page.draw(20, Frames::None), " a frame around\n several words");
}

#[test]
fn tables_share_lines_and_span() {
    let mut page = Page::new(json!({}));
    let table = page.element(0, json!({"display": "table"}), json!({}));
    let cells = |page: &mut Page, cells: &[(&str, u16)]| {
        let row = page.element(table, json!({"display": "table-row"}), json!({}));
        for (text, span) in cells {
            let cell = page.element(row, bordered(json!({"display": "table-cell"})), json!({"span": [span, 1]}));
            page.text(cell, text);
        }
    };
    cells(&mut page, &[("Total", 2)]);
    cells(&mut page, &[("one", 1), ("two", 1)]);
    assert_eq!(page.draw(40, Frames::Page), "┌───────┐\n│Total  │\n├───┬───┤\n│one│two│\n└───┴───┘");
}

#[test]
fn tables_are_as_wide_as_their_words() {
    let mut page = Page::new(json!({}));
    let table = page.element(0, json!({"display": "table", "width": "50px"}), json!({}));
    let row = page.element(table, json!({"display": "table-row"}), json!({}));
    page.block(row, json!({"display": "table-cell"}), "considerable");
    page.block(row, json!({"display": "table-cell"}), "width");
    assert_eq!(page.draw(40, Frames::Page), "considerable width");
}

#[test]
fn text_flows_around_floats() {
    let mut page = Page::new(json!({}));
    page.block(0, json!({"float": "right", "width": "60px"}), "floats aside");
    page.block(0, json!({}), "words that go around it and below");
    assert_eq!(page.draw(20, Frames::Page), "words that go floats\naround it and aside\nbelow");
}

#[test]
fn heights_grow_with_the_text() {
    let mut page = Page::new(json!({}));
    page.block(0, json!({"height": "20px"}), "three lines of text");
    page.block(0, json!({"marginTop": "-40px"}), "next");
    assert_eq!(page.draw(10, Frames::Page), "three\nlines of\ntext\nnext");
}

#[test]
fn hidden_overflow_is_cut() {
    let mut page = Page::new(json!({}));
    page.block(0, json!({"height": "0px", "overflowY": "hidden", "overflowX": "hidden"}), "closed menu");
    page.block(0, json!({}), "shown");
    assert_eq!(page.draw(20, Frames::Page), "shown");
}

#[test]
fn fixed_boxes_cover_nothing() {
    let mut page = Page::new(json!({}));
    page.block(0, json!({}), "text");
    page.block(0, json!({"position": "fixed", "bottom": "0px"}), "cookies?");
    page.block(0, json!({"position": "fixed", "top": "0px"}), "header");
    assert_eq!(page.draw(20, Frames::Page), "header\ntext\ncookies?");
}

#[test]
fn positioned_boxes_go_where_they_are_put() {
    let mut page = Page::new(json!({}));
    let holder = page.element(0, json!({"position": "relative", "height": "60px"}), json!({}));
    page.text(holder, "start");
    page.block(holder, json!({"position": "absolute", "right": "0px", "bottom": "0px"}), "corner");
    assert_eq!(page.draw(20, Frames::Page), "start\n\n              corner");
}

#[test]
fn markers_buttons_and_fields() {
    let mut page = Page::new(json!({}));
    page.links = vec![json!({"kind": "button", "label": "Go"}), json!({"kind": "text", "value": "", "placeholder": "Name", "size": 8})];
    let list = page.element(0, json!({"paddingLeft": "40px"}), json!({}));
    let item = page.element(list, json!({"display": "list-item"}), json!({"marker": "•"}));
    page.text(item, "point");
    let row = page.element(0, json!({}), json!({}));
    page.element(row, json!({"display": "inline-block"}), json!({"control": true, "link": 1}));
    page.text(row, " ");
    let button = page.element(row, json!({"display": "inline-block"}), json!({"button": true, "link": 0}));
    page.text(button, " Go ");
    assert_eq!(page.draw(30, Frames::Page), "  • point\n[Name    ] [Go]");
}

#[test]
fn rows_that_say_nothing_are_left_out() {
    let mut page = Page::new(json!({}));
    let frame = page.element(0, bordered(json!({})), json!({}));
    page.block(frame, json!({"marginBottom": "200px"}), "enough text for a frame");
    page.block(frame, json!({}), "end");
    let expected = "┌───────────────────────┐\n│enough text for a frame│\n│                       │\n│end                    │\n└───────────────────────┘";
    assert_eq!(page.draw(25, Frames::Page), expected);
}

#[test]
fn hostile_pages_do_no_harm() {
    // Deeply nested.
    let mut page = Page::new(json!({}));
    let mut parent = 0;
    for n in 0..5000 {
        let css = if n % 3 == 0 { json!({"display": "flex"}) } else { bordered(json!({"paddingLeft": "10px"})) };
        parent = page.element(parent, css, json!({}));
    }
    page.text(parent, "deep");
    // Absurd sizes, spans and values.
    let table = page.element(0, json!({"display": "table", "width": "1e30px"}), json!({}));
    let row = page.element(table, json!({"display": "table-row"}), json!({}));
    let cell = page.element(row, json!({"display": "table-cell"}), json!({"span": [65535, 65535]}));
    page.text(cell, "wide");
    page.block(0, json!({"height": "99999999px", "marginLeft": "-1e9px", "width": "calc(100% / 0)"}), "x");
    page.block(0, json!({"display": "grid", "gridTemplateColumns": "repeat(65535, 1px)", "gridColumnStart": "-40000"}), "y");
    page.block(0, json!({"display": "no-such-thing", "zIndex": "99999999999", "flexGrow": "NaN", "color": "("}), "z");
    page.nodes.push(json!([99999, "no such parent"]));
    let snapshot = page.snapshot();
    let run = move || {
        for (columns, frames) in [(80, Frames::Page), (0, Frames::All), (u16::MAX, Frames::None)] {
            lay_out(&snapshot, columns, frames);
        }
    };
    std::thread::Builder::new().stack_size(1 << 30).spawn(run).unwrap().join().unwrap();
}
