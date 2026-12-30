'use strict';
// node Extension/test/run.js [work folder]      Uses real Chrome with throwaway profiles.
const fs = require('fs'), os = require('os'), path = require('path');
const { sleep, until, sites, proxy, chrome } = require('./harness');

const extension = path.join(__dirname, '..');
const base = process.argv[2] || os.tmpdir();
fs.mkdirSync(base, { recursive: true });
const folder = fs.mkdtempSync(path.join(base, 'nm-ext-'));
let passed = 0, failed = 0;
const say = (scenario, text) => console.log(`[${scenario}] ${text}`);
function ok(scenario, name, condition, detail) {
  condition ? passed++ : failed++;
  say(scenario, `${condition ? 'ok  ' : 'FAIL'} ${name}${condition || detail === undefined ? '' : ` — ${JSON.stringify(detail)}`}`);
}
const resolver = 'MAP *.test 127.0.0.1, MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost';

async function everything() {
  const S = 'main', web = await sites(fs.mkdtempSync(path.join(folder, 'a'))), app = await proxy(['*.pinned.test', 'exact.test']);
  const H = web.ports.http, spaces = [web.ports.http, web.ports.https].map(p => `127.0.0.1:${p}=public`).join();
  app.on = false;
  const browser = await chrome(path.join(folder, 'profile-a'), [`--proxy-server=http://127.0.0.1:${app.port}`,
    `--host-resolver-rules=${resolver}`, `--ip-address-space-overrides=${spaces}`]);
  try {
    const { id } = await browser.send('Extensions.loadUnpacked', { path: extension });
    const at = (host, p, from = 0) => web.seen.filter(r => r.host === host && r.path === p && r.at >= from);
    const visit = async (host, p) => {
      const from = Date.now(), page = await browser.open(`http://${host}:${H}${p}`);
      await until(p, () => at(host, p, from).length);
      return page;
    };
    let worker;
    const attachWorker = async () => {
      worker = await browser.attach((await until('worker', () => browser.worker(id))).targetId);
      await until('worker script', () => worker.eval(`typeof check === 'function' && typeof applyRules === 'function'`));
    };
    const ruleCount = () => worker.eval('chrome.declarativeNetRequest.getSessionRules().then(r => r.length)');
    const connected = () => until('connection', () => worker.eval('live && !rulesRun && !!rules?.size'));

    // Before the endpoint is confirmed
    await attachWorker();
    let page = await visit('site.test', '/before');
    ok(S, 'no header before the endpoint is confirmed', web.seen.every(r => !r.tag));
    app.on = true;
    for (const [name, body] of [['not JSON', 'hello'], ['another app', '{"app":"x","version":1,"excludedHosts":[]}'],
      ['bad host list', '{"app":"network-monitor","version":1,"excludedHosts":"a"}']]) {
      app.body = body;
      ok(S, `config refused: ${name}`, await worker.eval('check()') === false && await ruleCount() === 0);
    }
    app.body = null;
    await worker.eval('globalThis.realLoopback = isLoopback; isLoopback = ip => { globalThis.seenIp = ip; return false; }; 0');
    ok(S, 'config refused when the answer comes from another machine', await worker.eval('check()') === false);
    const ip = await worker.eval('seenIp');
    ok(S, 'Chrome reports the proxy address as the responder', ip === '127.0.0.1', ip);
    await worker.eval('isLoopback = realLoopback; 0');
    app.configs.length = 0;
    await browser.close(page);
    await until('reconnect by itself after tab activity', async () => { await visit('site.test', '/nudge'); await sleep(300); return app.configs.length; }, 9000);
    await connected();
    ok(S, 'connects after tab activity', true);
    ok(S, 'local network access checks do not block the extension', app.configs.length > 0);

    // Two tabs, same page, every kind of request
    const tabId = async url => (await until('snapshot', () => app.posts.at(-1)?.body.tabs.find(t => t.url === url))).id;
    const instance = await worker.eval('instance');
    const kinds = [['site.test', '/page'], ['site.test', '/style.css'], ['site.test', '/script.js'], ['site.test', '/image.png'],
      ['site.test', '/frame'], ['other.test', '/frame'], ['site.test', '/fetch'], ['site.test', '/beacon'],
      ['other.test', '/cors'], ['site.test', '/socket']];
    let from = Date.now();
    const one = await browser.open(`http://site.test:${H}/page?1`), two = await browser.open(`http://site.test:${H}/page?1`);
    await until('all requests', () => kinds.every(([h, p]) => at(h, p, from).length >= 2));
    const tags = kinds.map(([h, p]) => [p, [...new Set(at(h, p, from).map(r => r.tag))].sort().join()]);
    const pair = tags[0][1];
    ok(S, 'two tabs get two headers', new RegExp(`^${instance}-\\d+,${instance}-\\d+$`).test(pair), pair);
    for (const [p, t] of tags) ok(S, `tagged per tab: ${p}`, t === pair, t);
    await until('snapshot of both', () => app.posts.at(-1)?.body.tabs.filter(t => pair.includes(t.id)).length === 2);

    from = Date.now();
    const secure = await browser.open(`https://secure.test:${web.ports.https}/page`);
    await until('https page', () => at('secure.test', '/socket', from).length);
    const https = web.seen.filter(r => r.host === 'secure.test' && r.at >= from && r.path !== '/favicon.ico');
    ok(S, 'https and wss tagged', https.length >= 7 && new Set(https.map(r => r.tag)).size === 1 && https[0].tag, https.map(r => [r.path, r.tag]));
    await visit('site.test', '/redirect');
    await until('redirect', () => at('site.test', '/plain', from).length);
    ok(S, 'redirect target tagged', at('site.test', '/plain', from).every(r => r.tag));

    // Not visible to pages, no extra preflight
    ok(S, 'no CORS preflight caused by the header', !web.seen.some(r => r.method === 'OPTIONS'));
    await one.eval(`fetch('http://other.test:${H}/custom', {headers: {'x-custom': '1'}}).then(() => 0)`);
    const preflight = web.seen.find(r => r.method === 'OPTIONS');
    ok(S, 'real preflight does not mention the header', preflight?.headers['access-control-request-headers'] === 'x-custom', preflight);
    ok(S, 'page sees no trace', await one.eval(`(async () => { const r = await fetch('/x');
      return JSON.stringify([[...r.headers], performance.getEntries().map(e => e.toJSON())]).includes('network-monitor') })()`) === false);
    await secure.eval(`navigator.serviceWorker.register('/sw.js').then(() => navigator.serviceWorker.ready)
      .then(() => new Promise(r => { const t = () => navigator.serviceWorker.controller ? r(0) : setTimeout(t, 20); t(); }))`);
    const inWorker = await secure.eval(`fetch('/through-sw').then(r => r.text())`);
    ok(S, 'website service worker does not see the header', !inWorker.includes('network-monitor'), inWorker);
    say(S, `note: request sent by a website's service worker is ${at('secure.test', '/sw-upstream')[0]?.tag ? 'tagged' : 'untagged (Background)'}`);

    // First request of new tabs
    from = Date.now();
    const N = 12;
    await two.eval(`for (let i = 0; i < ${N}; i++) { if (i % 2) window.open('/new?' + i, '_blank', i % 4 === 1 ? 'noopener' : '');
      else { const a = document.createElement('a'); a.href = '/new?' + i; a.target = '_blank'; document.body.append(a); a.click(); } } 0`);
    await until('new tabs', () => at('site.test', '/new', from).length >= N);
    const fresh = at('site.test', '/new', from);
    ok(S, `first request of ${N} tabs opened at once`, fresh.every(r => r.tag) && new Set(fresh.map(r => r.tag)).size === N, fresh.map(r => r.tag));
    await until('snapshot of new tabs', () => fresh.every(r => app.posts.at(-1).body.tabs.some(t => t.id === r.tag && t.url.endsWith('/new' + r.query))));
    ok(S, 'header matches the tab in the snapshot', true);

    // Snapshot contents
    const post = app.posts.at(-1), real = post.body.tabs.find(t => t.url.endsWith('/new?0'));
    ok(S, 'snapshot fields', post.body.instance === instance && Object.keys(post.body).join() === 'instance,tabs'
      && post.body.tabs.every(t => Object.keys(t).join() === 'id,title,url,active' && typeof t.active === 'boolean')
      && real.title === 'Plain /new', post.body);
    ok(S, 'snapshot headers', post.headers.origin === `chrome-extension://${id}` && post.headers['content-type'] === 'application/json'
      && !post.headers.cookie, post.headers);
    ok(S, 'config request origin', [undefined, `chrome-extension://${id}`].includes(app.configs.at(-1).headers.origin), app.configs.at(-1).headers);
    await two.eval(`document.title = 'Renamed'; 0`);
    await until('title change', () => app.posts.at(-1).body.tabs.some(t => t.title === 'Renamed'));
    const gone = (await tabId(`https://secure.test:${web.ports.https}/page`));
    await browser.close(secure);
    await until('removal', () => !app.posts.at(-1).body.tabs.some(t => t.id === gone));
    const left = await worker.eval(`chrome.declarativeNetRequest.getSessionRules().then(r => r.some(x => x.condition.tabIds[0] === ${gone.split('-')[1]}))`);
    ok(S, 'title change and closed tab reported, its rule removed', !left);

    // Excluded hosts
    for (const host of ['pinned.test', 'a.b.pinned.test', 'exact.test']) {
      await one.eval(`fetch('http://${host}:${H}/excluded', {mode: 'no-cors'}).then(() => 0)`);
      ok(S, `excluded host gets no header: ${host}`, at(host, '/excluded').length === 1 && !at(host, '/excluded')[0].tag);
    }
    await browser.open('http://network.monitor/'); await sleep(200);
    ok(S, 'network.monitor gets no header', app.lastOwn === undefined, app.lastOwn);
    app.excludedHosts = ['late.test'];
    await until('new exclusion', () => worker.eval(`chrome.declarativeNetRequest.getSessionRules().then(r => r.every(x => x.condition.excludedRequestDomains.includes('late.test')))`));
    ok(S, 'changed exclusions are applied', true);
    await worker.eval(`onResponse({ tabId: 1, ip: '10.0.0.9', url: 'http://bypassed.test/' }); 0`);
    await until('direct host', () => worker.eval(`live && chrome.declarativeNetRequest.getSessionRules().then(r => r.length > 0 && r.every(x => x.condition.excludedRequestDomains.includes('bypassed.test')))`));
    ok(S, 'a host that bypasses the proxy is no longer tagged', true);
    await visit('localhost', '/direct');
    ok(S, 'localhost, which skips the proxy, gets no header', !at('localhost', '/direct')[0].tag);

    // Large ids and many tabs
    ok(S, 'rules for very large tab ids and 6000 tabs stay within limits', await worker.eval(`(async () => {
      const real = chrome.tabs.query;
      chrome.tabs.query = async () => Array.from({ length: 6000 }, (_, i) => ({ id: 2147483000 - i * 7, windowId: 1 }));
      await syncRules(); const many = await chrome.declarativeNetRequest.getSessionRules();
      chrome.tabs.query = real; highestId = 0; await syncRules();
      const back = await chrome.declarativeNetRequest.getSessionRules();
      return many.length === MAX_RULES && many.every(r => r.id <= MAX_RULES) && back.length < 100; })()`));

    // Popup
    const popup = await browser.open(`chrome-extension://${id}/popup.html`);
    const words = () => popup.eval(`document.getElementById('state')?.textContent`);
    await until('popup', async () => await words() === 'Connected to Network Monitor');
    ok(S, 'popup says connected', true);

    // Worker killed while connected
    const target = (await browser.worker(id)).targetId;
    await browser.close({ targetId: target });
    await sleep(100);
    from = Date.now();
    await visit('site.test', '/restarted');
    ok(S, 'still tagged after the worker is killed', !!at('site.test', '/restarted', from)[0].tag);
    await attachWorker(); await connected();
    ok(S, 'same instance after restart', await worker.eval('instance') === instance);

    // Worker killed, endpoint gone, nothing running to notice until the next request
    await browser.close({ targetId: (await browser.worker(id)).targetId });
    app.on = false; from = Date.now();
    await visit('site.test', '/dead-1'); await sleep(700);
    await visit('site.test', '/dead-2');
    say(S, `note: first request after worker and endpoint both died: ${at('site.test', '/dead-1', from)[0].tag ? 'tagged' : 'clean'}`);
    ok(S, 'restarted worker clears rules left behind', !at('site.test', '/dead-2', from)[0].tag);
    await until('popup off', async () => await words() === 'Not connected');
    ok(S, 'popup says not connected', true);

    // Endpoint vanishes while the proxy keeps forwarding: only polling can notice
    app.on = true; await attachWorker(); await worker.eval('check()'); await connected();
    const quiet = await visit('site.test', '/quiet');
    await quiet.eval(`setInterval(() => fetch('/tick'), 10); 0`);
    await until('ticks', () => at('site.test', '/tick').some(r => r.tag));
    app.on = false; from = Date.now();
    await sleep(2500);
    const late = at('site.test', '/tick', from).filter(r => r.tag);
    say(S, `note: endpoint stopped, traffic continued: header seen for ${late.length ? late.at(-1).at - from : 0} ms`);
    ok(S, 'header gone within 1.5 s of the endpoint stopping', (late.at(-1)?.at ?? from) - from < 1500 && await ruleCount() === 0);

    // Another extension or policy changes the proxy setting
    app.on = true; await worker.eval('check()'); await connected();
    from = Date.now();
    await worker.eval(`chrome.proxy.settings.set({ value: { mode: 'direct' } })`);
    await sleep(1500);
    const after = at('site.test', '/tick', from), leaked = after.filter(r => r.tag);
    say(S, `note: proxy setting changed to direct: ${leaked.length} of ${after.length} later requests tagged, last after ${leaked.length ? leaked.at(-1).at - from : 0} ms`);
    ok(S, 'rules dropped on a proxy setting change', after.length > 20 && (leaked.at(-1)?.at ?? from) - from < 300 && await ruleCount() === 0);
    await worker.eval(`chrome.proxy.settings.clear({})`);
    await until('reconnect after proxy returns', () => worker.eval('live'));
    ok(S, 'reconnects when the proxy setting returns', true);
  } finally { await browser.quit(); app.close(); web.close(); }
}

/// Proxy process dies and Chrome falls back to direct, as when the app quits and the
/// system proxy is restored. Before that, 38 s without a debugger attached shows that
/// the worker is not put to sleep while connected.
async function appDies() {
  const S = 'quit', web = await sites(fs.mkdtempSync(path.join(folder, 'b'))), app = await proxy([]);
  const pac = `function FindProxyForURL() { return "PROXY 127.0.0.1:${app.port}; DIRECT"; }`;
  const browser = await chrome(path.join(folder, 'profile-b'), [
    `--proxy-pac-url=data:application/x-ns-proxy-autoconfig;base64,${Buffer.from(pac).toString('base64')}`,
    `--host-resolver-rules=${resolver}`]);
  try {
    await browser.send('Extensions.loadUnpacked', { path: extension });
    await until('connection', () => app.posts.length);
    ok(S, 'connects right after installation', true);
    const page = await browser.open(`http://site.test:${web.ports.http}/idle`), started = Date.now();
    await sleep(38000);
    const times = app.configs.map(c => c.at).filter(t => t >= started);
    const gap = Math.max(...times.map((t, i) => i ? t - times[i - 1] : 0), Date.now() - times.at(-1));
    ok(S, `worker stays awake while connected (${times.length} checks in 38 s, longest gap ${gap} ms)`, gap < 3000);
    await page.eval(`setInterval(() => fetch('/tick'), 10); 0`);
    await until('ticks', () => web.seen.some(r => r.path === '/tick' && r.tag));
    app.close();
    const from = Date.now();
    await sleep(3000);
    const after = web.seen.filter(r => r.path === '/tick' && r.at > from + 5), leaked = after.filter(r => r.tag);
    say(S, `note: proxy died, Chrome went direct: ${leaked.length} of ${after.length} requests tagged, last after ${leaked.length ? leaked.at(-1).at - from : 0} ms`);
    ok(S, 'header gone within 1.5 s of the proxy dying', after.length > 20 && (leaked.at(-1)?.at ?? from) - from < 1500);
  } finally { await browser.quit(); app.close(); web.close(); }
}

/// The app's own capture browser sends loopback hosts through the proxy too.
async function loopbackProxied() {
  const S = 'loop', web = await sites(fs.mkdtempSync(path.join(folder, 'c'))), app = await proxy([]);
  const browser = await chrome(path.join(folder, 'profile-c'),
    [`--proxy-server=http://127.0.0.1:${app.port}`, '--proxy-bypass-list=<-loopback>']);
  try {
    await browser.send('Extensions.loadUnpacked', { path: extension });
    await until('connection', () => app.posts.length);
    await browser.open(`http://localhost:${web.ports.http}/local`);
    await until('request', () => web.seen.length);
    ok(S, 'localhost is tagged when it goes through the proxy', app.forwarded.has('localhost') && !!web.seen[0].tag);
  } finally { await browser.quit(); app.close(); web.close(); }
}

(async () => {
  const start = Date.now();
  const results = await Promise.allSettled([everything(), appDies(), loopbackProxied()]);
  for (const r of results) if (r.status === 'rejected') { failed++; console.log('FAIL', r.reason.stack); }
  fs.rmSync(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  console.log(`${passed} passed, ${failed} failed, ${Math.round((Date.now() - start) / 1000)} s`);
  process.exit(failed ? 1 : 0);
})();
