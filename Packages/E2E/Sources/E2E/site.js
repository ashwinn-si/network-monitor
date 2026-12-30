'use strict';
// Test websites (*.localhost). Logs every request exactly as a website would see it.
const http = require('http'), zlib = require('zlib'), crypto = require('crypto');
const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', 'base64');
const TEXT = 'Compressed text, zażółć 圧縮. '.repeat(200);
const seen = [];

function page(t, host, port) {
  return `<!doctype html><meta charset=utf-8><title>Loading ${t}</title>
<link rel=icon href="/icon.png?t=${t}"><link rel=stylesheet href="/style.css?t=${t}">
<script src="/script.js?t=${t}"></script><img src="/image.png?t=${t}">
<iframe src="/frame?t=${t}"></iframe><iframe src="http://frames.localhost:${port}/frame?t=${t}"></iframe>
<script>
window.done = new Promise(r => addEventListener('load', r))
  .then(() => Promise.all([1,2,3].map(n => fetch('/api/' + n + '?t=${t}').then(r => r.text()))))
  .then(() => { navigator.sendBeacon('/beacon?t=${t}', 'x'); document.title = 'Page ${t} on ${host}'; return true; });
</script>`;
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`), path = url.pathname;
  if (path === '/__seen') return res.end(JSON.stringify(seen));
  if (path !== '/load') seen.push({ method: req.method, host: url.hostname, path, query: url.search.slice(1), headers: req.headers });
  else seen.load = (seen.load ?? 0) + 1;
  if (path === '/__loadcount') { seen.pop(); return res.end(String(seen.load ?? 0)); }
  const send = (type, body, headers = {}) => {
    res.writeHead(200, { 'content-type': type, 'cache-control': 'no-store', ...headers });
    res.end(body);
  };
  const json = (value, headers) => send('application/json', JSON.stringify(value), headers);
  switch (path) {
    case '/tab': return send('text/html; charset=utf-8', page(url.searchParams.get('t'), url.hostname, server.address().port));
    case '/sw.js': return send('text/javascript', `
      self.oninstall = () => self.skipWaiting();
      self.onactivate = e => e.waitUntil(clients.claim());
      self.onfetch = e => { if (new URL(e.request.url).pathname === '/through-sw') e.respondWith(fetch('/sw-upstream?bg=1')); };`);
    case '/setcookies': return json({ ok: true }, { 'set-cookie': [
      'session=s1; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600', 'user=real; Path=/',
      'tracker=t1; Path=/; Expires=Wed, 01 Jan 2031 00:00:00 GMT; SameSite=Strict'] });
    case '/settracker': return json({ ok: true }, { 'set-cookie': ['tracker=t2; Path=/', 'other=o1; Path=/'] });
    case '/echo': return json({ cookie: req.headers.cookie ?? '' });
    case '/post': {
      const parts = [];
      return req.on('data', d => parts.push(d)).on('end', () => json({ got: JSON.parse(Buffer.concat(parts)) }));
    }
    case '/gzip': return send('text/plain; charset=utf-8', zlib.gzipSync(TEXT), { 'content-encoding': 'gzip' });
    case '/br': return send('text/plain; charset=utf-8', zlib.brotliCompressSync(TEXT), { 'content-encoding': 'br' });
    case '/stream': {
      res.writeHead(200, { 'content-type': 'text/plain', 'cache-control': 'no-store' });
      let n = 0;
      const timer = setInterval(() => { res.write(`part ${++n}\n`); if (n === 6) { clearInterval(timer); res.end(); } }, 200);
      return;
    }
    case '/load': return send('text/plain', 'load '.repeat(200));
  }
  if (path.endsWith('.png')) return send('image/png', PNG);
  if (path.endsWith('.css')) return send('text/css', 'body{color:#333}');
  if (path.endsWith('.js')) return send('text/javascript', 'window.loaded=1');
  if (path.startsWith('/api/')) return json({ path });
  send('text/html', `<!doctype html><title>Plain</title>ok`);
});

// Echoes WebSocket messages. Enough for short, unfragmented ones.
server.on('upgrade', (req, socket) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  seen.push({ method: 'GET', host: url.hostname, path: url.pathname, query: url.search.slice(1), headers: req.headers });
  const accept = crypto.createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  socket.on('error', () => {});
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  let data = Buffer.alloc(0);
  socket.on('data', chunk => {
    data = Buffer.concat([data, chunk]);
    while (data.length >= 6) {
      const size = data[1] & 127;
      if (data.length < 6 + size) return;
      const mask = data.subarray(2, 6), body = Buffer.from(data.subarray(6, 6 + size).map((b, i) => b ^ mask[i % 4]));
      socket.write(Buffer.concat([Buffer.from([data[0], size]), body]));
      if ((data[0] & 15) === 8) return socket.end();
      data = data.subarray(6 + size);
    }
  });
});
server.listen(0, '127.0.0.1', () => console.log(server.address().port));
// Ends with the test, however the test ends.
process.stdin.resume().on('end', () => process.exit());
