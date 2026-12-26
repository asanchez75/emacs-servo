// Runs inside the page (WebDriver execute/sync).  Measures where every word
// landed, then puts the page's own text nodes back untouched.
const CW = 10, CH = 20, base = location.href.split('#')[0];
const links = [], memo = new Map();
const WIDE = /[\u1100-\u115f\u2e80-\u303e\u3041-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]|\p{Emoji_Presentation}|[\u{20000}-\u{3fffd}]/u;
const seg = typeof Intl !== 'undefined' && Intl.Segmenter ? new Intl.Segmenter() : null;
const chars = s => seg ? Array.from(seg.segment(s), x => x.segment) : [...s];

// Form controls keep the same id for as long as the document lives.
if (!window.__servo) Object.defineProperty(window, '__servo', {value: {els: [], ids: new WeakMap()}});
const isButton = e => e.localName === 'button' || e.localName === 'summary' ||
      (e.getAttribute('role') === 'button' && !(e.localName === 'a' && e.hasAttribute('href')));
const clean = s => (s || '').replace(/\s+/g, ' ').trim();
const cells = s => chars(s).reduce((n, c) => n + (WIDE.test(c) ? 2 : 1), 0);
const TEXTUAL = /^(text|search|email|url|tel|number|password|date|time|datetime-local|month|week|color|range)$/;
const typing = e => e.localName === 'textarea' || (e.localName === 'input' && TEXTUAL.test(e.type));
function control(e, kind) {
  const {els, ids} = window.__servo;
  if (!ids.has(e)) ids.set(e, els.push(e) - 1);
  const f = {id: ids.get(e), kind, disabled: !!e.disabled || e.getAttribute('aria-disabled') === 'true',
             label: clean(e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].textContent) ||
                          e.placeholder || e.title || e.name || (kind === 'button' && e.textContent) || e.type || kind).slice(0, 60)};
  if (kind === 'text' || kind === 'area') f.value = e.value.replace(/\r\n/g, '\n');
  if (kind === 'select') {
    f.multiple = e.multiple;
    f.options = Array.from(e.options, o => clean(o.label || o.textContent));
    f.selected = Array.from(e.options, (o, i) => o.selected ? i : -1).filter(i => i >= 0);
  }
  // Typing in the only text field of a form, as in a search box, also submits it.
  if (typing(e)) f.single = !e.form || [...e.form.elements].filter(x => typing(x) && x.getClientRects().length).length === 1;
  return links.push(f) - 1;
}

function info(e) {
  if (!e || e === document.documentElement)
    return {shown: true, visible: true, clip: [-1e9, -1e9, 1e9, 1e9], link: -1, bold: false, head: false};
  if (memo.has(e)) return memo.get(e);
  const p = info(e.parentElement), s = getComputedStyle(e);
  let clip = p.clip, link = p.link;
  if (e !== document.body && s.overflowX !== 'visible' && s.display !== 'inline') {
    const r = e.getBoundingClientRect(), X = scrollX, Y = scrollY;
    clip = [Math.max(clip[0], r.left + X), Math.max(clip[1], r.top + Y),
            Math.min(clip[2], r.right + X), Math.min(clip[3], r.bottom + Y)];
  }
  if (e.localName === 'a' && typeof e.href === 'string' && e.hasAttribute('href')) link = links.push(e.href) - 1;
  else if (isButton(e)) link = control(e, 'button');
  const o = {shown: p.shown && s.display !== 'none' && s.opacity !== '0', visible: s.visibility === 'visible',
             clip, link, bold: parseInt(s.fontWeight) >= 600,
             button: isButton(e) || (p.button && link === p.link), head: p.head || /^h[1-6]$/.test(e.localName)};
  memo.set(e, o);
  return o;
}

if (!document.body) return JSON.stringify({items: [], links: [], anchors: {}, target: -1, title: document.title, url: location.href});

// 1. Collect visible text and form controls before changing anything.
const nodes = [], controls = [], buttons = [], tw = document.createTreeWalker(document.body, 5);
for (let n; (n = tw.nextNode());) {
  if (n.nodeType === 1) {
    const input = /^(input|textarea|select)$/.test(n.localName);
    const link = n.localName === 'a' && n.hasAttribute('href');
    if ((!input && !link && !isButton(n)) || (input && n.type === 'hidden')) continue;
    const i = info(n);
    if (!i.shown || !i.visible) continue;
    if (!input) { buttons.push([n, i]); continue; }
    const t = n.type, kind = n.localName === 'select' ? 'select'
          : n.localName === 'textarea' ? (n.getBoundingClientRect().height > 50 ? 'area' : 'text')
          : t === 'checkbox' ? 'check' : t === 'file' || t === 'radio' || t === 'password' ? t
          : /^(submit|button|reset|image)$/.test(t) ? 'button' : 'text';
    controls.push([n, i, kind, control(n, kind)]);
    continue;
  }
  const pe = n.parentElement;
  if (!pe || /^(script|style|noscript|template|textarea|option|title)$/.test(pe.localName) || !n.data.trim()) continue;
  const i = info(pe);
  if (i.shown && i.visible) nodes.push([n, i]);
}

const out = [], words = [], undo = [];
try {
  // 2. Wrap every word in an element: Servo's Range rects are not usable.
  const wrap = (text, parent, i, sp) => {
    const e = document.createElement('x-w');
    e.textContent = text;
    if (WIDE.test(text)) e.className = 'wide';
    parent.append(e);
    words.push({e, text, i, sp});
  };
  for (const [n, i] of nodes) {
    const o = document.createElement('x-t');
    let sp = false;
    for (const p of n.data.split(/(\s+)/)) {
      if (!p) continue;
      if (!p.trim()) { o.append(p); sp = true; continue; }
      if (WIDE.test(p)) for (const c of chars(p)) { wrap(c, o, i, sp); sp = false; }
      else wrap(p, o, i, sp);
      sp = false;
    }
    n.replaceWith(o);
    undo.push([o, n]);
  }
  // 3. Words broken across lines are split into characters and measured again.
  const broken = new Set(words.filter(w => !w.e.className && w.e.getClientRects().length > 1));
  if (broken.size) {
    const all = words.splice(0);
    for (const w of all) {
      if (!broken.has(w)) { words.push(w); continue; }
      w.e.textContent = '';
      let sp = w.sp;
      for (const c of chars(w.text)) { wrap(c, w.e, w.i, sp); sp = false; }
    }
  }
  // 4. Measure.
  for (const w of words) {
    const r = w.e.getClientRects()[0];
    if (!r || r.width < 1) continue;
    const x = r.left + scrollX, y = r.top + scrollY + r.height / 2, c = w.i.clip;
    if (x < -1 || y < 0 || x + 1 < c[0] || x + r.width - 1 > c[2] || y < c[1] || y > c[3]) continue;
    w.at = out.length;
    out.push([Math.floor(y / CH), Math.max(0, Math.round(x / CW)), w.text, w.i.link,
              (w.i.bold ? 1 : 0) | (w.i.head ? 2 : 0) | (w.sp ? 4 : 0) | (w.i.button ? 32 : 0)]);
  }
  // 5. Draw controls as text as wide as the real thing.
  const wordCount = out.length;
  const fit = (s, w) => {
    if (cells(s) > w) { const cs = chars(s); while (cs.length && cells(cs.join('')) > w - 1) cs.pop(); s = cs.join('') + '\u2026'; }
    return s + ' '.repeat(Math.max(0, w - cells(s)));
  };
  const place = (e, i, top) => {
    const r = e.getBoundingClientRect(), c = i.clip, x = r.left + scrollX;
    const y = r.top + scrollY + (top ? CH / 2 : r.height / 2);
    if (r.width < 2 || r.height < 2 || x < -1 || y < 0 || x + 2 < c[0] || x + 2 > c[2] || y < c[1] || y > c[3]) return null;
    return [Math.floor(y / CH), Math.max(0, Math.round(x / CW)), Math.max(3, Math.round(r.width / CW))];
  };
  for (const [e, i, kind, link] of controls) {
    const at = place(e, i, kind === 'area');
    if (!at) continue;
    let w = at[2], text, flags = 8;
    if (kind === 'check') text = e.checked ? '[x]' : '[ ]';
    else if (kind === 'radio') text = e.checked ? '(\u2022)' : '( )';
    else if (kind === 'file') { text = '[file upload]'; flags |= 16; }
    else if (kind === 'button') {
      const t = clean(e.value || e.alt || {submit: 'Submit', reset: 'Reset'}[e.type] || links[link].label);
      w = Math.max(w, cells(t) + 2);
      text = '[' + fit(' '.repeat((w - 2 - cells(t)) >> 1) + t, w - 2) + ']';
      flags = 32;
    } else if (kind === 'select') {
      const t = links[link].selected.map(k => links[link].options[k]).join(', ');
      text = '[' + fit(t, Math.max(1, w - 3)) + '\u25be]';
    } else {
      let t = kind === 'password' ? '\u2022'.repeat(Math.min(e.value.length, w - 2)) : e.value.replace(/\r?\n/g, '\u21b5');
      if (!t && e.placeholder) { t = clean(e.placeholder); flags |= 16; }
      text = '[' + fit(t, w - 2) + ']';
    }
    if (links[link].disabled) flags |= 16;
    out.push([at[0], at[1], text, link, flags]);
  }
  // Buttons and links showing only an icon get their description instead.
  const spoken = new Set(out.map(o => o[3]));
  for (const [e, i] of buttons) {
    if (spoken.has(i.link)) continue;
    const at = place(e, i), link = typeof links[i.link] === 'string';
    const full = link ? clean(e.getAttribute('aria-label') || e.title || e.textContent) : links[i.link].label;
    const t = fit(full.replace(/ *[[(].*[\])]$/, ''), 24).trim();   // drop "[Alt+Shift+f]"
    if (at && t && t !== 'button') out.push([at[0], at[1], '[' + t + ']', i.link, link ? 0 : 32]);
  }
  // 6. In-page links: which item does each #fragment point at?
  var anchors = {};
  const shown = words.filter(w => w.at !== undefined);
  const locate = id => {
    let t = null;
    try { id = decodeURIComponent(id); } catch (_) {}
    t = document.getElementById(id) || document.getElementsByName(id)[0];
    if (!t) return -1;
    let lo = 0, hi = shown.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1, rel = t.compareDocumentPosition(shown[mid].e);
      if (rel & 4) hi = mid; else lo = mid + 1;   // 4: word is inside or after target
    }
    return lo < shown.length ? shown[lo].at : -1;
  };
  for (const h of new Set(links.filter(l => typeof l === 'string'))) {
    const k = h.indexOf('#');
    if (k > 0 && h.slice(0, k) === base && k + 1 < h.length) anchors[h] = locate(h.slice(k + 1));
  }
  var target = location.hash.length > 1 ? locate(location.hash.slice(1)) : -1;
  // 7. List markers and button brackets, only where there is free space for them.
  const used = new Map(), seen = new Set(), marks = [];
  for (const [r, c, t] of out) { if (!used.has(r)) used.set(r, []); used.get(r).push([c, c + cells(t)]); }
  const spans = new Map();
  for (const [r, c, t, l, f] of out.slice(0, wordCount)) {
    if (!(f & 32)) continue;
    const s = spans.get(l), end = c + cells(t);
    if (!s) spans.set(l, {r, a: c, b: end});
    else if (s.r !== r) s.r = -1;
    else { s.a = Math.min(s.a, c); s.b = Math.max(s.b, end); }
  }
  const free = (r, c) => !used.get(r).some(u => u[0] <= c && u[1] > c);
  for (const [l, s] of spans)
    if (s.r >= 0 && s.a > 0 && free(s.r, s.a - 1) && free(s.r, s.b))
      marks.push([s.r, s.a - 1, '[', l, 32], [s.r, s.b, ']', l, 32]);
  for (const w of shown) {
    const li = w.e.closest('li');
    if (!li || seen.has(li)) continue;
    for (let p = li; p; p = p.parentElement && p.parentElement.closest('li')) seen.add(p);
    const s = getComputedStyle(li);
    if (s.display !== 'list-item' || s.listStyleType === 'none') continue;
    let m = '\u2022';
    if (li.parentElement && li.parentElement.localName === 'ol') {
      const sib = [...li.parentElement.children].filter(x => x.localName === 'li');
      m = (parseInt(li.parentElement.getAttribute('start')) || 1) + sib.indexOf(li) + '.';
    }
    const [r, c] = out[w.at], at = c - m.length - 1;
    if (at >= 0 && !used.get(r).some(u => u[0] <= at + m.length && u[1] > at)) marks.push([r, at, m, -1, 0]);
  }
  out.push(...marks);
} finally {
  // 8. Restore the page exactly as it was.
  for (const [o, n] of undo) o.replaceWith(n);
}
return JSON.stringify({items: out, links, anchors, target, token: String(performance.timeOrigin), title: document.title, url: location.href});
