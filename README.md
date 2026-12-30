<img src="App/Icon/logo.png" width="128" alt="">

# Network Monitor

A native macOS app that shows the HTTP and HTTPS traffic of your browsers, Mac apps
and phones in one clear window, separate from the browser's developer tools.

- **Separate workspaces.** Every browser, app and device has its own requests and cookies, and can open in its own window.
- **Per-tab view.** Chromium browsers (Chrome, Arc, Brave, Edge) are split by tab with the companion extension.
- **Readable requests and responses.** Headers, query, cookies, JSON tree, images, WebSocket messages, timing, copy as cURL.
- **Cookie management.** Override, block or delete cookies for one tab, one browser or everywhere.
- **HAR export.**

Use it only on devices and traffic you are allowed to inspect.

## Install

Needs an Apple silicon Mac with macOS 15 or later.

1. Download the DMG from [Releases](../../releases), open it and drag the app to Applications.
2. Open the app. macOS blocks it the first time, because it is not signed with an Apple Developer ID.
3. Go to System Settings > Privacy & Security, scroll down and click **Open Anyway**.

## Build

Needs macOS 15 or later and Xcode with Swift 6.

```bash
scripts/build-app.sh
open "build/Network Monitor.app"
scripts/make-dmg.sh          # optional: pack it as a DMG
```

## Start capturing

A guided setup opens with the app. The same choices are always under **Set Up Capture**:

1. **Capture Browser** opens a separate Chrome window. It changes nothing on your Mac.
2. **This Mac** captures Safari and other apps. It trusts a certificate made on your Mac and turns on the system proxy. Both can be undone in the app.
3. **Phone** explains the proxy and certificate steps for iOS and Android.
4. **Browser Tabs** shows how to load the extension.

## Limits

- Apps that pin certificates cannot be decrypted, and apps that ignore the macOS proxy are not seen.
- Safari and Firefox traffic is shown per browser, not per tab.
- Bodies compressed with zstd are not decoded. HTTP/3 is not captured, and HTTP/2-only apps need passthrough.
- If the Mac loses power while the system proxy is on, open the app once to restore your proxy settings.
- Not tested yet: a real phone, Arc, Brave and Edge.

## Privacy

Captured traffic stays in memory on your Mac. It is written to disk only when you export it,
and exports can contain cookies and tokens. The certificate key is created on your Mac and
never leaves it.

## Development

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Run the tests of each package with:

```bash
swift test --package-path Packages/Engine
swift test --package-path Packages/MacSystem
swift test --package-path Packages/MonitorUI
node Extension/test/run.js
Packages/E2E/run.sh   # everything together, in real Chrome
```
