// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later
// Runs inside the page: records its visible content and computed styles for the
// layout program (layout/src/snapshot.rs describes the format).  Changes nothing,
// except that an attribute on <html> is set for a moment; see step 2.
if (!document.body) return JSON.stringify({styles: [], nodes: [], links: [], anchors: {}, target: -1,
  token: String(performance.timeOrigin), title: document.title, url: location.href});

const root = document.documentElement, base = location.href.split('#')[0];
const nodes = [], links = [], kept = [], indexOf = new Map();
const clean = s => (s || '').replace(/\s+/g, ' ').trim();
// The text inside an element, even if hidden, but not that of its scripts and styles.
// Goes through the children itself: a TreeWalker of Servo leaves an element without any.
const texts = n => n.nodeType === 3 ? n.data :
      /^(style|script|template|noscript)$/.test(n.localName) ? '' : Array.from(n.childNodes, texts).join('');
const words = e => clean(texts(e));

// Form controls ------------------------------------------------------------

// They keep the same id for as long as the document lives; act.js uses it.
if (!window.__servo) Object.defineProperty(window, '__servo', {value: {els: [], ids: new WeakMap()}});
const isButton = e => e.localName === 'button' || e.localName === 'summary' ||
      (e.getAttribute('role') === 'button' && !(e.localName === 'a' && e.hasAttribute('href')));
const TEXTUAL = /^(text|search|email|url|tel|number|password|date|time|datetime-local|month|week|color|range)$/;
const typing = e => e.localName === 'textarea' || (e.localName === 'input' && TEXTUAL.test(e.type));

function kindOf(e) {
  if (e.localName === 'select') return 'select';
  if (e.localName === 'textarea') return e.getBoundingClientRect().height > 50 ? 'area' : 'text';
  if (e.type === 'checkbox') return 'check';
  if (/^(file|radio|password)$/.test(e.type)) return e.type;
  return /^(submit|button|reset|image)$/.test(e.type) ? 'button' : 'text';
}

function control(e, kind) {
  const {els, ids} = window.__servo;
  if (!ids.has(e)) ids.set(e, els.push(e) - 1);
  const f = {id: ids.get(e), kind, disabled: !!e.disabled || e.getAttribute('aria-disabled') === 'true',
             label: clean(e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].textContent) ||
                          e.placeholder || e.title || e.name || (kind === 'button' && words(e)) || e.type || kind).slice(0, 60)};
  if (kind === 'button' && e.localName === 'input')
    f.label = clean(e.value || e.alt || {submit: 'Submit', reset: 'Reset'}[e.type] || f.label);
  if (kind === 'text' || kind === 'area') f.value = e.value.replace(/\r\n/g, '\n');
  if (kind === 'password') f.length = e.value.length;
  if (kind === 'check' || kind === 'radio') f.checked = e.checked;
  if (typing(e)) {
    // A field without a visible label shows its name.
    f.placeholder = clean(e.placeholder) || (e.labels && e.labels.length ? '' : clean(e.getAttribute('aria-label') || e.title));
    f.size = e.size || e.cols || 20;
    // Typing in the only text field of a form, as in a search box, also submits it.
    f.single = !e.form || [...e.form.elements].filter(x => typing(x) && x.getClientRects().length).length === 1;
  }
  if (kind === 'select') {
    f.multiple = e.multiple;
    f.options = Array.from(e.options, o => clean(o.label || o.textContent));
    f.selected = Array.from(e.options, (o, i) => o.selected ? i : -1).filter(i => i >= 0);
  }
  return links.push(f) - 1;
}

// Lists --------------------------------------------------------------------

const ordinals = new WeakMap();
function marker(li, type) {
  if (type === 'none') return null;
  if (!/decimal|alpha|latin|roman|greek/.test(type)) return '\u2022';
  if (!ordinals.has(li)) {
    const list = li.parentElement;
    let n = parseInt(list.getAttribute('start')) || 1;
    for (const x of list.children) if (x.localName === 'li') {
      if (x.hasAttribute('value')) n = parseInt(x.getAttribute('value')) || n;
      ordinals.set(x, n++);
    }
  }
  return ordinals.has(li) ? ordinals.get(li) + '.' : '\u2022';
}

// 1. Collect what can be seen, in document order.  Everything in `styled` still
// needs its style, which step 2 reads.

const SKIP = /^(script|style|noscript|template|title|head|link|meta|iframe|object|embed|video|audio|canvas|svg|img|picture)$/;
// Menus and panels are often parked beside the window until they are needed, and names
// of icons are shrunk to a dot that only screen readers find; see `shows` for those.
const unseen = (e, s) => {
  const r = e.getBoundingClientRect(), clip = /^rect\((.*)\)$/.exec(s.clip);
  if (clip) {
    const [top, right, bottom, left] = clip[1].split(/[ ,]+/).map(parseFloat);
    if (right - left <= 2 || bottom - top <= 2) return true;
  }
  if (/^inset\((50|100)%\)$/.test(s.clipPath)) return true;
  return r.width <= 2 && r.height <= 2 && s.overflowX !== 'visible' || r.width > 0 && r.height > 0 && (r.right <= 0 || r.left >= innerWidth || r.bottom + scrollY <= 0);
};
// Text that the style sheet adds, such as separators; not decorations or icon fonts.
function generated(e, which) {
  const s = getComputedStyle(e, which), m = /^"((?:[^"\\]|\\.)*)"$/.exec(s.content);
  if (!m || !m[1].trim() || s.display === 'none' || s.opacity === '0' || s.visibility !== 'visible' ||
      /^(absolute|fixed)$/.test(s.position)) return '';
  return m[1].replace(/\\(.)/g, '$1').replace(/[\ue000-\uf8ff]|[\u{f0000}-\u{10ffff}]/gu, '');
}
// Elements whose size decides about styles inside them (@container), by nesting level.
const containers = [];
// The directions in which an element hides none of its contents, though it is set to hide
// what exceeds it.  There, what only our letters make too large has to be shown.
const HIDES = /^(hidden|clip)$/, whole = new Map();
const hidesNothing = (e, s) => [
  HIDES.test(s.overflowX) && e.clientWidth > 0 && e.scrollWidth <= e.clientWidth && 'overflowX',
  HIDES.test(s.overflowY) && e.clientHeight > 0 && e.scrollHeight <= e.clientHeight && 'overflowY'].filter(Boolean);
const todo = [[document.body, -1, -1, 'block', 0]];
const shows = [];       // For each link or button: [node index, element, whether text was seen in it].
while (todo.length) {
  const [n, parent, holder, outer, level] = todo.pop();
  if (n.nodeType === 3) {
    if (!n.data) continue;
    nodes.push([parent, n.data]);
    if (holder >= 0 && n.data.trim() && getComputedStyle(n.parentElement || document.body).visibility === 'visible')
      for (let h = holder; h >= 0; h = shows[h].outer) shows[h].seen = true;
    continue;
  }
  const s = getComputedStyle(n), display = s.display;
  if (display === 'none' || s.opacity === '0') continue;
  if (/^(absolute|fixed)$/.test(s.position) && unseen(n, s)) continue;
  const traits = {}, index = nodes.length, name = n.localName;
  let held = holder;
  nodes.push([parent, 0, traits]);
  kept.push([index, s, display, outer, level]);
  indexOf.set(n, index);
  const fits = hidesNothing(n, s);
  if (fits.length) whole.set(index, fits);
  if (name === 'br') { traits.br = true; continue; }
  if (name === 'hr') { traits.hr = true; continue; }
  if (/^(input|textarea|select)$/.test(name)) {
    if (s.visibility !== 'visible') { nodes.pop(); kept.pop(); continue; }
    traits.control = true;
    traits.link = control(n, kindOf(n));
    if (holder >= 0) for (let h = holder; h >= 0; h = shows[h].outer) shows[h].seen = true;
    continue;
  }
  // Hidden text is recorded because it still takes its room.
  const visible = s.visibility === 'visible';
  if (!visible) traits.hidden = true;
  // Turned upside down; its children, turned once more, are then upright in reverse order.
  if (/^matrix\([\d.e-]+, 0, 0, -/.test(s.transform) && !s.transform.startsWith('matrix(-')) traits.flipped = true;
  if (name === 'a' && typeof n.href === 'string' && n.hasAttribute('href')) {
    traits.link = links.push(n.href) - 1;
    held = shows.push({index, e: n, outer: holder, seen: false, visible}) - 1;
  } else if (isButton(n)) {
    traits.button = true;
    traits.link = control(n, 'button');
    held = shows.push({index, e: n, outer: holder, seen: false, visible}) - 1;
  }
  if (/^h[1-6]$/.test(name)) traits.heading = true;
  if (display === 'list-item' && visible) {
    const m = marker(n, s.listStyleType);
    if (m) traits.marker = m;
  }
  if (name === 'td' || name === 'th') {
    if (n.colSpan > 1 || n.rowSpan > 1) traits.span = [n.colSpan, Math.max(1, n.rowSpan)];
  }
  const closed = name === 'details' && !n.open;
  let summary = !closed;
  const inside = [];
  let within = level;
  if (/size/.test(s.containerType) && !/^(contents|inline)$/.test(display)) {
    (containers[level] ||= []).push(n);
    within++;
  }
  // An element without a box leaves its place in a flex or grid container to its children.
  const container = display === 'contents' ? outer : display;
  for (const c of n.childNodes) {
    if (c.nodeType === 3 ? closed : c.nodeType !== 1 || SKIP.test(c.localName)) continue;
    if (closed && (summary || c.localName !== 'summary')) continue;
    if (closed) summary = true;
    inside.push([c, index, held, container, within]);
  }
  if (visible && !closed) {
    const before = generated(n, '::before'), after = generated(n, '::after');
    if (after) todo.push([document.createTextNode(after), index, -1, container]);
    if (before) inside.unshift([document.createTextNode(before), index, -1, container]);
  }
  while (inside.length) todo.push(inside.pop());
}
// Whether a browser would show something of an element without text.
const drawn = e => {
  const r = e.getBoundingClientRect();
  return r.width > 0 && r.height > 0 || !!e.querySelector('svg, img, picture, canvas');
};
// Links and buttons showing only an icon get their description instead.
for (const {index, e, seen, visible} of shows) {
  if (seen || !visible) continue;
  const image = e.querySelector('img[alt], svg title');
  const text = clean(e.getAttribute('aria-label') || e.title || (image && (image.alt || image.textContent)) || words(e))
        .replace(/ *[[(].*[\])]$/, '');       // drop "[Alt+Shift+f]"
  if (text) nodes[index][2].label = text.length > 24 ? text.slice(0, 23) + '\u2026' : text;
  // A button that nothing names, such as the arrow of a menu, can still be pressed.
  else if (nodes[index][2].button && drawn(e)) nodes[index][2].label = '\u00b7';
}

// 2. Read the styles.  Browsers report finished sizes such as "382px" for an element
// with a box, and what the page asked for, such as "50%", for one without.  The layout
// needs the latter, so cell.css removes all boxes while this attribute is set.  Nothing
// is drawn meanwhile, and the browser's own layout is as before afterwards.
//
// Styles that depend on the size of a container (@container) need its box.  So the styles
// are read by nesting level, and the containers of the levels above have a box of the
// size that they had.

const four = f => ['Top', 'Right', 'Bottom', 'Left'].map(f);
const TEXT = {fontWeight: '400', whiteSpace: 'normal', textAlign: 'start', backgroundColor: 'rgba(0, 0, 0, 0)'};
const INLINE = Object.fromEntries(['margin', 'padding'].flatMap(p => [[p + 'Left', '0px'], [p + 'Right', '0px']]));
const BOX = {width: 'auto', height: 'auto', minWidth: 'auto', minHeight: 'auto', maxWidth: 'none', maxHeight: 'none',
             boxSizing: 'content-box', position: 'static', float: 'none', clear: 'none', overflowX: 'visible', overflowY: 'visible',
             ...Object.fromEntries(['margin', 'padding'].flatMap(p => four(d => [p + d, '0px'])))};
const FRAME = Object.fromEntries(['Style', 'Width', 'Color'].flatMap(p => four(d => ['border' + d + p, null])));
const PLACED = {top: 'auto', right: 'auto', bottom: 'auto', left: 'auto', zIndex: 'auto'};
const GAPS = {rowGap: 'normal', columnGap: 'normal', alignItems: 'normal', alignContent: 'normal', justifyContent: 'normal', justifyItems: 'normal'};
const FLEX = {...GAPS, flexDirection: 'row', flexWrap: 'nowrap'};
const GRID = {...GAPS, gridTemplateColumns: 'none', gridTemplateRows: 'none', gridTemplateAreas: 'none',
              gridAutoColumns: 'auto', gridAutoRows: 'auto', gridAutoFlow: 'row'};
const ITEM = {alignSelf: 'auto', justifySelf: 'auto', order: '0'};
const FLEX_ITEM = {...ITEM, flexGrow: '0', flexShrink: '1', flexBasis: 'auto'};
const GRID_ITEM = {...ITEM, gridColumnStart: 'auto', gridColumnEnd: 'auto', gridRowStart: 'auto', gridRowEnd: 'auto'};

const styles = [], numbers = new Map(), boxed = [];
const inner = e => {
  const s = getComputedStyle(e), px = (...names) => names.reduce((sum, name) => sum + (parseFloat(s[name]) || 0), 0);
  const edges = s.boxSizing === 'border-box';
  return [px('width') - (edges ? px('paddingLeft', 'paddingRight', 'borderLeftWidth', 'borderRightWidth') : 0),
          px('height') - (edges ? px('paddingTop', 'paddingBottom', 'borderTopWidth', 'borderBottomWidth') : 0)];
};
const sizes = containers.map(level => level.map(inner));
const levels = Array.from({length: containers.length + 1}, () => []);
for (const k of kept) levels[k[4]].push(k);
root.setAttribute('x-cells-measure', '');
try {
  for (const [level, members] of levels.entries()) {
    if (level) containers[level - 1].forEach((e, i) => {
      boxed.push([e, e.hasAttribute('style')]);
      e.setAttribute('x-cells-box', '');
      sizes[level - 1][i].forEach((n, axis) => e.style.setProperty('--x-cells-' + 'wh'[axis], n + 'px'));
    });
    for (const [index, s, display, outer] of members) {
      const css = display === 'block' ? {} : {display};
      const read = table => { for (const p in table) { const v = s[p]; if (v && v !== table[p]) css[p] = v; } };
      read(TEXT);
      if (display === 'inline' && !nodes[index][2].control) {
        read(INLINE);
        const p = s.position, f = s.float;
        if (p !== 'static') { css.position = p; if (p !== 'relative') { read(BOX); read(PLACED); } }
        if (f && f !== 'none') { css.float = f; read(BOX); }
      } else {
        read(BOX);
        if (css.position) read(PLACED);
        if (['Top', 'Right', 'Bottom', 'Left'].some(d => s['border' + d + 'Style'] !== 'none')) read(FRAME);
        if (/flex/.test(display)) read(FLEX);
        if (/grid/.test(display)) read(GRID);
      }
      // `auto` differs from `visible` in that floats stay inside, as they do here.
      for (const p of whole.get(index) || []) if (css[p]) css[p] = 'auto';
      if (/flex/.test(outer)) read(FLEX_ITEM);
      if (/grid/.test(outer)) read(GRID_ITEM);
      const key = JSON.stringify(css);
      if (!numbers.has(key)) numbers.set(key, styles.push(css) - 1);
      nodes[index][1] = numbers.get(key);
    }
  }
} finally {
  for (const [e, styled] of boxed) {
    e.removeAttribute('x-cells-box');
    e.style.removeProperty('--x-cells-w');
    e.style.removeProperty('--x-cells-h');
    // Chrome leaves an empty attribute unless it is read first.
    if (!styled && e.getAttribute('style') !== null) e.removeAttribute('style');
  }
  root.removeAttribute('x-cells-measure');
}

// 3. In-page links: which node does each #fragment point at?
const locate = id => {
  try { id = decodeURIComponent(id); } catch (_) {}
  let e = document.getElementById(id) || document.getElementsByName(id)[0];
  // An empty or hidden target stands for what follows it.
  for (let steps = 0; e && steps < 50; steps++) {
    if (indexOf.has(e)) return indexOf.get(e);
    e = e.nextElementSibling || e.parentElement;
  }
  return -1;
};
const anchors = {};
for (const h of new Set(links.filter(l => typeof l === 'string'))) {
  const k = h.indexOf('#');
  if (k > 0 && h.slice(0, k) === base && k + 1 < h.length) anchors[h] = locate(h.slice(k + 1));
}
return JSON.stringify({styles, nodes, links, anchors, target: location.hash.length > 1 ? locate(location.hash.slice(1)) : -1,
                       token: String(performance.timeOrigin), title: document.title, url: location.href});
