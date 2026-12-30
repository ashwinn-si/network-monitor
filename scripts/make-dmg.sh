#!/bin/bash
# Builds the app and packs it as "build/Network-Monitor-<version>-<arch>.dmg".
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-app.sh release
app="build/Network Monitor.app"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
arch="$(lipo -archs "$app/Contents/MacOS/NetworkMonitor" | tr ' ' '-')"
dmg="build/Network-Monitor-$version-$arch.dmg"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Network Monitor.app"
ln -s /Applications "$stage/Applications"
rm -f "$dmg"
hdiutil create -quiet -volname "Network Monitor" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
hdiutil verify -quiet "$dmg"
(cd build && shasum -a 256 "$(basename "$dmg")" | tee "$(basename "$dmg").sha256")
echo "Built $dmg"
