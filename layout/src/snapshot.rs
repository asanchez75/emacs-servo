// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! The input: a page as recorded by `snapshot.js`.

use serde::Deserialize;
use std::collections::HashMap;

/// Computed CSS values by JavaScript property name.  Initial values are omitted.
#[derive(Deserialize, Default, Clone)]
pub struct Css(HashMap<String, String>);

impl Css {
    /// The value of `name`, or "" if it has its initial value.
    pub fn get(&self, name: &str) -> &str {
        self.0.get(name).map_or("", String::as_str)
    }
}

#[derive(Deserialize)]
pub struct Snapshot {
    pub url: String,
    pub title: String,
    pub token: String,
    /// What can be activated: an address, or an object describing a form control.
    pub links: Vec<serde_json::Value>,
    pub styles: Vec<Css>,
    /// The elements and texts of the page in document order; the first is the root.
    pub nodes: Vec<Node>,
    /// In-page address -> index of the node it points at, or -1.
    #[serde(default)]
    pub anchors: HashMap<String, i64>,
    /// Index of the node that the page's own address points at, or -1.
    #[serde(default = "nowhere")]
    pub target: i64,
}

fn nowhere() -> i64 {
    -1
}

/// An element or a text, with the index of its parent.
#[derive(Deserialize)]
#[serde(untagged)]
pub enum Node {
    Text(i64, String),
    Element(i64, usize, Traits),
}

impl Node {
    pub fn parent(&self) -> i64 {
        match self {
            Node::Text(parent, _) | Node::Element(parent, ..) => *parent,
        }
    }
}

/// What matters about an element apart from its style.
#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Traits {
    /// Index in `Snapshot::links`.
    pub link: Option<usize>,
    /// A form control, which is drawn rather than laid out.
    pub control: bool,
    pub button: bool,
    pub heading: bool,
    /// Its own text takes room but is not shown, as with `visibility: hidden`.
    pub hidden: bool,
    /// Turned upside down by a transform.
    pub flipped: bool,
    pub br: bool,
    pub hr: bool,
    /// List marker, such as "3.".
    pub marker: Option<String>,
    /// Text for a link or button that shows none, such as one with only an icon.
    pub label: Option<String>,
    /// Columns and rows spanned by a table cell.
    pub span: Option<[u16; 2]>,
}
