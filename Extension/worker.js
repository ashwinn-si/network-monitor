'use strict';

// Marks each tab's requests with a header so the Network Monitor proxy on this
// Mac can tell tabs apart. The proxy removes the header again. Rules exist only
// while that proxy is confirmed to be in the path; see README.md.

const HEADER = 'x-network-monitor-tab';
const CONFIG_URL = 'http://network.monitor/extension/config';
const TABS_URL = 'http://network.monitor/extension/tabs';

const POLL_MS = 1000;            // recheck interval while connected
const CHECK_TIMEOUT_MS = 1000;   // the proxy is local, so it answers in milliseconds
const STALE_MS = 3000;           // rules left by an earlier worker are dropped after this
const IDLE_CHECK_GAP_MS = 3000;  // at most one event-driven check per gap while off
const SNAPSHOT_DELAY_MS = 150;
const SNAPSHOT_REFRESH_MS = 10000;
const LOOKAHEAD = 24;            // rules prepared for tab ids that do not exist yet
const MAX_RULES = 4900;          // Chrome allows 5000 session rules

const RESOURCE_TYPES = ['main_frame', 'sub_frame', 'stylesheet', 'script', 'image', 'font', 'object',
  'xmlhttprequest', 'ping', 'csp_report', 'media', 'websocket', 'webtransport', 'webbundle', 'other'];
const ALL = { urls: ['<all_urls>'] };

let live = false;
let excluded = [];               // from the app
const direct = new Set();        // hosts seen bypassing the proxy
let epoch = 0;                   // raised whenever earlier check results stop being trustworthy
let rules = null;                // tab id -> { ruleId, signature }; null means "ask Chrome"
let highestId = 0;               // tabs and windows share one increasing counter
let lastCheck = 0;
let pollTimer;

const instance = (async () => {
  const saved = (await chrome.storage.local.get('instance')).instance;
  if (typeof saved === 'string' && /^[0-9a-f]{16}$/.test(saved)) return saved;
  const bytes = crypto.getRandomValues(new Uint8Array(8));
  const fresh = Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
  await chrome.storage.local.set({ instance: fresh });
  return fresh;
})();

// MARK: Rules

/// Host pattern from the app ("a.com" or "*.a.com") to a rule domain. A rule domain
/// always covers subdomains, so "a.com" excludes slightly more than the app does.
function ruleDomain(pattern) {
  const host = String(pattern).trim().toLowerCase().replace(/^\*\./, '').replace(/\.$/, '');
  if (!host || /[*\/@?#\s]/.test(host)) return null;
  try { return new URL(`http://${host}`).hostname || null; } catch { return null; }
}

/// Chrome never sends loopback hosts to a proxy unless told to with "<-loopback>".
async function loopbackIsProxied() {
  const { value } = await chrome.proxy.settings.get({});
  return !!value?.rules?.bypassList?.includes('<-loopback>');
}

async function desiredRules() {
  const [id, tabs, loopback] = await Promise.all([instance, chrome.tabs.query({}), loopbackIsProxied()]);
  const domains = [...new Set(['network.monitor', ...(loopback ? [] : ['localhost', '127.0.0.1', '[::1]']),
    ...excluded.map(ruleDomain).filter(Boolean), ...direct])].sort();
  for (const tab of tabs) highestId = Math.max(highestId, tab.id ?? 0, tab.windowId ?? 0);
  const ids = tabs.filter(t => t.id > 0)
    .sort((a, b) => (b.lastAccessed ?? 0) - (a.lastAccessed ?? 0)).map(t => t.id);
  // A link opened in a new tab can send its first request before onCreated reaches
  // us, so the next few ids get their rules now. A rule for an unused id matches nothing.
  if (highestId) for (let i = 1; i <= LOOKAHEAD; i++) ids.push(highestId + i);
  return { id, domains, tabIds: new Set(ids.slice(0, MAX_RULES)) };
}

async function applyRules() {
  if (!live) {
    const existing = await chrome.declarativeNetRequest.getSessionRules();
    if (existing.length) {
      await chrome.declarativeNetRequest.updateSessionRules({ removeRuleIds: existing.map(r => r.id) });
    }
    rules = new Map();
    return;
  }
  const { id, domains, tabIds } = await desiredRules();
  const signature = domains.join();
  if (!rules) {
    const existing = await chrome.declarativeNetRequest.getSessionRules();
    rules = new Map(existing.map(r => [r.condition.tabIds[0],
      { ruleId: r.id, signature: r.condition.excludedRequestDomains.join() }]));
  }
  if (!live) return;             // turned off meanwhile; the loop runs again

  const next = new Map(), used = new Set(), removeRuleIds = [], addRules = [], missing = [];
  for (const [tabId, rule] of rules) {
    if (tabIds.has(tabId) && rule.signature === signature) {
      next.set(tabId, rule);
      used.add(rule.ruleId);
    } else removeRuleIds.push(rule.ruleId);
  }
  for (const tabId of tabIds) if (!next.has(tabId)) missing.push(tabId);
  let ruleId = 1;                // small ids of our own, whatever the tab ids look like
  for (const tabId of missing) {
    while (used.has(ruleId)) ruleId++;
    used.add(ruleId);
    next.set(tabId, { ruleId, signature });
    addRules.push({
      id: ruleId,
      action: { type: 'modifyHeaders', requestHeaders: [{ header: HEADER, operation: 'set', value: `${id}-${tabId}` }] },
      condition: { tabIds: [tabId], resourceTypes: RESOURCE_TYPES, excludedRequestDomains: domains },
    });
  }
  if (!removeRuleIds.length && !addRules.length) return;
  await chrome.declarativeNetRequest.updateSessionRules({ removeRuleIds, addRules });
  rules = next;
}

let rulesDirty = false, rulesRun = null;
/// The only writer of rules. Runs one update at a time, always towards the latest state.
function syncRules() {
  rulesDirty = true;
  return rulesRun ??= (async () => {
    let failures = 0;
    while (rulesDirty) {
      rulesDirty = false;
      try { await applyRules(); failures = 0; } catch (error) {
        console.warn('Could not update rules', error);
        rules = null;
        if (++failures < 5) rulesDirty = true;
        else if (live) { live = false; failures = 0; rulesDirty = true; }   // give up safely: no rules
      }
    }
    rulesRun = null;
  })();
}

// MARK: Is capture on?

let ownResponse = null;          // resolves with the address that answered our config request
chrome.webRequest.onResponseStarted.addListener(d => ownResponse?.(d.ip), { urls: [CONFIG_URL] });

function isLoopback(ip) { return ip === '::1' || /^(::ffff:)?127\./.test(ip); }

/// The app's config, or null unless the app itself answered from this Mac.
async function readConfig() {
  try {
    const address = new Promise(resolve => { ownResponse = resolve; });
    const response = await fetch(CONFIG_URL, {
      cache: 'no-store', credentials: 'omit', redirect: 'error', signal: AbortSignal.timeout(CHECK_TIMEOUT_MS),
    });
    if (response.status !== 200) return null;
    const config = await response.json();
    if (config?.app !== 'network-monitor' || config.version !== 1 || !Array.isArray(config.excludedHosts)) return null;
    // With capture off, a hostile network could make this name resolve to its own
    // server and collect tab titles. Only an answer from this Mac counts.
    const ip = await Promise.race([address, new Promise(r => setTimeout(r, 250))]);
    return ip && !isLoopback(ip) ? null : config;
  } catch { return null; } finally { ownResponse = null; }
}

let checkRun = null;
function check() {
  return checkRun ??= (async () => {
    clearTimeout(pollTimer);
    let config, started;
    do {
      started = epoch;
      lastCheck = Date.now();
      config = await readConfig();
    } while (started !== epoch);
    const wasLive = live;
    live = !!config;
    if (live) {
      const changed = excluded.join() !== config.excludedHosts.join();
      excluded = config.excludedHosts.map(String);
      if (!wasLive) { watchRequests(true); snapshotSent = null; }
      if (!wasLive || changed || !rules) syncRules();
      if (snapshotSent === null || Date.now() - snapshotAt > SNAPSHOT_REFRESH_MS) scheduleSnapshot(0);
      // Also resets the worker's idle timer, so it stays awake while connected.
      chrome.storage.session.set({ confirmedAt: Date.now() });
      pollTimer = setTimeout(check, POLL_MS);
    } else {
      direct.clear();
      watchRequests(false);
      syncRules();
    }
    checkRun = null;
    await rulesRun;
    return live;
  })();
}

/// Something suggests the proxy is no longer in the path: drop rules first, ask second.
function suspect() {
  epoch++;
  if (live) { live = false; syncRules(); }
  return check();
}

function checkIfOlderThan(ms) { if (Date.now() - lastCheck > ms) check(); }
let idleTimer = null;
function activity() {
  if (live) return checkIfOlderThan(POLL_MS);
  const wait = IDLE_CHECK_GAP_MS - (Date.now() - lastCheck);
  if (wait < 0) { check(); return; }
  // Too soon to ask again, but do not forget it: capture may have just been turned on.
  idleTimer ??= setTimeout(() => { idleTimer = null; if (!live) checkIfOlderThan(IDLE_CHECK_GAP_MS - 1); }, wait + 1);
}

// MARK: Watching traffic (only while connected)

const HARMLESS = new Set(['net::ERR_ABORTED', 'net::ERR_BLOCKED_BY_CLIENT', 'net::ERR_BLOCKED_BY_RESPONSE',
  'net::ERR_BLOCKED_BY_ORB', 'net::ERR_CACHE_MISS']);
const onRequest = () => activity();
const onFailure = d => {
  if (HARMLESS.has(d.error)) return;
  if (/PROXY|TUNNEL|NETWORK_CHANGED|INTERNET_DISCONNECTED/.test(d.error)) suspect(); else checkIfOlderThan(100);
};
const onResponse = d => {
  if (!live || d.tabId < 0 || d.fromCache || !d.ip || isLoopback(d.ip)) return;
  // Answered by a remote address, so this request did not go through the proxy.
  // Either capture just stopped or this host bypasses the proxy: never mark it again.
  const host = new URL(d.url).hostname;
  if (direct.has(host)) return;
  suspect().then(on => { if (on) { direct.add(host); syncRules(); } });
};

function watchRequests(on) {
  const { onBeforeRequest, onErrorOccurred, onResponseStarted } = chrome.webRequest;
  if (on) {
    onBeforeRequest.addListener(onRequest, { ...ALL, types: ['main_frame', 'sub_frame'] });
    onErrorOccurred.addListener(onFailure, ALL);
    onResponseStarted.addListener(onResponse, ALL);
  } else {
    // Otherwise every request would wake this worker while capture is off.
    onBeforeRequest.removeListener(onRequest);
    onErrorOccurred.removeListener(onFailure);
    onResponseStarted.removeListener(onResponse);
  }
}

// MARK: Tab list

let snapshotTimer, snapshotSent = null, snapshotAt = 0, snapshotRun = Promise.resolve();

function scheduleSnapshot(delay = SNAPSHOT_DELAY_MS) {
  if (!live) return;
  clearTimeout(snapshotTimer);
  snapshotTimer = setTimeout(() => { snapshotRun = snapshotRun.then(sendSnapshot); }, delay);
}

async function sendSnapshot() {
  try {
    const [id, tabs] = await Promise.all([instance, chrome.tabs.query({})]);
    // Chrome hides title and address of its own pages (chrome://) from us.
    const body = JSON.stringify({ instance: id, tabs: tabs.filter(t => t.id > 0).map(t => ({
      id: `${id}-${t.id}`,
      title: (t.title || 'Browser page').slice(0, 512),
      url: (t.url || t.pendingUrl || '').slice(0, 2048),
      active: !!t.active,
    })) });
    if (!live || (body === snapshotSent && Date.now() - snapshotAt < SNAPSHOT_REFRESH_MS)) return;
    const response = await fetch(TABS_URL, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body,
      cache: 'no-store', credentials: 'omit', redirect: 'error', signal: AbortSignal.timeout(CHECK_TIMEOUT_MS),
    });
    if (!response.ok) throw new Error(`status ${response.status}`);
    snapshotSent = body;
    snapshotAt = Date.now();
  } catch {
    snapshotSent = null;         // sent again after the next successful check
    checkIfOlderThan(100);
  }
}

// MARK: Events

function tabsChanged() {
  if (live) syncRules();
  scheduleSnapshot();
  activity();
}
chrome.tabs.onCreated.addListener(tab => {
  highestId = Math.max(highestId, tab.id ?? 0, tab.windowId ?? 0);
  tabsChanged();
});
chrome.tabs.onRemoved.addListener(tabsChanged);
chrome.tabs.onReplaced.addListener(tabsChanged);
chrome.tabs.onUpdated.addListener((_, change) => {
  if (change.status || change.url || change.title) { scheduleSnapshot(); activity(); }
});
chrome.tabs.onActivated.addListener(() => { scheduleSnapshot(); activity(); });

chrome.proxy.settings.onChange.addListener(() => { direct.clear(); suspect(); });
self.addEventListener('online', suspect);
self.addEventListener('offline', suspect);

chrome.runtime.onStartup.addListener(suspect);
chrome.runtime.onInstalled.addListener(suspect);
chrome.alarms.onAlarm.addListener(() => check());

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (sender.id !== chrome.runtime.id || message !== 'status') return;
  check().then(connected => reply({ connected }));
  return true;
});

// Registered on every start so that a removal later also clears what Chrome remembers.
watchRequests(true);

(async () => {
  // Rules from a worker that was stopped moments ago stay, so running tabs keep
  // their marks. Anything older goes before the first check.
  const { confirmedAt = 0 } = await chrome.storage.session.get('confirmedAt');
  if (!live && Math.abs(Date.now() - confirmedAt) > STALE_MS) await syncRules();
  check();
  if (!await chrome.alarms.get('check')) await chrome.alarms.create('check', { periodInMinutes: 0.5 });
})();
