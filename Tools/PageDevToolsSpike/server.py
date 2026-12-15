#!/usr/bin/env python3
"""Test pages for the page-devtools spike, on 127.0.0.1 only. Usage: server.py <port>"""
import json, sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs

PAD = "x" * 8000

LOAD = """<!doctype html><html><head><title>load</title><link rel=stylesheet href="/style.css?v=%(r)s">
%(scripts)s</head><body><h1>Load test</h1>%(imgs)s%(rows)s
<script>addEventListener('load', () => setTimeout(() => {
  const n = performance.getEntriesByType('navigation')[0];
  window.__result = { load: n.loadEventEnd - n.startTime, dcl: n.domContentLoadedEventEnd - n.startTime,
    resources: performance.getEntriesByType('resource').length };
}, 0));</script></body></html>"""

FETCH = """<!doctype html><html><head><title>fetch</title></head><body><div id=out></div><script>
(async () => {
  const N = %(n)d, X = %(x)d, t0 = performance.now();
  let bytes = 0;
  const one = async i => { const r = await fetch('/api?i=' + i, { headers: { 'X-Test': String(i) } }); const j = await r.json(); bytes += j.pad.length; };
  const xhr = i => new Promise(res => { const q = new XMLHttpRequest(); q.open('GET', '/api?x=' + i); q.onloadend = () => { bytes += q.responseText.length; res(); }; q.send(); });
  // 6 at a time, as a page would (the browser's per-host limit)
  let next = 0;
  const lane = async () => { while (next < N) { await one(next++); } };
  await Promise.all([lane(), lane(), lane(), lane(), lane(), lane()]);
  let nx = 0;
  const laneX = async () => { while (nx < X) { await xhr(nx++); } };
  await Promise.all([laneX(), laneX(), laneX(), laneX(), laneX(), laneX()]);
  window.__result = { ms: performance.now() - t0, bytes };
})();
</script></body></html>"""

HOVER = """<!doctype html><html><head><title>hover</title><style>
body { margin: 0 } #box { position: absolute; left: 100px; top: 100px; width: 200px; height: 120px; background: rgb(0, 0, 255) }
#box:hover { background: rgb(255, 0, 0) } #pad { position: absolute; left: 400px; top: 100px; width: 300px; height: 200px; background: #eee; touch-action: none }
#drag { position: absolute; left: 100px; top: 300px; width: 80px; height: 40px; background: #0a0 }
#field { position: absolute; left: 100px; top: 400px }
</style></head><body><div id=box></div><div id=pad></div><div id=drag draggable=true>drag</div><input id=field>
<script>
window.__log = [];
const L = (e) => __log.push({ t: e.type, trusted: e.isTrusted, x: Math.round(e.clientX || 0), y: Math.round(e.clientY || 0), b: e.buttons, p: e.pressure, pt: e.pointerType, key: e.key });
for (const t of ['mouseover', 'mouseenter', 'pointerdown', 'pointermove', 'pointerup', 'click']) box.addEventListener(t, L);
for (const t of ['pointerdown', 'pointermove', 'pointerup']) pad.addEventListener(t, L);
for (const t of ['dragstart', 'dragend']) drag.addEventListener(t, L);
for (const t of ['keydown', 'input']) field.addEventListener(t, e => { L(e); });
</script></body></html>"""

CONSOLE = """<!doctype html><html><head><title>console</title></head><body><script>
setTimeout(() => { const N = %(n)d, t0 = performance.now();
  for (let i = 0; i < N; i++) console.log('message', i, { i, s: 'payload' });
  window.__result = { ms: performance.now() - t0 }; }, 0);
</script></body></html>"""

FOCUS = """<!doctype html><html><head><title>focus</title><style>body{margin:0} #q{position:absolute;left:40px;top:40px;width:300px;height:30px;font-size:18px}</style></head>
<body><form id=f><input id=q name=q></form><div id=out></div><script>
window.__events = [];
f.addEventListener('submit', e => { e.preventDefault(); __events.push('submit:' + q.value); });
q.addEventListener('keydown', e => __events.push('keydown:' + e.key + (e.isTrusted ? '(trusted)' : '')));
q.addEventListener('focus', () => __events.push('focus'));
setTimeout(() => { q.focus(); __events.push('called focus()'); }, %(delay)d);
</script></body></html>"""

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, body, ctype, status=200, extra=None):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        r = q.get("r", ["0"])[0]
        if u.path == "/load":
            scripts = "".join(f'<script src="/s.js?i={i}&r={r}"></script>' for i in range(10))
            imgs = "".join(f'<img src="/img.svg?i={i}&r={r}" width=20 height=20>' for i in range(40))
            rows = "".join(f"<p>Row {i} " + "lorem ipsum " * 20 + "</p>" for i in range(300))
            self.send(LOAD % dict(r=r, scripts=scripts, imgs=imgs, rows=rows), "text/html")
        elif u.path == "/fetch":
            self.send(FETCH % dict(n=int(q.get("n", ["300"])[0]), x=int(q.get("x", ["100"])[0])), "text/html")
        elif u.path == "/console": self.send(CONSOLE % dict(n=int(q.get("n", ["5000"])[0])), "text/html")
        elif u.path == "/focus": self.send(FOCUS % dict(delay=int(q.get("delay", ["0"])[0])), "text/html")
        elif u.path == "/hover": self.send(HOVER, "text/html")
        elif u.path == "/style.css": self.send("body{font:14px sans-serif} p{margin:2px}", "text/css")
        elif u.path == "/s.js": self.send("window.__s=(window.__s||0)+1;" + "/*" + PAD + "*/", "application/javascript")
        elif u.path == "/img.svg": self.send('<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="#08f"/></svg>', "image/svg+xml")
        elif u.path == "/api":
            self.send(json.dumps({"i": q.get("i", q.get("x", ["?"]))[0], "pad": PAD}), "application/json", extra={"X-Server": "spike"})
        else: self.send("not found", "text/plain", 404)

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
