'use strict';
// Local websites, a stand-in for the app's proxy, and a Chrome driver. No dependencies.
const http = require('http'), https = require('https'), net = require('net'), fs = require('fs'), path = require('path');
const crypto = require('crypto');
const { spawn, execFileSync } = require('child_process');

const HEADER = 'x-network-monitor-tab';
const CHROME = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(what, test, timeout = 6000) {
  const end = Date.now() + timeout;
  for (;;) {
    const value = await test();
    if (value) return value;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(20);
  }
}
const listen = server => new Promise(r => server.listen(0, '127.0.0.1', () => r(server.address().port)));

/// HTTP and HTTPS sites that record every request exactly as a website would see it.
async function sites(folder) {
  const seen = [];
  const pem = path.join(folder, 'cert.pem'), key = path.join(folder, 'key.pem');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=secure.test',
    '-addext', 'subjectAltName=DNS:secure.test', '-keyout', key, '-out', pem], { stdio: 'ignore' });
  let ports;
  const note = req => {
    const url = new URL(req.url, `http://${req.headers.host}`);
    seen.push({ at: Date.now(), method: req.method, host: url.hostname, path: url.pathname, query: url.search,
      tag: req.headers[HEADER], headers: req.headers });
    return url;
  };
  const handle = (req, res) => {
    const { pathname } = note(req);
    const send = (type, body) => { res.writeHead(200, { 'content-type': type, 'cache-control': 'no-store',
      'access-control-allow-origin': '*', 'access-control-allow-headers': 'x-custom' }); res.end(body); };
    const ws = `${req.socket.encrypted ? 'wss' : 'ws'}://${req.headers.host}/socket`;
    if (pathname === '/page') return send('text/html', `<!doctype html><title>Page ${pathname}</title>
      <link rel=stylesheet href=/style.css><script src=/script.js></script><img src=/image.png>
      <iframe src=/frame></iframe><iframe src="http://other.test:${ports.http}/frame"></iframe>
      <script>fetch('/fetch').then(r=>r.text()); navigator.sendBeacon('/beacon');
      fetch('http://other.test:${ports.http}/cors');
      new WebSocket('${ws}').onopen=()=>document.title='ready';</script>`);
    if (pathname === '/redirect') { res.writeHead(302, { location: '/plain' }); return res.end(); }
    if (pathname === '/sw.js') return send('text/javascript', `
      self.onactivate=e=>e.waitUntil(clients.claim());
      self.onfetch=e=>{ if(new URL(e.request.url).pathname==='/through-sw')
        e.respondWith(fetch('/sw-upstream').then(()=>new Response(JSON.stringify([...e.request.headers])))) }`);
    if (pathname.endsWith('.js')) return send('text/javascript', '');
    if (pathname.endsWith('.css')) return send('text/css', '');
    send('text/html', `<!doctype html><title>Plain ${pathname}</title>ok`);
  };
  const upgrade = (req, socket) => {
    note(req);
    const accept = crypto.createHash('sha1')
      .update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.on('error', () => {});
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  };
  const plain = http.createServer(handle).on('upgrade', upgrade);
  const secure = https.createServer({ key: fs.readFileSync(key), cert: fs.readFileSync(pem) }, handle).on('upgrade', upgrade);
  ports = { http: await listen(plain), https: await listen(secure) };
  return { seen, ports, close() { for (const s of [plain, secure]) { s.close(); s.closeAllConnections(); } } };
}

/// Forwards *.test to the local sites, refuses the rest, and answers as the app does.
async function proxy(excludedHosts) {
  const state = { on: true, body: null, excludedHosts, configs: [], posts: [], outside: new Set(), forwarded: new Set(), port: 0 };
  const sockets = new Set();
  const own = (req, res, pathname) => {
    if (!state.on) { res.writeHead(404); return res.end(); }
    if (pathname === '/extension/config') {
      state.configs.push({ at: Date.now(), headers: req.headers });
      res.writeHead(200, { 'content-type': 'application/json' });
      return res.end(state.body ?? JSON.stringify({ app: 'network-monitor', version: 1, excludedHosts: state.excludedHosts }));
    }
    let body = '';
    req.on('data', d => body += d).on('end', () => {
      if (pathname === '/extension/tabs') state.posts.push({ at: Date.now(), headers: req.headers, body: JSON.parse(body) });
      res.writeHead(pathname === '/extension/tabs' ? 204 : 200); res.end();
    });
  };
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://invalid');
    if (url.hostname === 'network.monitor') { state.lastOwn = req.headers[HEADER]; return own(req, res, url.pathname); }
    if (!/\.test$|^localhost$/.test(url.hostname)) { state.outside.add(url.hostname); res.writeHead(502); return res.end(); }
    state.forwarded.add(url.hostname);
    const out = http.request({ host: '127.0.0.1', port: url.port, path: url.pathname + url.search, method: req.method,
      headers: req.headers }, r => { res.writeHead(r.statusCode, r.headers); r.pipe(res); });
    out.on('error', () => res.destroy());
    req.pipe(out);
  });
  server.on('connect', (req, socket, head) => {
    const [host, port] = req.url.split(':');
    socket.on('error', () => {});
    if (!host.endsWith('.test')) { state.outside.add(host); return socket.end('HTTP/1.1 502 Refused\r\n\r\n'); }
    const out = net.connect(port, '127.0.0.1', () => {
      socket.write('HTTP/1.1 200 OK\r\n\r\n'); out.write(head); out.pipe(socket); socket.pipe(out);
    });
    out.on('error', () => socket.destroy());
  });
  server.on('connection', s => { sockets.add(s); s.on('close', () => sockets.delete(s)); });
  state.port = await listen(server);
  state.close = () => { server.close(); for (const s of sockets) s.destroy(); };
  return state;
}

/// Starts headless Chrome on a throwaway profile, driven over --remote-debugging-pipe.
async function chrome(profile, args) {
  const child = spawn(CHROME, ['--headless=new', `--user-data-dir=${profile}`, '--remote-debugging-pipe',
    '--enable-unsafe-extension-debugging', '--no-first-run', '--no-default-browser-check', '--use-mock-keychain',
    '--disable-background-networking', '--disable-component-update', '--disable-sync', '--disable-popup-blocking',
    '--ignore-certificate-errors', ...args, 'about:blank'],
  { stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] });
  let errors = '', buffer = '', nextId = 0;
  child.stderr.on('data', d => errors += d);
  child.stdio[3].on('error', () => {});
  const waiting = new Map();
  child.stdio[4].setEncoding('utf8').on('data', data => {
    buffer += data;
    let end;
    while ((end = buffer.indexOf('\0')) >= 0) {
      const message = JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
      const call = waiting.get(message.id);
      if (!call) continue;
      waiting.delete(message.id);
      message.error ? call.reject(new Error(`${call.method}: ${message.error.message}`)) : call.resolve(message.result);
    }
  });
  child.on('exit', () => { for (const c of waiting.values()) c.reject(new Error(`Chrome exited. ${errors.slice(-500)}`)); });
  const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    const id = ++nextId;
    waiting.set(id, { resolve, reject, method });
    child.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0');
  });
  const attach = async targetId => {
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    return { targetId, sessionId, detach: () => send('Target.detachFromTarget', { sessionId }), async eval(expression) {
      const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true, userGesture: true }, sessionId);
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text);
      return r.result.value;
    } };
  };
  const targets = async () => (await send('Target.getTargets')).targetInfos;
  return {
    send, attach, targets, errors: () => errors,
    async open(url) { return attach((await send('Target.createTarget', { url })).targetId); },
    close: page => send('Target.closeTarget', { targetId: page.targetId }),
    worker: async id => (await targets()).find(t => t.type === 'service_worker' && t.url.includes(id)),
    async quit() {
      const gone = new Promise(r => child.exitCode !== null || child.signalCode ? r() : child.once('exit', r));
      send('Browser.close').catch(() => {});
      const timer = setTimeout(() => child.kill('SIGKILL'), 4000);
      await gone; clearTimeout(timer);
    },
  };
}

module.exports = { HEADER, sleep, until, sites, proxy, chrome };
