// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later
// Runs inside the page: act on a form control found earlier by extract.js.
// Arguments: page token, control id, action, value.  Returns 'ok' or a reason.
const [token, id, action, value] = arguments;
const e = window.__servo && String(performance.timeOrigin) === token ? window.__servo.els[id] : null;
if (!e || !e.isConnected) return 'the page has changed, reload it with g';
if (e.disabled) return 'this control is disabled';
const fire = t => e.dispatchEvent(new Event(t, {bubbles: true}));
// Leaving the page from inside a WebDriver call can hang Servo, so do it after.
const soon = f => { setTimeout(f, 0); return 'ok'; };
const submits = x => /^(submit|image)$/.test(x.type || '');
const invalid = form => {
  if (!form || form.noValidate) return null;
  const bad = [...form.elements].find(x => x.willValidate && !x.checkValidity());
  return bad && 'please check the field "' + (bad.getAttribute('aria-label') || bad.placeholder || bad.name || bad.type) + '"';
};
const here = form => { if (form) form.removeAttribute('target'); };
switch (action) {
case 'set': {
  if (e.readOnly) return 'this field is read-only';
  e.focus();
  // The prototype's setter, so that frameworks such as React notice.
  const proto = e.localName === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
  Object.getOwnPropertyDescriptor(proto, 'value').set.call(e, value);
  fire('input'); fire('change');
  return e.value.replace(/\r\n/g, '\n') === value ? 'ok' : 'the field did not accept that value';
}
case 'select':
  [...e.options].forEach((o, i) => { o.selected = value.includes(i); });
  fire('input'); fire('change');
  return 'ok';
case 'click': {
  if (submits(e) && e.form) { const bad = !e.formNoValidate && invalid(e.form); if (bad) return bad; here(e.form); }
  return soon(() => {
    for (const t of ['mousedown', 'mouseup']) e.dispatchEvent(new MouseEvent(t, {bubbles: true, cancelable: true, view: window}));
    e.click();
  });
}
case 'enter': {
  const bad = invalid(e.form);
  if (bad) return bad;
  return soon(() => {
    const key = t => e.dispatchEvent(new KeyboardEvent(t, {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true}));
    if (key('keydown') && key('keypress') && e.form && e.isConnected) {
      here(e.form);
      e.form.requestSubmit([...e.form.elements].find(x => submits(x) && !x.disabled));
    }
    key('keyup');
  });
}
}
return 'unknown action';
