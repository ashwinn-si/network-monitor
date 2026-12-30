'use strict';

async function refresh() {
  const allowed = await chrome.permissions.contains({ origins: ['<all_urls>'] });
  const { connected } = await chrome.runtime.sendMessage('status').catch(() => ({ connected: false }));
  document.body.className = connected && allowed ? 'on' : '';
  document.getElementById('state').textContent = connected && allowed ? 'Connected to Network Monitor' : 'Not connected';
  document.getElementById('hint').textContent =
    !allowed ? 'Allow this extension on all sites in the browser’s extension settings.'
    : connected ? 'Requests from this browser are listed by tab in the app.'
    : 'Open the Network Monitor app and turn on capture for this browser.';
}
refresh();
setInterval(refresh, 2000);
