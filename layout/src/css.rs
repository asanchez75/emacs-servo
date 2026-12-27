// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! From computed CSS values, in pixels, to Taffy styles, in character cells.

use crate::snapshot::Css;
use std::str::FromStr;
use taffy::prelude::{TaffyMinContent, minmax};
use taffy::style::*;
use taffy::{Line, Point, Rect, Size};

/// The page is styled for a device whose only font fills cells of this size, in
/// pixels.  `cell.css` tells the browser the same.
const CELL: [f32; 2] = [10.0, 20.0];

#[derive(Clone, Copy, PartialEq)]
pub enum Axis {
    X = 0,
    Y = 1,
}

/// How a length in pixels becomes a whole number of cells.
#[derive(Clone, Copy, PartialEq)]
enum Rounding {
    /// Sizes: to the nearest cell.
    Size,
    /// Spacing: a visible horizontal gap stays visible, half a line does not.
    Space,
}

fn cells(px: f32, axis: Axis, rounding: Rounding) -> f32 {
    let n = px / CELL[axis as usize];
    match (rounding, axis) {
        (Rounding::Space, Axis::X) if px >= 3.0 => n.round().max(1.0),
        (Rounding::Space, Axis::Y) if px > 0.0 => (n - 0.01).round(),
        _ => n.round(),
    }
}

// Expressions such as calc(50% - 10px) ------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum Expr {
    /// A length in cells, or a plain number.
    Number(f32),
    Percent(f32),
    Sum(Vec<Expr>),
    Product(Box<Expr>, Box<Expr>),
    Quotient(Box<Expr>, Box<Expr>),
    Min(Vec<Expr>),
    Max(Vec<Expr>),
    /// `round(a, b)`: the multiple of `b` that is closest to `a`.
    Round(Box<Expr>, Box<Expr>),
}

impl Expr {
    fn eval(&self, basis: f32) -> f32 {
        let all = |list: &[Expr]| list.iter().map(|e| e.eval(basis)).collect::<Vec<_>>();
        match self {
            Expr::Number(n) => *n,
            Expr::Percent(p) => p * basis,
            Expr::Sum(list) => all(list).iter().sum(),
            Expr::Product(a, b) => a.eval(basis) * b.eval(basis),
            Expr::Quotient(a, b) => match b.eval(basis) {
                0.0 => 0.0,
                divisor => a.eval(basis) / divisor,
            },
            Expr::Round(a, b) => match b.eval(basis) {
                0.0 => a.eval(basis),
                step => (a.eval(basis) / step).round() * step,
            },
            Expr::Min(list) => all(list).into_iter().fold(f32::INFINITY, f32::min),
            Expr::Max(list) => all(list).into_iter().fold(f32::NEG_INFINITY, f32::max),
        }
    }
}

struct Parser<'a> {
    rest: &'a str,
    axis: Axis,
    depth: u8,
}

impl Parser<'_> {
    fn eat(&mut self, token: char) -> bool {
        self.rest = self.rest.trim_start();
        match self.rest.strip_prefix(token) {
            Some(rest) => {
                self.rest = rest;
                true
            }
            None => false,
        }
    }

    fn sum(&mut self) -> Option<Expr> {
        let mut terms = vec![self.product()?];
        loop {
            if self.eat('+') {
                terms.push(self.product()?);
            } else if self.eat('-') {
                terms.push(Expr::Product(Box::new(self.product()?), Box::new(Expr::Number(-1.0))));
            } else if terms.len() == 1 {
                return terms.pop();
            } else {
                return Some(Expr::Sum(terms));
            }
        }
    }

    fn product(&mut self) -> Option<Expr> {
        let mut value = self.atom()?;
        loop {
            if self.eat('*') {
                value = Expr::Product(Box::new(value), Box::new(self.atom()?));
            } else if self.eat('/') {
                value = Expr::Quotient(Box::new(value), Box::new(self.atom()?));
            } else {
                return Some(value);
            }
        }
    }

    fn atom(&mut self) -> Option<Expr> {
        self.rest = self.rest.trim_start();
        let word = self.rest.find(|c: char| !(c.is_ascii_alphabetic() || c == '-')).unwrap_or(self.rest.len());
        let (name, after) = self.rest.split_at(word);
        if after.starts_with('(') && (name.is_empty() || name.starts_with(|c: char| c.is_ascii_alphabetic())) {
            // Nesting comes from the page, so it must not exhaust the stack.
            self.depth += 1;
            if self.depth > 32 {
                return None;
            }
            self.rest = &after[1..];
            let mut args = vec![self.sum()?];
            while self.eat(',') {
                args.push(self.sum()?);
            }
            if !self.eat(')') {
                return None;
            }
            self.depth -= 1;
            return match (name, args.len()) {
                ("" | "calc", 1) => args.pop(),
                ("round", 2) => {
                    let step = args.pop()?;
                    Some(Expr::Round(Box::new(args.pop()?), Box::new(step)))
                }
                ("min", _) => Some(Expr::Min(args)),
                ("max", _) => Some(Expr::Max(args)),
                ("clamp", 3) => {
                    let upper = args.pop()?;
                    let value = args.pop()?;
                    Some(Expr::Max(vec![args.pop()?, Expr::Min(vec![value, upper])]))
                }
                _ => None,
            };
        }
        let end = self
            .rest
            .char_indices()
            .find(|&(i, c)| {
                !(c.is_ascii_digit()
                    || c == '.'
                    || (matches!(c, '+' | '-') && (i == 0 || self.rest[..i].ends_with(['e', 'E'])))
                    || (matches!(c, 'e' | 'E')
                        && self.rest[i + 1..].starts_with(|d: char| d.is_ascii_digit() || d == '-' || d == '+')))
            })
            .map_or(self.rest.len(), |(i, _)| i);
        let number: f32 = self.rest[..end].parse().ok().filter(|n: &f32| n.is_finite())?;
        self.rest = &self.rest[end..];
        if let Some(rest) = self.rest.strip_prefix("px") {
            self.rest = rest;
            Some(Expr::Number(number / CELL[self.axis as usize]))
        } else if let Some(rest) = self.rest.strip_prefix('%') {
            self.rest = rest;
            Some(Expr::Percent(number / 100.0))
        } else {
            Some(Expr::Number(number))
        }
    }
}

/// The expressions of a page, which Taffy styles refer to by handle.
#[derive(Default)]
pub struct Expressions(Vec<Expr>);

impl Expressions {
    fn add(&mut self, expr: Expr) -> CalcHandle {
        self.0.push(expr);
        // Taffy needs the low three bits, and a value that is not zero.
        CalcHandle::from_bits((self.0.len() as u64) << 3)
    }

    pub fn resolve(&self, handle: CalcHandle, basis: f32) -> f32 {
        let index = (handle.to_bits() >> 3) as usize;
        index.checked_sub(1).and_then(|i| self.0.get(i)).map_or(0.0, |e| e.eval(basis))
    }
}

// Lengths ------------------------------------------------------------------

enum Length {
    /// `auto`, `none`, or anything not understood.
    Auto,
    Cells(f32),
    Percent(f32),
    Calc(CalcHandle),
    MinContent,
    MaxContent,
    FitContent,
}

fn length(css: &str, axis: Axis, rounding: Rounding, expressions: &mut Expressions) -> Length {
    match css {
        "" | "auto" | "none" | "normal" => return Length::Auto,
        "min-content" => return Length::MinContent,
        "max-content" => return Length::MaxContent,
        "fit-content" => return Length::FitContent,
        _ => {}
    }
    if let Some(px) = css.strip_suffix("px").and_then(|n| n.parse::<f32>().ok()).filter(|n| n.is_finite()) {
        return Length::Cells(cells(px, axis, rounding).clamp(-1e5, 1e5));
    }
    let mut parser = Parser { rest: css, axis, depth: 0 };
    match parser.sum() {
        Some(_) if !parser.rest.trim().is_empty() => Length::Auto,
        Some(Expr::Percent(p)) => Length::Percent(p),
        Some(Expr::Number(n)) => Length::Cells(n.round()),
        Some(expr) => Length::Calc(expressions.add(expr)),
        None => Length::Auto,
    }
}

fn dimension(css: &str, axis: Axis, ex: &mut Expressions) -> Dimension {
    match length(css, axis, Rounding::Size, ex) {
        Length::Auto => Dimension::auto(),
        Length::Cells(n) => Dimension::length(n.max(0.0)),
        Length::Percent(p) => Dimension::percent(p),
        Length::Calc(handle) => Dimension::calc(handle),
        Length::MinContent => Dimension::min_content(),
        Length::MaxContent => Dimension::max_content(),
        Length::FitContent => Dimension::fit_content(),
    }
}

fn length_auto(css: &str, axis: Axis, rounding: Rounding, ex: &mut Expressions) -> LengthPercentageAuto {
    match length(css, axis, rounding, ex) {
        Length::Cells(n) => LengthPercentageAuto::length(n),
        Length::Percent(p) => LengthPercentageAuto::percent(p),
        Length::Calc(handle) => LengthPercentageAuto::calc(handle),
        _ => LengthPercentageAuto::auto(),
    }
}

fn space(css: &str, axis: Axis, ex: &mut Expressions) -> LengthPercentage {
    match length(css, axis, Rounding::Space, ex) {
        Length::Cells(n) => LengthPercentage::length(n.max(0.0)),
        // Vertical percentages refer to the width.  They reserve room for pictures.
        _ if axis == Axis::Y => LengthPercentage::length(0.0),
        Length::Percent(p) => LengthPercentage::percent(p),
        Length::Calc(handle) => LengthPercentage::calc(handle),
        _ => LengthPercentage::length(0.0),
    }
}

/// Horizontal margin and padding on one side of inline text, in cells.
pub fn inline_space(css: &Css, side: &str) -> u16 {
    ["margin", "padding"]
        .iter()
        .filter_map(|kind| css.get(&format!("{kind}{side}")).strip_suffix("px")?.parse::<f32>().ok())
        .map(|px| cells(px, Axis::X, Rounding::Space).clamp(0.0, 40.0) as u16)
        .sum()
}

// Colours ------------------------------------------------------------------

pub type Rgb = [f32; 3];

/// Parse `rgb()` or `rgba()`.  Return the colour and its opacity.
fn colour(css: &str) -> Option<(Rgb, f32)> {
    let inner = css.strip_prefix("rgba(").or_else(|| css.strip_prefix("rgb("))?.strip_suffix(')')?;
    let parts: Vec<f32> =
        inner.split([',', ' ', '/']).filter(|p| !p.is_empty()).map(|p| p.parse().ok()).collect::<Option<_>>()?;
    Some((parts.get(..3)?.try_into().ok()?, parts.get(3).copied().unwrap_or(1.0)))
}

/// The background of an element, if one cannot see through it.
pub fn background(css: &Css) -> Option<Rgb> {
    colour(css.get("backgroundColor")).filter(|c| c.1 > 0.9).map(|c| c.0)
}

/// Which borders can be seen, in the order left, right, top, bottom.
pub fn borders(css: &Css, behind: Rgb) -> [bool; 4] {
    let inside = background(css).unwrap_or(behind);
    let alike = |a: Rgb, b: Rgb| a.iter().zip(b).map(|(x, y)| (x - y).abs()).sum::<f32>() < 12.0;
    ["Left", "Right", "Top", "Bottom"].map(|side| {
        let get = |what: &str| css.get(&format!("border{side}{what}"));
        let wide = get("Width").strip_suffix("px").and_then(|w| w.parse().ok()).unwrap_or(0.0) > 0.0;
        let visible = match colour(get("Color")) {
            Some((rgb, alpha)) => alpha > 0.05 && !(alike(rgb, behind) && alike(rgb, inside)),
            None => true,
        };
        wide && !matches!(get("Style"), "" | "none" | "hidden") && visible
    })
}

// Styles -------------------------------------------------------------------

/// An alignment as Taffy knows it.  Some browsers report `flex-end` as `flow-end`.
fn alignment(css: &str) -> String {
    css.replace("flow-", "flex-")
}

fn align_items(css: &str) -> Option<AlignItems> {
    let css = css.trim_start_matches("legacy").trim();
    if matches!(css, "" | "auto") { None } else { AlignItems::from_str(&alignment(css)).ok() }
}

/// Replace pixels by cells in a grid track list, which Taffy then parses.  Columns are not
/// rounded, because the errors of many narrow ones would add up.
fn tracks(css: &str, axis: Axis) -> String {
    let (mut out, mut rest) = (String::new(), css);
    while let Some(at) = rest.find("px") {
        let digits = rest[..at].rfind(|c: char| !(c.is_ascii_digit() || c == '.' || c == '-')).map_or(0, |i| i + 1);
        match rest[digits..at].parse::<f32>() {
            Ok(px) => {
                out.push_str(&rest[..digits]);
                let n = if axis == Axis::X { px / CELL[0] } else { cells(px, axis, Rounding::Size) };
                out.push_str(&format!("{n}px"));
            }
            Err(_) => out.push_str(&rest[..at + 2]),
        }
        rest = &rest[at + 2..];
    }
    // A minimum of zero allows cutting words; see `style`.
    (out + rest).replace("minmax(0px,", "minmax(auto,")
}

/// Heights are meant for smaller letters, so the height given for a row of a grid is only
/// what it takes at least, as for boxes; see `style`.  One of zero hides the row on purpose.
fn fit_text(track: &mut TrackSizingFunction, axis: Axis) {
    let max = track.max.into_raw();
    let nothing = [LengthPercentage::length(0.0), LengthPercentage::percent(0.0)].map(|zero| zero.into_raw());
    if axis == Axis::Y && !track.max.is_intrinsic() && !track.max.is_fr() && !nothing.contains(&max) {
        // Not `auto`, which a fixed maximum limits.
        track.min = MinTrackSizingFunction::MIN_CONTENT;
    }
}

type Template = (Vec<GridTemplateComponent<String>>, Vec<Vec<String>>);

fn template(css: &str, axis: Axis) -> Template {
    if matches!(css, "" | "none") {
        return Default::default();
    }
    match GridTemplateTracks::<String, GridTemplateComponent<String>>::from_str(&tracks(css, axis)) {
        Ok(mut parsed) => {
            for track in &mut parsed.tracks {
                match track {
                    GridTemplateComponent::Single(track) => fit_text(track, axis),
                    GridTemplateComponent::Repeat(repeated) => repeated.tracks.iter_mut().for_each(|t| fit_text(t, axis)),
                }
            }
            (parsed.tracks, parsed.line_names)
        }
        Err(_) => Default::default(),
    }
}

fn auto_tracks(css: &str, axis: Axis) -> Vec<TrackSizingFunction> {
    if matches!(css, "" | "auto") {
        return Vec::new();
    }
    let mut tracks = GridAutoTracks::from_str(&tracks(css, axis)).map(|t| t.0).unwrap_or_default();
    tracks.iter_mut().for_each(|track| fit_text(track, axis));
    tracks
}

/// Parse `grid-template-areas`: a quoted string for each row.
fn areas(css: &str) -> Option<GridTemplateAreas<String>> {
    let rows: Vec<Vec<&str>> =
        css.split('"').skip(1).step_by(2).map(|row| row.split_whitespace().collect()).collect();
    let mut areas: Vec<GridTemplateArea<String>> = Vec::new();
    for (r, row) in rows.iter().enumerate().take(1000) {
        for (c, name) in row.iter().enumerate().take(1000).filter(|(_, name)| !name.starts_with('.')) {
            let (r, c) = (r as u16 + 1, c as u16 + 1);
            match areas.iter_mut().find(|a| a.name == *name) {
                Some(area) => {
                    area.row_end = area.row_end.max(r + 1);
                    area.column_end = area.column_end.max(c + 1);
                }
                None => areas.push(GridTemplateArea {
                    name: name.to_string(),
                    row_start: r,
                    row_end: r + 1,
                    column_start: c,
                    column_end: c + 1,
                }),
            }
        }
    }
    let column_count = rows.iter().map(Vec::len).max().filter(|n| *n > 0)?.min(1000) as u16;
    Some(GridTemplateAreas { areas: areas.into(), row_count: rows.len().min(1000) as u16, column_count })
}

/// The Taffy style of a box with the given `display`, apart from its borders.
/// `main_axis` is that of the flex container it is in, if any.
pub fn style(css: &Css, display: Display, main_axis: Axis, ex: &mut Expressions) -> Style {
    let clips = |name: &str| match css.get(name) {
        // There is no scrolling inside a page of text: show everything.  `Clip` differs from
        // `Hidden` in that a flex or grid item does not become narrower than its words.
        "hidden" | "clip" => Overflow::Clip,
        _ => Overflow::Visible,
    };
    let overflow = Point { x: clips("overflowX"), y: clips("overflowY") };
    let mut size = Size { width: dimension(css.get("width"), Axis::X, ex), height: dimension(css.get("height"), Axis::Y, ex) };
    let mut limit = |name: &str, axis| match css.get(name) {
        // As a minimum this allows cutting words, which can wrap here instead.
        "0px" if name == "minWidth" => LengthPercentageAuto::auto(),
        value => length_auto(value, axis, Rounding::Size, ex),
    };
    let mut min_size = Size { width: limit("minWidth", Axis::X), height: limit("minHeight", Axis::Y) };
    let mut max_size = Size { width: limit("maxWidth", Axis::X), height: limit("maxHeight", Axis::Y) };
    if overflow.y == Overflow::Visible && ["height", "maxHeight"].iter().any(|h| css.get(h) == "0px") {
        // Laid over what follows on purpose.
        size.height = Dimension::length(0.0);
    } else if overflow.y == Overflow::Visible {
        // Heights are meant for smaller letters.  Text must not run into what follows,
        // so a height is only what a box takes at least.
        if min_size.height.is_auto() {
            min_size.height = limit("height", Axis::Y);
        }
        size.height = Dimension::auto();
        max_size.height = LengthPercentageAuto::auto();
    }
    let (columns, column_names) = template(css.get("gridTemplateColumns"), Axis::X);
    let (rows, row_names) = template(css.get("gridTemplateRows"), Axis::Y);
    let place = |name: &str| GridPlacement::from_str(css.get(name)).unwrap_or(GridPlacement::Auto);
    Style {
        display,
        size,
        min_size,
        max_size,
        overflow,
        box_sizing: if css.get("boxSizing") == "border-box" { BoxSizing::BorderBox } else { BoxSizing::ContentBox },
        float: match css.get("float") {
            "left" | "inline-start" => Float::Left,
            "right" | "inline-end" => Float::Right,
            _ => Float::None,
        },
        clear: match css.get("clear") {
            "left" | "inline-start" => Clear::Left,
            "right" | "inline-end" => Clear::Right,
            "both" => Clear::Both,
            _ => Clear::None,
        },
        position: match css.get("position") {
            "relative" => Position::Relative,
            "absolute" => Position::Absolute,
            "sticky" => Position::Sticky,
            _ => Position::Static,
        },
        inset: Rect {
            left: length_auto(css.get("left"), Axis::X, Rounding::Size, ex),
            right: length_auto(css.get("right"), Axis::X, Rounding::Size, ex),
            top: length_auto(css.get("top"), Axis::Y, Rounding::Size, ex),
            bottom: length_auto(css.get("bottom"), Axis::Y, Rounding::Size, ex),
        },
        margin: Rect {
            left: margin(css.get("marginLeft"), Axis::X, ex),
            right: margin(css.get("marginRight"), Axis::X, ex),
            top: margin(css.get("marginTop"), Axis::Y, ex),
            bottom: margin(css.get("marginBottom"), Axis::Y, ex),
        },
        padding: Rect {
            left: space(css.get("paddingLeft"), Axis::X, ex),
            right: space(css.get("paddingRight"), Axis::X, ex),
            top: space(css.get("paddingTop"), Axis::Y, ex),
            bottom: space(css.get("paddingBottom"), Axis::Y, ex),
        },
        gap: Size { width: space(css.get("columnGap"), Axis::X, ex), height: space(css.get("rowGap"), Axis::Y, ex) },
        text_align: match css.get("textAlign") {
            "-webkit-center" | "-moz-center" => TextAlign::LegacyCenter,
            "-webkit-right" | "-moz-right" => TextAlign::LegacyRight,
            _ => TextAlign::Auto,
        },
        align_items: align_items(css.get("alignItems")).unwrap_or_default(),
        align_self: align_items(css.get("alignSelf")),
        justify_items: align_items(css.get("justifyItems")).unwrap_or_default(),
        justify_self: align_items(css.get("justifySelf")),
        align_content: AlignContent::from_str(&alignment(css.get("alignContent"))).unwrap_or_default(),
        justify_content: JustifyContent::from_str(&alignment(css.get("justifyContent"))).unwrap_or_default(),
        flex_direction: match css.get("flexDirection") {
            "row-reverse" => FlexDirection::RowReverse,
            "column" => FlexDirection::Column,
            "column-reverse" => FlexDirection::ColumnReverse,
            _ => FlexDirection::Row,
        },
        flex_wrap: FlexWrap::from_str(css.get("flexWrap")).unwrap_or(FlexWrap::NoWrap),
        flex_basis: dimension(css.get("flexBasis"), main_axis, ex),
        flex_grow: css.get("flexGrow").parse().unwrap_or(0.0),
        flex_shrink: css.get("flexShrink").parse().unwrap_or(1.0),
        grid_template_columns: columns.into(),
        grid_template_rows: rows.into(),
        grid_template_column_names: column_names.into_iter().map(Into::into).collect(),
        grid_template_row_names: row_names.into_iter().map(Into::into).collect(),
        grid_template_areas: areas(css.get("gridTemplateAreas")),
        grid_auto_columns: auto_tracks(css.get("gridAutoColumns"), Axis::X).into(),
        grid_auto_rows: auto_tracks(css.get("gridAutoRows"), Axis::Y).into(),
        grid_auto_flow: GridAutoFlow::from_str(css.get("gridAutoFlow")).unwrap_or_default(),
        grid_column: Line { start: place("gridColumnStart"), end: place("gridColumnEnd") },
        grid_row: Line { start: place("gridRowStart"), end: place("gridRowEnd") },
        ..Style::default()
    }
}

/// Whether a width limit is that of the contents: `max-content` or `fit-content`.
/// Taffy has no such limits, so they are measured; see `Boxes::widen`.
pub fn limited_by_contents(css: &Css, limit: &str) -> bool {
    matches!(css.get(limit), "max-content" | "fit-content")
}

/// The width that a table cell asks for its column.  Its words may need more.
pub fn column_width(css: &Css, ex: &mut Expressions) -> Option<TrackSizingFunction> {
    let max = match length(css.get("width"), Axis::X, Rounding::Size, ex) {
        Length::Cells(n) if n > 0.0 => LengthPercentage::length(n),
        Length::Percent(p) if p > 0.0 => LengthPercentage::percent(p),
        _ => return None,
    };
    Some(minmax(MinTrackSizingFunction::MIN_CONTENT, max.into()))
}

fn margin(css: &str, axis: Axis, ex: &mut Expressions) -> LengthPercentageAuto {
    match css {
        "" => LengthPercentageAuto::length(0.0),
        "auto" => LengthPercentageAuto::auto(),
        // Moving up over other text would hide it.
        _ if axis == Axis::Y && css.starts_with('-') => LengthPercentageAuto::length(0.0),
        _ => length_auto(css, axis, Rounding::Space, ex),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn eval(css: &str, basis: f32) -> Option<f32> {
        let mut parser = Parser { rest: css, axis: Axis::X, depth: 0 };
        parser.sum().filter(|_| parser.rest.trim().is_empty()).map(|e| e.eval(basis))
    }

    #[test]
    fn expressions() {
        assert_eq!(eval("calc(50% - 10px)", 80.0), Some(39.0));
        assert_eq!(eval("min(100%, 300px)", 80.0), Some(30.0));
        assert_eq!(eval("clamp(100px, 50%, 300px)", 80.0), Some(30.0));
        assert_eq!(eval("calc((100% - 2 * 20px) / 3)", 34.0), Some(10.0));
        assert_eq!(eval("calc(-1e1px + 100%)", 5.0), Some(4.0));
        assert_eq!(eval("calc(0.02px + round(100% + 2px, 10px))", 80.0), Some(80.002));
        assert_eq!(eval("calc(1px", 5.0), None);
        assert_eq!(eval(&"(".repeat(100_000), 5.0), None);
    }

    #[test]
    fn spacing_keeps_words_apart_but_not_lines() {
        assert_eq!(cells(4.0, Axis::X, Rounding::Space), 1.0);
        assert_eq!(cells(1.0, Axis::X, Rounding::Space), 0.0);
        assert_eq!(cells(10.0, Axis::Y, Rounding::Space), 0.0);
        assert_eq!(cells(16.0, Axis::Y, Rounding::Space), 1.0);
    }

    #[test]
    fn grid_values() {
        assert_eq!(tracks("[a] 200px minmax(0px, 1fr) 15.5px", Axis::X), "[a] 20px minmax(auto, 1fr) 1.55px");
        assert_eq!(template("200px repeat(2, 1fr)", Axis::X).0.len(), 2);
        let areas = areas(r#""head head" "side main""#).unwrap();
        assert_eq!((areas.column_count, areas.row_count, areas.areas.len()), (2, 2, 3));
    }

    #[test]
    fn invisible_borders() {
        let css = |colour: &str| {
            let map: serde_json::Value = serde_json::json!({
                "borderTopWidth": "1px", "borderTopStyle": "solid", "borderTopColor": colour});
            serde_json::from_value::<Css>(map).unwrap()
        };
        let white = [255.0; 3];
        assert_eq!(borders(&css("rgb(200, 200, 200)"), white), [false, false, true, false]);
        assert_eq!(borders(&css("rgb(255, 255, 255)"), white), [false; 4]);
        assert_eq!(borders(&css("rgba(0, 0, 0, 0)"), white), [false; 4]);
    }
}
