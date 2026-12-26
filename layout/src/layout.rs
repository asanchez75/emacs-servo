// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Placing the boxes: Taffy does blocks, flex, grid, floats and positioned boxes, and
//! asks for the size of text and form controls.

use crate::boxes::{Boxes, Kind, Node, TextAlign};
use crate::text::{self, Content, break_lines};
use taffy::prelude::*;
use taffy::style::{CalcHandle, Clear, Overflow};
use taffy::{
    BlockContext, CacheTree, CompactLength, ContentSlot, LayoutInput, LayoutOutput, OofCandidates, Point, RequestedAxis, RunMode,
    SizingMode, compute_block_layout, compute_cached_layout, compute_flexbox_layout, compute_grid_layout,
    compute_hidden_layout, compute_leaf_layout, compute_oof_layout, compute_root_layout, round_layout,
};

/// A length in cells; percentages count as nothing.
fn cells(value: LengthPercentage) -> f32 {
    let raw = value.into_raw();
    if raw.tag() == CompactLength::LENGTH_TAG { raw.value() } else { 0.0 }
}

impl Boxes {
    pub fn lay_out(&mut self, columns: u16) {
        self.flatten_bars(columns);
        self.widen(columns);
        let root = NodeId::from(self.root);
        self.nodes[self.root].style.size.width = Dimension::length(columns as f32);
        let space = Size { width: AvailableSpace::Definite(columns as f32), height: AvailableSpace::MaxContent };
        compute_root_layout(self, root, space);
        round_layout(self, root);
    }

    /// Show what is one row of things in a browser, such as a menu or a search box, in one
    /// line.  Its items have heights and spacing that centre them.  Rounded to whole lines,
    /// each by itself, these would put neighbours on different lines.
    fn flatten_bars(&mut self, columns: u16) {
        let mut todo = vec![self.root];
        while let Some(i) = todo.pop() {
            let style = &self.nodes[i].style;
            let row = style.display == Display::Flex
                && matches!(style.flex_direction, FlexDirection::Row | FlexDirection::RowReverse);
            if !row || !self.flatten(i, columns) {
                todo.extend(&self.nodes[i].children);
            }
        }
        self.nodes.iter_mut().for_each(|node| { node.cache.clear(); });
    }

    /// Remove the vertical spacing inside flex container `bar` if one line can hold it all.
    fn flatten(&mut self, bar: usize, columns: u16) -> bool {
        let Some(inside) = self.words_of_one_line(bar, columns) else { return false };
        let spacing = |s: &Style| (s.size.height, s.min_size.height, s.margin, s.padding);
        let before: Vec<_> = inside.iter().map(|&i| spacing(&self.nodes[i].style)).collect();
        for &i in &inside {
            let style = &mut self.nodes[i].style;
            if style.overflow.y == Overflow::Visible {
                style.size.height = Dimension::auto();
            }
            style.min_size.height = LengthPercentageAuto::auto();
            if i != bar {
                (style.margin.top, style.margin.bottom) = (zero(), zero());
                (style.padding.top, style.padding.bottom) = (zero(), zero());
            }
        }
        let style = &self.nodes[bar].style;
        let own = [style.border.top, style.border.bottom, style.padding.top, style.padding.bottom];
        let own: f32 = own.into_iter().map(cells).sum();
        let flat = self.content_size(bar, AvailableSpace::MaxContent).height - own <= 1.0;
        if !flat {
            for (&i, old) in inside.iter().zip(before) {
                let node = &mut self.nodes[i];
                (node.style.size.height, node.style.min_size.height, node.style.margin, node.style.padding) = old;
                node.cache.clear();
            }
        }
        flat
    }

    /// The boxes that decide the height of `bar`, unless they clearly need several lines.
    fn words_of_one_line(&self, bar: usize, columns: u16) -> Option<Vec<usize>> {
        const MOST: usize = 500;
        let (mut found, mut at, mut room) = (vec![bar], 0, columns);
        while let Some(&i) = found.get(at) {
            let node = &self.nodes[i];
            if found.len() > MOST || (i != bar && node.frame != [false; 4]) || node.style.item_is_table {
                return None;
            }
            if let Kind::Text { pieces, .. } = &node.kind {
                for piece in pieces {
                    room = room.checked_sub(piece.width)?;
                    if matches!(piece.content, Content::Break) {
                        return None;
                    }
                }
            }
            found.extend(node.children.iter().filter(|&&c| !self.nodes[c].style.position.is_out_of_flow()));
            at += 1;
        }
        Some(found)
    }

    /// Letters are wider here than the page expects, and a name may stand for an icon.  So
    /// a width given in pixels is no less than the longest word needs, as with heights.
    fn widen(&mut self, columns: u16) {
        // Contents come after the box they are in, so the innermost boxes are done first.
        for i in (0..self.nodes.len()).rev() {
            let node = &self.nodes[i];
            let (size, max) = (node.style.size.width, node.style.max_size.width);
            let fixed = |tag: usize| tag == CompactLength::LENGTH_TAG;
            let (has_size, has_max) = (fixed(size.into_raw().tag()), fixed(max.into_raw().tag()));
            if !(has_size || has_max) || !matches!(node.kind, Kind::Container) || node.style.overflow.x != Overflow::Visible {
                continue;
            }
            let style = &mut self.nodes[i].style;
            (style.size.width, style.max_size.width) = (Dimension::auto(), LengthPercentageAuto::auto());
            let mut least = self.content_size(i, AvailableSpace::MinContent).width.min(columns as f32);
            let node = &mut self.nodes[i];
            node.cache.clear();
            if has_max {
                node.style.max_size.width = LengthPercentageAuto::length(max.into_raw().value().max(least));
            } else {
                node.style.max_size.width = max;
            }
            if node.style.box_sizing == BoxSizing::ContentBox {
                let style = &node.style;
                least -= [style.padding.left, style.padding.right, style.border.left, style.border.right].into_iter().map(cells).sum::<f32>();
            }
            node.style.size.width = if has_size { Dimension::length(size.into_raw().value().max(least)) } else { size };
        }
    }

    /// The size that a box takes by itself.
    fn content_size(&mut self, index: usize, width: AvailableSpace) -> Size<f32> {
        let inputs = LayoutInput {
            known_dimensions: Size::NONE,
            parent_size: Size::NONE,
            available_space: Size { width, height: AvailableSpace::MaxContent },
            sizing_mode: SizingMode::InherentSize,
            axis: RequestedAxis::Both,
            run_mode: RunMode::ComputeSize,
            ..LayoutInput::HIDDEN
        };
        self.compute(NodeId::from(index), inputs, None).size
    }

    fn node(&self, id: NodeId) -> &Node {
        &self.nodes[usize::from(id)]
    }

    fn node_mut(&mut self, id: NodeId) -> &mut Node {
        &mut self.nodes[usize::from(id)]
    }

    fn compute(&mut self, id: NodeId, inputs: LayoutInput, floats: Option<&mut BlockContext<'_>>) -> LayoutOutput {
        if inputs.run_mode == RunMode::PerformHiddenLayout {
            return compute_hidden_layout(self, id);
        }
        compute_cached_layout(self, id, inputs, |tree, id, inputs| {
            let node = tree.node(id);
            let mut output = match (&node.kind, node.style.display) {
                (Kind::Text { .. }, _) => tree.compute_text(id, inputs, floats),
                (Kind::Control { natural, .. }, _) => {
                    let natural = Size { width: *natural as f32, height: 1.0 };
                    let mut output = compute_leaf_layout(
                        inputs,
                        &node.style,
                        |handle, basis| tree.expressions.resolve(handle, basis),
                        |known, _| known.unwrap_or(natural),
                    );
                    output.baselines.first = Some(1.0);
                    output
                }
                (_, Display::None) => compute_hidden_layout(tree, id),
                (_, Display::Block) => compute_block_layout(tree, id, inputs, floats),
                (_, Display::FlowRoot) => compute_block_layout(tree, id, inputs, None),
                (_, Display::Flex) => compute_flexbox_layout(tree, id, inputs),
                (_, Display::Grid) if node.style.item_is_table => tree.compute_table(id, inputs),
                (_, Display::Grid) => compute_grid_layout(tree, id, inputs),
            };
            if inputs.run_mode == RunMode::PerformLayout {
                compute_oof_layout(tree, id, &mut output);
            }
            output
        })
    }

    /// Unlike a grid, a table is never narrower than its contents.
    fn compute_table(&mut self, id: NodeId, inputs: LayoutInput) -> LayoutOutput {
        let style = &mut self.node_mut(id).style;
        // Its own width does not count for this measurement.
        let width = std::mem::replace(&mut style.size.width, Dimension::auto());
        let least = compute_grid_layout(
            self,
            id,
            LayoutInput {
                known_dimensions: Size::NONE,
                available_space: Size { width: AvailableSpace::MinContent, height: AvailableSpace::MaxContent },
                run_mode: RunMode::ComputeSize,
                ..inputs
            },
        );
        self.node_mut(id).style.size.width = width;
        let least = least.size.width;
        if inputs.known_dimensions.width.is_none_or(|w| w >= least) {
            let output = compute_grid_layout(self, id, inputs);
            if output.size.width >= least {
                return output;
            }
        }
        let known = Size { width: Some(least), ..inputs.known_dimensions };
        compute_grid_layout(self, id, LayoutInput { known_dimensions: known, ..inputs })
    }

    /// Lay out words and inline boxes in lines, beside any floats.
    fn compute_text(&mut self, id: NodeId, inputs: LayoutInput, floats: Option<&mut BlockContext<'_>>) -> LayoutOutput {
        let boxes = self.node(id).children.clone();
        // Taken out while the inline boxes are laid out, and put back at the end.
        let Kind::Text { pieces, align, .. } = &mut self.node_mut(id).kind else { return LayoutOutput::HIDDEN };
        let (mut pieces, align) = (std::mem::take(pieces), *align);

        let known = inputs.known_dimensions.width;
        let available = match (known, inputs.available_space.width) {
            (Some(width), _) | (None, AvailableSpace::Definite(width)) => width.max(0.0),
            (None, AvailableSpace::MaxContent) => f32::INFINITY,
            (None, AvailableSpace::MinContent) => 0.0,
        };
        let narrowest = known.is_none() && inputs.available_space.width == AvailableSpace::MinContent;

        let sizes: Vec<Size<f32>> = boxes.iter().map(|&b| self.measure_box(b, available, narrowest)).collect();
        for piece in &mut pieces {
            if let Content::Box(index) = piece.content {
                piece.width = sizes[index].width.round().clamp(0.0, 10_000.0) as u16;
            }
        }
        let heights: Vec<f32> = sizes.iter().map(|s| s.height).collect();
        // A box that shrinks to fit has at least room for its longest word.
        let available = match known {
            None if available.is_finite() => available.max(text::min_content(&pieces) as f32),
            _ => available,
        };
        let slot = |y: f32, height: f32, after: Option<usize>| match &floats {
            Some(floats) if floats.has_active_floats(y) => {
                // Beside a float with hardly any room left, go below it.
                let mut slot = floats.find_content_slot(y, height, Clear::None, after);
                while slot.width < 8.0 && slot.segment_id.is_some() {
                    slot = floats.find_content_slot(y, height, Clear::None, slot.segment_id);
                }
                slot
            }
            _ => ContentSlot { y, width: available, height: f32::INFINITY, ..Default::default() },
        };
        let mut lines = break_lines(&pieces, &heights, slot);
        let widest = lines.iter().map(|line| line.x + line.width as f32).fold(0.0, f32::max);
        let size = Size {
            width: known.unwrap_or(widest),
            height: inputs.known_dimensions.height.unwrap_or(lines.last().map_or(0.0, |line| line.y + line.height)),
        };
        let mut output = LayoutOutput::from_outer_size(size);
        output.baselines.first = lines.first().map(|line| line.y + line.height);

        if inputs.run_mode == RunMode::PerformLayout {
            let mut candidates = OofCandidates::new();
            for line in &mut lines {
                let room = if line.available.is_finite() { line.available } else { size.width };
                let shift = (room - line.width as f32).max(0.0);
                line.x += match align {
                    TextAlign::Start => 0.0,
                    TextAlign::Center => (shift / 2.0).floor(),
                    TextAlign::End => shift.floor(),
                };
                for fragment in &line.fragments {
                    if let Content::Box(index) = pieces[fragment.piece].content {
                        // Boxes stand on the line, as letters do.
                        let at = Point {
                            x: line.x + fragment.x as f32,
                            y: line.y + line.height - sizes[index].height,
                        };
                        let mut found = self.place_box(boxes[index], sizes[index], at);
                        candidates.append(&mut found);
                    }
                }
            }
            output.oof_candidates = candidates;
        }
        if let Kind::Text { pieces: p, lines: l, .. } = &mut self.node_mut(id).kind {
            *p = pieces;
            if inputs.run_mode == RunMode::PerformLayout {
                *l = lines;
            }
        }
        output
    }

    fn margins(&self, index: usize) -> Rect<f32> {
        let resolve = |m: LengthPercentageAuto| m.resolve_to_option(0.0, |h, b| self.expressions.resolve(h, b)).unwrap_or(0.0);
        self.nodes[index].style.margin.map(resolve)
    }

    /// The size, with margins, of an inline box that shrinks to fit `available` cells.
    fn measure_box(&mut self, index: usize, available: f32, narrowest: bool) -> Size<f32> {
        let margins = self.margins(index).sum_axes();
        let room = (available - margins.width).max(0.0);
        let parent = if available.is_finite() && !narrowest { Some(available) } else { None };
        let mut measure = |known: Option<f32>, width: AvailableSpace| {
            let inputs = LayoutInput {
                known_dimensions: Size { width: known, height: None },
                parent_size: Size { width: parent, height: None },
                available_space: Size { width, height: AvailableSpace::MaxContent },
                sizing_mode: SizingMode::InherentSize,
                axis: RequestedAxis::Both,
                run_mode: RunMode::ComputeSize,
                ..LayoutInput::HIDDEN
            };
            self.compute(NodeId::from(index), inputs, None).size
        };
        let size = if narrowest {
            measure(None, AvailableSpace::MinContent)
        } else {
            let natural = measure(None, AvailableSpace::MaxContent);
            if natural.width <= room + 0.01 {
                natural
            } else {
                let least = measure(None, AvailableSpace::MinContent).width;
                measure(Some(room.max(least).min(natural.width).floor()), AvailableSpace::Definite(room))
            }
        };
        size + margins
    }

    /// Lay out an inline box of the given outer size for good, with its margin corner at `at`.
    fn place_box(&mut self, index: usize, outer: Size<f32>, at: Point<f32>) -> OofCandidates {
        let margin = self.margins(index);
        let size = outer - margin.sum_axes();
        let id = NodeId::from(index);
        let known = size.map(Some);
        let mut output = self.compute(
            id,
            LayoutInput {
                known_dimensions: known,
                parent_size: known,
                available_space: size.map(AvailableSpace::Definite),
                sizing_mode: SizingMode::InherentSize,
                axis: RequestedAxis::Both,
                run_mode: RunMode::PerformLayout,
                ..LayoutInput::HIDDEN
            },
            None,
        );
        let location = Point { x: at.x + margin.left, y: at.y + margin.top };
        let style = &self.nodes[index].style;
        let layout = Layout {
            location,
            size: output.size,
            border: style.border.map(cells),
            padding: style.padding.map(cells),
            margin,
            ..Layout::with_order(0)
        };
        self.set_unrounded_layout(id, &layout);
        output.oof_candidates.translate(location);
        output.oof_candidates.take()
    }
}

// The interface through which Taffy sees the boxes ---------------------------

impl taffy::TraversePartialTree for Boxes {
    type ChildIter<'a> = std::iter::Map<std::slice::Iter<'a, usize>, fn(&usize) -> NodeId>;

    fn child_ids(&self, id: NodeId) -> Self::ChildIter<'_> {
        self.node(id).children.iter().map(|&i| NodeId::from(i))
    }

    fn child_count(&self, id: NodeId) -> usize {
        self.node(id).children.len()
    }

    fn get_child_id(&self, id: NodeId, index: usize) -> NodeId {
        NodeId::from(self.node(id).children[index])
    }
}

impl taffy::TraverseTree for Boxes {}

impl taffy::LayoutPartialTree for Boxes {
    type CustomIdent = String;
    type CoreContainerStyle<'a> = &'a Style;

    fn get_core_container_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn resolve_calc_value(&self, handle: CalcHandle, basis: f32) -> f32 {
        self.expressions.resolve(handle, basis)
    }

    fn set_unrounded_layout(&mut self, id: NodeId, layout: &Layout) {
        self.node_mut(id).unrounded = *layout;
    }

    fn compute_child_layout(&mut self, id: NodeId, inputs: LayoutInput) -> LayoutOutput {
        self.compute(id, inputs, None)
    }
}

impl taffy::LayoutContainingBlock for Boxes {
    type OofItemStyle<'a> = &'a Style;

    fn get_oof_item_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn clear_hoisted_children(&mut self, id: NodeId) {
        self.node_mut(id).hoisted.clear();
    }

    fn add_hoisted_children(&mut self, id: NodeId, hoisted: &[NodeId]) {
        self.node_mut(id).hoisted.extend_from_slice(hoisted);
    }
}

impl CacheTree for Boxes {
    fn cache_get(&self, id: NodeId, input: &LayoutInput) -> Option<LayoutOutput> {
        self.node(id).cache.get(input)
    }

    fn cache_store(&mut self, id: NodeId, input: &LayoutInput, output: LayoutOutput) {
        self.node_mut(id).cache.store(input, output);
    }

    fn cache_clear(&mut self, id: NodeId) {
        self.node_mut(id).cache.clear();
    }
}

impl taffy::LayoutBlockContainer for Boxes {
    type BlockContainerStyle<'a> = &'a Style;
    type BlockItemStyle<'a> = &'a Style;

    fn get_block_container_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn get_block_child_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn compute_block_child_layout(
        &mut self,
        id: NodeId,
        inputs: LayoutInput,
        floats: Option<&mut BlockContext<'_>>,
    ) -> LayoutOutput {
        self.compute(id, inputs, floats)
    }
}

impl taffy::LayoutFlexboxContainer for Boxes {
    type FlexboxContainerStyle<'a> = &'a Style;
    type FlexboxItemStyle<'a> = &'a Style;

    fn get_flexbox_container_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn get_flexbox_child_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }
}

impl taffy::LayoutGridContainer for Boxes {
    type GridContainerStyle<'a> = &'a Style;
    type GridItemStyle<'a> = &'a Style;

    fn get_grid_container_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }

    fn get_grid_child_style(&self, id: NodeId) -> &Style {
        &self.node(id).style
    }
}

impl taffy::RoundTree for Boxes {
    fn get_unrounded_layout(&self, id: NodeId) -> Layout {
        self.node(id).unrounded
    }

    fn set_final_layout(&mut self, id: NodeId, layout: &Layout) {
        self.node_mut(id).layout = *layout;
    }

    fn is_out_of_flow(&self, id: NodeId) -> bool {
        self.node(id).style.position.is_out_of_flow()
    }

    fn hoisted_child_count(&self, id: NodeId) -> usize {
        self.node(id).hoisted.len()
    }

    fn get_hoisted_child_id(&self, id: NodeId, index: usize) -> NodeId {
        self.node(id).hoisted[index]
    }
}
