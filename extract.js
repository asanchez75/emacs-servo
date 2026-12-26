// Runs inside the page (WebDriver execute/sync).  Measures where every word
// landed, then puts the page's own text nodes back untouched.
const CW = 10, CH = 20, base = location.href.split('#')[0];
const links = [], memo = new Map();
const WIDE = /[\u1100-\u115f\u2e80-\u303e\u3041-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]|\p{Emoji_Presentation}|[\u{20000}-\u{3fffd}]/u;
const seg = typeof Intl !== 'undefined' && Intl.Segmenter ? new Intl.Segmenter() : null;
const chars = s => seg ? Array.from(seg.segment(s), x => x.segment) : [...s];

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
  const o = {shown: p.shown && s.display !== 'none' && s.opacity !== '0', visible: s.visibility === 'visible',
             clip, link, bold: parseInt(s.fontWeight) >= 600, head: p.head || /^h[1-6]$/.test(e.localName)};
  memo.set(e, o);
  return o;
}

if (!document.body) return JSON.stringify({items: [], links: [], anchors: {}, target: -1, title: document.title, url: location.href});

// 1. Collect visible text nodes before changing anything.
const nodes = [], tw = document.createTreeWalker(document.body, 4);
for (let n; (n = tw.nextNode());) {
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
              (w.i.bold ? 1 : 0) | (w.i.head ? 2 : 0) | (w.sp ? 4 : 0)]);
  }
  // 5. In-page links: which item does each #fragment point at?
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
  for (const h of new Set(links)) {
    const k = h.indexOf('#');
    if (k > 0 && h.slice(0, k) === base && k + 1 < h.length) anchors[h] = locate(h.slice(k + 1));
  }
  var target = location.hash.length > 1 ? locate(location.hash.slice(1)) : -1;
  // 6. List markers, only where there is free space for them.
  const used = new Map(), seen = new Set(), marks = [];
  for (const [r, c, t] of out) { if (!used.has(r)) used.set(r, []); used.get(r).push([c, c + t.length * (WIDE.test(t) ? 2 : 1)]); }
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
  // 7. Restore the page exactly as it was.
  for (const [o, n] of undo) o.replaceWith(n);
}
return JSON.stringify({items: out, links, anchors, target, title: document.title, url: location.href});
