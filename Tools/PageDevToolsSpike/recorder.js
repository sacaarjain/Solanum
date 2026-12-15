// Spike for gap 1 (page_network): what an opt-in recorder would keep, in the page's world (where fetch and XHR are the
// page's own), in a ring buffer read on demand (no message to Solanum per request). Bodies only when asked for.
(() => {
  if (window.__solanumRec) return;
  const BODIES = %BODIES%, MAX = 500, CAP = 64 * 1024;
  const rec = window.__solanumRec = { log: [], next: 1 };
  const keep = e => { rec.log.push(e); if (rec.log.length > MAX) rec.log.shift(); };
  const hdrs = h => { try { return h ? Array.from(new Headers(h)) : []; } catch (e) { return []; } };
  const cap = s => s.length > CAP ? s.slice(0, CAP) + '…[' + s.length + ' chars]' : s;
  const f = window.fetch;
  if (typeof f === 'function') window.fetch = function (input, init) {
    const e = { id: rec.next++, kind: 'fetch', t0: performance.now(),
      url: typeof input === 'string' ? input : (input && input.url) || String(input),
      method: String((init && init.method) || (input && input.method) || 'GET').toUpperCase(),
      reqHeaders: hdrs((init && init.headers) || (input && input.headers)) };
    keep(e);
    return f.apply(this, arguments).then(r => {
      e.status = r.status; e.t1 = performance.now(); e.resHeaders = Array.from(r.headers); e.type = r.type;
      if (BODIES) r.clone().text().then(t => { e.body = cap(t); }, () => {});
      return r;
    }, err => { e.t1 = performance.now(); e.error = String(err); throw err; });
  };
  const X = window.XMLHttpRequest && XMLHttpRequest.prototype;
  if (X) {
    const open = X.open, send = X.send, setH = X.setRequestHeader;
    X.open = function (m, u) { this.__rec = { id: rec.next++, kind: 'xhr', method: String(m).toUpperCase(), url: String(u), reqHeaders: [] }; return open.apply(this, arguments); };
    X.setRequestHeader = function (k, v) { if (this.__rec) this.__rec.reqHeaders.push([k, v]); return setH.apply(this, arguments); };
    X.send = function () {
      const e = this.__rec; if (e) { e.t0 = performance.now(); keep(e);
        this.addEventListener('loadend', () => {
          e.t1 = performance.now(); e.status = this.status; e.resHeaders = this.getAllResponseHeaders();
          if (BODIES && (this.responseType === '' || this.responseType === 'text')) e.body = cap(this.responseText);
        }); }
      return send.apply(this, arguments);
    };
  }
})();
