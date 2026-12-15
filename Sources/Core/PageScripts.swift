import Foundation

// The page tools' scripts, run in a page an agent opened (the Mac's AgentPages.swift and AgentPageDevTools.swift, and
// Windows' AgentPagesWindows.swift, run them the same way): the library page_read and page_act use, and page_perf's and
// page_network's own. Each is a function body, run with the library (`wrap`) and its arguments as `__a`. Also
// page_perf's report, from what its scripts saw. Foundation only.

enum PageScripts {
    /// What page_read and page_act use, as `__S`: finding an element by selector or by the words it shows, naming it, a
    /// selector for it, the page's outline, and acting as a user would.
    static let library = #"""
    const __S = (() => {
      const norm = s => String(s || '').replace(/\s+/g, ' ').trim();
      const short = (s, n) => s.length > n ? s.slice(0, n - 1) + '…' : s;
      const visible = el => {
        if (!el || !el.getBoundingClientRect) return false;
        const r = el.getBoundingClientRect(), st = getComputedStyle(el);
        return (r.width > 0 || r.height > 0) && st.visibility !== 'hidden' && st.display !== 'none' && parseFloat(st.opacity || '1') > 0;
      };
      const isField = el => el.matches && el.matches('input, textarea, select, [contenteditable=""], [contenteditable=true], [role=textbox], [role=combobox]');
      const labelOf = el => {
        let t = '';
        if (el.labels && el.labels.length) t = norm(Array.from(el.labels).map(l => l.innerText).join(' '));
        if (!t) t = norm(el.getAttribute('aria-label'));
        const by = el.getAttribute('aria-labelledby');
        if (!t && by) t = norm(by.split(/\s+/).map(id => (document.getElementById(id) || {}).innerText || '').join(' '));
        if (!t && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
          t = norm(el.placeholder) || (['submit', 'button', 'reset'].includes(el.type) ? norm(el.value) : '') || norm(el.title) || norm(el.name);
        }
        if (!t && el.tagName === 'SELECT') t = norm(el.title) || norm(el.name);
        if (!t) t = norm(el.innerText || el.textContent) || norm(el.title) || norm(el.getAttribute('alt'));
        if (!t && el.tagName === 'IMG') t = norm(el.alt);
        return t;
      };
      const esc = s => (window.CSS && CSS.escape) ? CSS.escape(s) : String(s).replace(/[^a-zA-Z0-9_-]/g, c => '\\' + c);
      const unique = s => { try { return document.querySelectorAll(s).length === 1; } catch (e) { return false; } };
      const selectorFor = el => {
        if (el.id && unique('#' + esc(el.id))) return '#' + esc(el.id);
        const tag = el.tagName.toLowerCase();
        for (const a of ['data-testid', 'data-test', 'data-qa', 'name', 'aria-label', 'placeholder']) {
          const v = el.getAttribute(a);
          if (v) { const s = tag + '[' + a + '="' + v.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"]'; if (unique(s)) return s; }
        }
        if (tag === 'a' && el.getAttribute('href')) { const s = 'a[href="' + el.getAttribute('href').replace(/"/g, '\\"') + '"]'; if (unique(s)) return s; }
        const parts = [];
        let e = el;
        while (e && e.nodeType === 1 && e !== document.documentElement) {
          if (e !== el && e.id && unique('#' + esc(e.id))) { parts.unshift('#' + esc(e.id)); break; }
          let p = e.tagName.toLowerCase();
          const same = e.parentElement ? Array.from(e.parentElement.children).filter(c => c.tagName === e.tagName) : [];
          if (same.length > 1) p += ':nth-of-type(' + (same.indexOf(e) + 1) + ')';
          parts.unshift(p);
          if (unique(parts.join(' > '))) return parts.join(' > ');
          e = e.parentElement;
        }
        return parts.join(' > ');
      };
      const describe = el => {
        const tag = el.tagName.toLowerCase(), role = el.getAttribute('role');
        const kind = tag === 'input' ? 'input[' + (el.type || 'text') + ']' : tag;
        const l = labelOf(el);
        return kind + (role ? '[role=' + role + ']' : '') + (l ? ' "' + short(l, 60) + '"' : '') + ' (' + selectorFor(el) + ')';
      };
      const clickable = 'a[href], button, input[type=submit], input[type=button], input[type=reset], input[type=checkbox], input[type=radio], input[type=image], [role=button], [role=link], [role=menuitem], [role=tab], [role=checkbox], [role=radio], [role=option], [role=switch], summary, label, [onclick]';
      const fields = 'input:not([type=hidden]):not([type=submit]):not([type=button]):not([type=reset]):not([type=image]), textarea, select, [contenteditable=""], [contenteditable=true], [role=textbox], [role=combobox]';
      const byText = (text, kind) => {
        const want = norm(text).toLowerCase();
        const pool = Array.from(document.querySelectorAll(kind === 'field' ? fields : kind === 'select' ? 'select, [role=listbox], [role=combobox]' : clickable + ', ' + fields));
        const cands = pool.filter(visible).map(el => [el, labelOf(el).toLowerCase()]);
        const hit = cands.find(c => c[1] === want) || cands.filter(c => c[1].includes(want)).sort((a, b) => a[1].length - b[1].length)[0];
        if (hit) return hit[0];
        if (kind === 'field' || kind === 'select') {
          // A field next to the words: a label-like element saying them, then the first field after it.
          const lab = Array.from(document.querySelectorAll('label, span, div, p, td, th, dt')).filter(e => visible(e) && norm(e.innerText).toLowerCase() === want)[0];
          if (!lab) return null;
          const all = Array.from(document.querySelectorAll(kind === 'field' ? fields : 'select'));
          return all.find(f => visible(f) && (lab.compareDocumentPosition(f) & Node.DOCUMENT_POSITION_FOLLOWING)) || null;
        }
        // Any element showing the words: the smallest, or what it's in that can be clicked.
        const all = Array.from(document.querySelectorAll('body *')).filter(el => visible(el) && norm(el.innerText).toLowerCase().includes(want));
        const exact = all.filter(el => norm(el.innerText).toLowerCase() === want);
        const pick = (exact.length ? exact : all).sort((a, b) => norm(a.innerText).length - norm(b.innerText).length)[0];
        return pick ? (pick.closest(clickable) || pick) : null;
      };
      const find = (t, kind) => {
        if (t.selector) {
          let el;
          try { el = document.querySelector(t.selector); } catch (e) { throw new Error(JSON.stringify(t.selector) + " isn't a CSS selector (" + e.message + ')'); }
          if (!el) throw new Error('Nothing on the page matches ' + t.selector + '.');
          return el;
        }
        const el = byText(t.text, kind);
        if (!el) throw new Error('Nothing on the page shows "' + t.text + '"' + (kind === 'field' ? ' as a field, its label or its placeholder.' : '.'));
        return el;
      };
      const present = t => {
        if (t.selector) { let el; try { el = document.querySelector(t.selector); } catch (e) { throw new Error(JSON.stringify(t.selector) + " isn't a CSS selector (" + e.message + ')'); } return !!el && visible(el); }
        const want = norm(t.text).toLowerCase();
        return norm(document.body ? document.body.innerText : '').toLowerCase().includes(want);
      };
      const center = el => {
        el.scrollIntoView({ block: 'center', inline: 'center' });
        const r = el.getBoundingClientRect();
        return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
      };
      const mouse = (el, type, p, extra) => {
        const o = Object.assign({ bubbles: true, cancelable: true, composed: true, view: window, clientX: p.x, clientY: p.y, button: 0 }, extra || {});
        const E = type.startsWith('pointer') && window.PointerEvent ? PointerEvent : MouseEvent;
        if (E === PointerEvent) Object.assign(o, { pointerId: 1, pointerType: 'mouse', isPrimary: true });
        return el.dispatchEvent(new E(type, o));
      };
      const covered = (el, p) => {
        const top = document.elementFromPoint(p.x, p.y);
        return top && top !== el && !el.contains(top) && !top.contains(el) ? top : null;
      };
      const click = el => {
        if (el.disabled) throw new Error(describe(el) + ' is disabled.');
        const p = center(el);
        const over = covered(el, p);
        for (const t of ['pointerover', 'pointerenter', 'mouseover', 'pointerdown', 'mousedown']) mouse(el, t, p, { buttons: 1 });
        if (el.focus) el.focus({ preventScroll: true });
        for (const t of ['pointerup', 'mouseup']) mouse(el, t, p);
        el.click();
        return 'Clicked ' + describe(el) + (over ? '. Note: ' + describe(over) + ' is on top of it there, so a user would have clicked that instead' : '') + '.';
      };
      const setValue = (el, v) => {
        const proto = Object.getPrototypeOf(el);
        const d = Object.getOwnPropertyDescriptor(proto, 'value') || Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        if (d && d.set) d.set.call(el, v); else el.value = v;
      };
      const typed = (el, data) => {
        el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data }));
      };
      const fill = (el, v, submit) => {
        if (!isField(el)) {
          const inner = el.querySelector && el.querySelector(fields);
          if (!inner) throw new Error(describe(el) + " isn't a field you can type in.");
          el = inner;
        }
        if (el.disabled || el.readOnly) throw new Error(describe(el) + ' is ' + (el.disabled ? 'disabled' : 'read-only') + '.');
        if (el.tagName === 'SELECT') return select(el, v);
        el.scrollIntoView({ block: 'center' });
        if (el.focus) el.focus({ preventScroll: true });
        let said;
        if (el.type === 'checkbox' || el.type === 'radio') {
          const on = !['', 'false', '0', 'off', 'no', 'unchecked'].includes(String(v).toLowerCase());
          if (el.checked !== on) el.click();
          said = (on ? 'Checked ' : 'Unchecked ') + describe(el);
        } else if (el.isContentEditable) {
          el.textContent = v;
          typed(el, v);
          said = 'Filled ' + describe(el);
        } else {
          setValue(el, v);
          typed(el, v);
          el.dispatchEvent(new Event('change', { bubbles: true }));
          said = 'Filled ' + describe(el) + (el.value !== v && el.type !== 'file' ? ' (it now holds ' + JSON.stringify(el.value) + ')' : '');
        }
        if (submit) said += '. ' + submitFrom(el);
        return said + '.';
      };
      const submitFrom = el => {
        const form = el.form || (el.closest && el.closest('form'));
        if (!form) { press(el, 'Enter', 'Enter'); return 'It has no form, so pressed Enter in it'; }
        if (form.requestSubmit) form.requestSubmit(); else form.submit();
        return 'Submitted its form' + (form.id ? ' (#' + form.id + ')' : '');
      };
      const focusables = () => Array.from(document.querySelectorAll('a[href], button, input, select, textarea, [tabindex], [contenteditable=""], [contenteditable=true]'))
        .filter(e => !e.disabled && e.tabIndex >= 0 && visible(e));
      const press = (el, key, code, mods) => {
        if (el && el.focus && el !== document.activeElement) el.focus({ preventScroll: true });
        el = el || document.activeElement || document.body;
        const m = mods || [];
        const o = { key, code, bubbles: true, cancelable: true, composed: true,
          metaKey: m.includes('meta'), ctrlKey: m.includes('ctrl'), altKey: m.includes('alt'), shiftKey: m.includes('shift') };
        const chord = (o.metaKey || o.ctrlKey || o.altKey);
        const ok = el.dispatchEvent(new KeyboardEvent('keydown', o));
        const printable = key.length === 1;
        if (ok && (printable || key === 'Enter')) el.dispatchEvent(new KeyboardEvent('keypress', o));
        let did = '';
        if (ok && !chord) {
          const text = (el.tagName === 'INPUT' && !['checkbox', 'radio', 'submit', 'button'].includes(el.type)) || el.tagName === 'TEXTAREA';
          if (printable && text) {
            const s = el.selectionStart ?? el.value.length, e = el.selectionEnd ?? s;
            setValue(el, el.value.slice(0, s) + key + el.value.slice(e));
            try { el.setSelectionRange(s + 1, s + 1); } catch (x) {}
            typed(el, key);
          } else if (key === 'Backspace' && text) {
            const s = el.selectionStart ?? el.value.length, e = el.selectionEnd ?? s;
            const from = s === e ? Math.max(0, s - 1) : s;
            setValue(el, el.value.slice(0, from) + el.value.slice(e));
            try { el.setSelectionRange(from, from); } catch (x) {}
            el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'deleteContentBackward' }));
          } else if (key === 'Enter' && el.tagName === 'INPUT' && el.form) {
            if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit();
            did = ', which submitted its form';
          } else if (key === 'Enter' && (el.tagName === 'BUTTON' || el.tagName === 'A' || el.getAttribute('role') === 'button')) {
            el.click();
            did = ', which clicked it';
          } else if (key === 'Tab') {
            const list = focusables(), i = list.indexOf(el);
            const next = list[(i + 1) % Math.max(1, list.length)];
            if (next) { next.focus(); did = ', moving focus to ' + describe(next); }
          }
        }
        el.dispatchEvent(new KeyboardEvent('keyup', o));
        const name = m.map(x => ({ meta: 'Cmd', ctrl: 'Ctrl', alt: 'Option', shift: 'Shift' })[x]).concat([key]).join('+');
        return 'Pressed ' + name + ' in ' + (el === document.body ? 'the page' : describe(el)) + (ok ? did : ' (the page stopped it: preventDefault)') + '.';
      };
      const select = (el, want) => {
        if (el.tagName !== 'SELECT') {
          const inner = el.querySelector && el.querySelector('select');
          if (!inner) throw new Error(describe(el) + " isn't a select; click it, then click the option (by its text).");
          el = inner;
        }
        const w = norm(want).toLowerCase();
        const opts = Array.from(el.options);
        const o = opts.find(o => o.value === want) || opts.find(o => norm(o.text).toLowerCase() === w) || opts.find(o => norm(o.text).toLowerCase().includes(w));
        if (!o) throw new Error(describe(el) + ' has no option ' + JSON.stringify(want) + '; its options: ' + opts.slice(0, 30).map(o => JSON.stringify(norm(o.text))).join(', ') + '.');
        el.focus && el.focus({ preventScroll: true });
        el.value = o.value;
        o.selected = true;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return 'Picked ' + JSON.stringify(norm(o.text)) + (o.value !== norm(o.text) ? ' (value ' + JSON.stringify(o.value) + ')' : '') + ' in ' + describe(el) + '.';
      };
      const hover = el => {
        const p = center(el);
        for (const t of ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove']) mouse(el, t, p);
        return 'Hovered over ' + describe(el) + ' (its mouse events; CSS :hover styles don\'t change).';
      };
      const scroll = (el, to, by) => {
        if (el) { el.scrollIntoView({ block: 'center' }); return 'Scrolled ' + describe(el) + ' into view.'; }
        const s = document.scrollingElement || document.documentElement;
        if (to === 'top') window.scrollTo(0, 0);
        else if (to === 'bottom') window.scrollTo(0, s.scrollHeight);
        else window.scrollBy(0, by == null ? window.innerHeight * 0.8 : by);
        return 'Scrolled to ' + Math.round(window.scrollY) + ' of ' + Math.max(0, Math.round(s.scrollHeight - window.innerHeight)) + ' points down.';
      };
      const outline = root => {
        const out = [];
        const sel = 'h1, h2, h3, h4, h5, h6, a[href], button, input:not([type=hidden]), textarea, select, [role=button], [role=link], [role=checkbox], [role=tab], [role=menuitem], [role=switch], [role=textbox], [role=combobox], [contenteditable=""], [contenteditable=true], form, iframe, img[alt]:not([alt=""]), [role=alert], [role=dialog]';
        for (const el of root.querySelectorAll(sel)) {
          if (out.length >= 1500) { out.push('… more not listed'); break; }
          if (!visible(el) && el.tagName !== 'FORM') continue;
          const tag = el.tagName.toLowerCase();
          if (/^h[1-6]$/.test(tag)) { out.push('#'.repeat(+tag[1]) + ' ' + short(norm(el.innerText), 120)); continue; }
          const s = '  (' + selectorFor(el) + ')';
          const flags = [el.disabled ? 'disabled' : '', el.required ? 'required' : '', el.readOnly ? 'read-only' : '', el.checked ? 'checked' : ''].filter(Boolean).map(f => ' [' + f + ']').join('');
          if (tag === 'form') { out.push('form' + (el.getAttribute('action') ? ' → ' + el.getAttribute('action') : '') + s); continue; }
          if (tag === 'iframe') { out.push('iframe ' + (el.src || '') + ' (frames aren\'t read; open its address)' + s); continue; }
          if (tag === 'img') { out.push('image "' + short(norm(el.alt), 80) + '"' + s); continue; }
          if (tag === 'a') { out.push('link "' + short(labelOf(el), 80) + '" → ' + el.getAttribute('href') + flags + s); continue; }
          if (tag === 'select') {
            const o = el.options[el.selectedIndex];
            const opts = Array.from(el.options).slice(0, 12).map(o => norm(o.text)).join(' | ') + (el.options.length > 12 ? ' | … ' + el.options.length + ' in all' : '');
            out.push('select "' + short(labelOf(el), 60) + '" = "' + (o ? norm(o.text) : '') + '" options: ' + opts + flags + s);
            continue;
          }
          if (tag === 'input' || tag === 'textarea') {
            const type = tag === 'textarea' ? 'textarea' : 'input[' + (el.type || 'text') + ']';
            if (['submit', 'button', 'reset', 'image'].includes(el.type)) { out.push('button "' + short(labelOf(el), 60) + '"' + flags + s); continue; }
            const v = el.type === 'password' ? (el.value ? '••••' : '') : el.value;
            out.push(type + ' "' + short(labelOf(el), 60) + '"' + (v ? ' value=' + JSON.stringify(short(v, 80)) : '') + (el.placeholder && el.placeholder !== labelOf(el) ? ' placeholder=' + JSON.stringify(el.placeholder) : '') + flags + s);
            continue;
          }
          const role = el.getAttribute('role');
          out.push((role || tag) + ' "' + short(labelOf(el), 80) + '"' + flags + s);
        }
        return out.join('\n');
      };
      const json = v => {
        if (v === undefined) return 'undefined';
        if (typeof Node !== 'undefined' && v instanceof Node) return JSON.stringify(v.nodeType === 1 ? describe(v) + ': ' + short(v.outerHTML, 2000) : String(v.textContent));
        if (typeof NodeList !== 'undefined' && (v instanceof NodeList || v instanceof HTMLCollection)) v = Array.from(v).map(n => n.nodeType === 1 ? describe(n) : String(n.textContent));
        const seen = new WeakSet();
        try {
          const s = JSON.stringify(v, (k, x) => {
            if (typeof x === 'bigint') return x.toString();
            if (typeof x === 'function') return '[function ' + (x.name || '') + ']';
            if (typeof Node !== 'undefined' && x instanceof Node) return x.nodeType === 1 ? describe(x) : String(x.textContent);
            if (x instanceof Error) return x.name + ': ' + x.message;
            if (x && typeof x === 'object') { if (seen.has(x)) return '[circular]'; seen.add(x); }
            return x;
          }, 1);
          return s === undefined ? JSON.stringify(String(v)) : s;
        } catch (e) { return JSON.stringify(String(v)); }
      };
      return { norm, find, present, describe, click, fill, press, select, hover, scroll, outline, json, submitFrom, center, covered, visible };
    })();
    """#

    /// A function body run with the library, its value (or the error it threw) back as JSON text.
    static func wrap(_ body: String) -> String {
        library + "\ntry { const __r = await (async () => {\n" + body + "\n})(); return JSON.stringify({ ok: __r === undefined ? null : __r }); }\n"
            + "catch (e) { return JSON.stringify({ error: (e && e.message) || String(e) }); }"
    }

    /// page_network: the page's other loads (images, scripts, styles, fonts) from its resource timing, `__a.filter` in
    /// their address. No status is told there.
    static let otherLoads = """
    const f = __a.filter;
    const list = performance.getEntriesByType('resource').filter(e => e.initiatorType !== 'fetch' && e.initiatorType !== 'xmlhttprequest' && e.initiatorType !== 'beacon'
      && (!f || e.name.toLowerCase().includes(f)));
    return { count: list.length, rows: list.slice(-150).map(e => [Math.round(e.startTime), e.initiatorType, Math.round(e.duration), e.transferSize || e.encodedBodySize || 0, e.name]) };
    """

    /// page_perf starting: frames counted (requestAnimationFrame) and slow interactions kept (Event Timing), each gone by
    /// itself after `__a.max` milliseconds.
    static let perfStart = """
    if (window.__solanumPerf && !window.__solanumPerf.stop) window.__solanumPerf.stop = true;
    const P = window.__solanumPerf = { gaps: [], events: [], t0: performance.now(), stop: false, last: 0 };
    const max = __a.max;
    const frame = t => { if (P.last) P.gaps.push(t - P.last); P.last = t; if (!P.stop && t - P.t0 < max) requestAnimationFrame(frame); };
    requestAnimationFrame(frame);
    try {
      P.po = new PerformanceObserver(l => { for (const e of l.getEntries()) if (P.events.length < 300) P.events.push(e); });
      P.po.observe({ type: 'event', durationThreshold: 16 });
      setTimeout(() => P.po && P.po.disconnect(), max);
    } catch (e) {}
    return true;
    """

    /// page_perf done: what it saw, and the page's loading.
    static let perfStop = """
    const P = window.__solanumPerf;
    const out = { kept: !!P };
    if (P) {
      P.stop = true; if (P.po) P.po.disconnect();
      out.gaps = P.gaps;
      out.events = P.events.map(e => ({ name: e.name, ms: Math.round(e.duration), work: Math.round(e.processingEnd - e.processingStart),
        wait: Math.round(e.processingStart - e.startTime), at: Math.round(e.startTime - P.t0), what: e.target && e.target.nodeType === 1 ? __S.describe(e.target) : '' }));
      delete window.__solanumPerf;
    }
    const lcp = await new Promise(res => {
      try { const o = new PerformanceObserver(l => { const x = l.getEntries(); o.disconnect(); res(x[x.length - 1] || null); }); o.observe({ type: 'largest-contentful-paint', buffered: true }); setTimeout(() => res(null), 150); }
      catch (e) { res(null); }
    });
    if (lcp) out.lcp = { ms: Math.round(lcp.startTime), what: lcp.element ? __S.describe(lcp.element) : (lcp.url || ''), size: lcp.size };
    out.paint = performance.getEntriesByType('paint').map(p => [p.name, Math.round(p.startTime)]);
    const n = performance.getEntriesByType('navigation')[0];
    if (n) out.nav = { type: n.type, ttfb: Math.round(n.responseStart - n.startTime), dcl: Math.round(n.domContentLoadedEventEnd - n.startTime),
      load: Math.round(n.loadEventEnd - n.startTime), bytes: n.transferSize || 0 };
    const res = performance.getEntriesByType('resource');
    out.resources = res.length;
    out.bytes = res.reduce((a, e) => a + (e.transferSize || 0), 0);
    out.slowest = res.slice().sort((a, b) => b.duration - a.duration).slice(0, 8).map(e => [Math.round(e.duration), e.initiatorType, e.transferSize || e.encodedBodySize || 0, e.name]);
    return out;
    """

    /// Real input: where `__a.t` is (found as `__a.kind`, scrolled into view), in the page's points from its viewport's
    /// top left; what it is, what's on top of it there, and whether the browser would drag it itself.
    static let locate = """
    const el = __S.find(__a.t, __a.kind);
    if (el.disabled) throw new Error(__S.describe(el) + ' is disabled.');
    const p = __S.center(el), over = __S.covered(el, p);
    const dnd = !!(el.closest('[draggable=true]') || ((el.closest('a[href]') || el.tagName === 'IMG') && !el.closest('[draggable=false]')));
    return { x: p.x, y: p.y, what: __S.describe(el), over: over ? __S.describe(over) : null, dnd };
    """

    /// A drag of something the browser drags itself (draggable, a link, an image), whose real drag would be the
    /// system's: drag events from the page's script, from `__a.fx, __a.fy` to `__a.tx, __a.ty`.
    static let dragEvents = """
    const src = __S.find(__a.t, 'any');
    const dt = new DataTransfer();
    const ev = (el, type, x, y) => el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, dataTransfer: dt }));
    if (!ev(src, 'dragstart', __a.fx, __a.fy)) return 'The page stopped the drag of ' + __S.describe(src) + ' as it started (preventDefault on dragstart).';
    ev(src, 'drag', __a.fx, __a.fy);
    const dst = document.elementFromPoint(__a.tx, __a.ty);
    let dropped = false;
    if (dst) {
      ev(dst, 'dragenter', __a.tx, __a.ty);
      const over = !ev(dst, 'dragover', __a.tx, __a.ty);
      if (over) { ev(dst, 'drop', __a.tx, __a.ty); dropped = true; }
    }
    ev(src, 'dragend', __a.tx, __a.ty);
    return 'Dragged ' + __S.describe(src) + ' to ' + (dst ? __S.describe(dst) : 'nowhere on the page') + ' with drag events from the page\\'s script (it\\'s draggable, and a real drag would be the system\\'s)'
      + (dst ? (dropped ? ', and dropped it there.' : ': it doesn\\'t take drops there (dragover wasn\\'t accepted), so nothing was dropped.') : '.');
    """

    /// What page_perf saw (perfStop's answer), in words: its frames, slow interactions, loading and slowest loads.
    static func perfReport(_ got: [String: Any], watched: Double, did: [String]) -> String {
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        var lines: [String] = [String(format: "Watched it for %.1f seconds", watched) + (did.isEmpty ? "." : ", doing:")]
        lines += did.map { "  " + $0 }
        if got["kept"] as? Bool != true {
            lines.append("A new page loaded meanwhile, so the frames and interactions weren't kept; what follows is the new page's loading.")
        } else if let f = PageTools.frameStats((got["gaps"] as? [Any] ?? []).map(num)) {
            lines.append(String(format: "Frames: %d (%.0f a second); between frames: median %.1f ms, 95%% within %.1f ms, worst %.0f ms; %d over 50 ms (a stutter you'd see), %d over 33 ms (a dropped frame at 60 Hz).",
                                f.frames, f.fps, f.median, f.p95, f.worst, f.over50, f.over33))
        } else {
            lines.append("Frames: none drawn (the page wasn't asked to draw).")
        }
        if got["kept"] as? Bool == true {
            let events = got["events"] as? [[String: Any]] ?? []
            if events.isEmpty {
                lines.append("Interactions over 16 ms: none. (Event Timing counts only real input: page_act's real: true, or hover.)")
            } else {
                // One line per interaction (its events end on the same frame): the one whose handlers took longest.
                var byEnd: [Int: [String: Any]] = [:]
                for e in events {
                    let end = Int(num(e["at"]) + num(e["ms"]))
                    if let have = byEnd[end], num(have["work"]) >= num(e["work"]) { continue }
                    byEnd[end] = e
                }
                let top = byEnd.values.sorted { num($0["ms"]) > num($1["ms"]) }.prefix(10)
                lines.append("Interactions over 16 ms (Event Timing; from input to the next frame), slowest first:")
                for e in top {
                    lines.append(String(format: "  %@ at %.1fs: %.0f ms (handlers %.0f ms, waited %.0f ms)", e["name"] as? String ?? "?", num(e["at"]) / 1000,
                                        num(e["ms"]), num(e["work"]), num(e["wait"])) + ((e["what"] as? String).map { $0.isEmpty ? "" : " on " + $0 } ?? ""))
                }
            }
        }
        var load: [String] = []
        if let n = got["nav"] as? [String: Any] {
            load.append("first byte \(Int(num(n["ttfb"]))) ms")
            for p in got["paint"] as? [[Any]] ?? [] where p.count == 2 {
                load.append("\((p[0] as? String) == "first-contentful-paint" ? "first contentful paint" : "first paint") \(Int(num(p[1]))) ms")
            }
            if let l = got["lcp"] as? [String: Any] {
                load.append("largest contentful paint \(Int(num(l["ms"]))) ms" + ((l["what"] as? String).map { $0.isEmpty ? "" : " (\($0))" } ?? ""))
            }
            load.append("DOM ready \(Int(num(n["dcl"]))) ms")
            if num(n["load"]) > 0 { load.append("loaded \(Int(num(n["load"]))) ms") }
            lines.append("Loading (\(n["type"] as? String ?? "navigate")): " + load.joined(separator: ", ") + "; "
                         + "\(Int(num(got["resources"]))) other loads, \(PageNetwork.size(Int(num(n["bytes"]) + num(got["bytes"])))) over the network.")
        }
        let slow = got["slowest"] as? [[Any]] ?? []
        if !slow.isEmpty {
            lines.append("Slowest loads:")
            for s in slow where s.count == 4 {
                let size = Int(num(s[2]))
                lines.append("  \(Int(num(s[0]))) ms \(s[1])" + (size > 0 ? " " + PageNetwork.size(size) : "") + "  \(s[3])")
            }
        }
        return lines.joined(separator: "\n")
    }
}
