// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Lays out a web page on a grid of terminal characters.
//!
//! A browser runs the page and works out its styles; `snapshot.js` records both.  This
//! crate turns such a snapshot into boxes (`boxes`), places them (`layout`, with Taffy),
//! and draws them (`paint`).  It knows nothing about browsers or editors.

pub mod boxes;
pub mod css;
mod layout;
pub mod paint;
pub mod snapshot;
pub mod text;

pub use boxes::Frames;
pub use paint::{Item, Page};
pub use snapshot::Snapshot;

pub fn lay_out(page: &Snapshot, columns: u16, frames: Frames) -> Page<'_> {
    let mut boxes = boxes::build(page, frames);
    boxes.lay_out(columns.max(10));
    paint::paint(page, &boxes)
}
