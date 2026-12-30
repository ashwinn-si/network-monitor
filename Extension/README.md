# Network Monitor Tabs

Companion extension for the Network Monitor app, for Chrome, Arc, Brave and Edge
(version 120 or later). It tells the app which tab each request came from. It talks
only to the app on this Mac, and does nothing while capture is off.

## Install

In the app, reveal the extension folder in Finder. Then, in the browser:

| Browser | Open | Then |
|---|---|---|
| Chrome | `chrome://extensions` | Turn on **Developer mode** (top right), click **Load unpacked**, choose the folder |
| Arc | `arc://extensions` | Same |
| Brave | `brave://extensions` | Same |
| Edge | `edge://extensions` | Turn on **Developer mode** (left side), click **Load unpacked**, choose the folder |

Keep the folder where it is: the browser loads the extension from it. Click the
extension's icon to see "Connected to Network Monitor" or "Not connected".
Private windows are left out unless you turn on **Allow in Incognito** for it.

## Permissions

| Permission | Why |
|---|---|
| Access to all sites | A request can only be marked on sites the extension has access to. It also reveals tab titles and addresses, so the `tabs` permission is not needed. |
| `declarativeNetRequestWithHostAccess` | Adds the tab header. The rules live in memory for the session only. |
| `webRequest` | Watches (cannot change) requests for signs that traffic no longer goes through the app: proxy errors, or an answer from an address that is not this Mac. Off while capture is off. |
| `proxy` | Reads the browser's proxy setting and hears when it changes. Never changes it. |
| `storage` | Keeps one random id per browser profile, and the time of the last check. |
| `alarms` | Checks every 30 seconds whether capture has started. |

It never reads page content. The app receives the title and address of open tabs.

## How it works

`worker.js` asks `http://network.monitor/extension/config`, a name only the app's proxy
answers, once a second while connected. While the answer is valid and comes from this
Mac, each tab has one rule that sets `x-network-monitor-tab`. The app removes the header
before a request leaves the Mac. When the answer stops, all rules are removed.

If capture stops without warning, requests can carry the header until the next check:
usually under 1 second, at most about 2. The value is a random id and a tab number.
If the browser had also stopped the worker, the next page request can carry it too.

## Test

`node Extension/test/run.js [work folder]` needs Google Chrome, Node 20+ and `openssl`,
and takes about 45 seconds. It uses throwaway profiles and local sites only.
