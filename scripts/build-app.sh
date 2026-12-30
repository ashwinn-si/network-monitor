#!/bin/bash
# Builds "build/Network Monitor.app". Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
# Keep this machine's folder names out of the binary.
flags=(-Xcc "-ffile-prefix-map=$PWD=." -Xcxx "-ffile-prefix-map=$PWD=." -Xswiftc -file-prefix-map -Xswiftc "$PWD=.")
swift build --package-path App -c "$config" -j "${JOBS:-6}" "${flags[@]}"
bin="$(swift build --package-path App -c "$config" --show-bin-path)"
app="build/Network Monitor.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp App/Info.plist "$app/Contents/Info.plist"
cp App/Icon/AppIcon.icns "$app/Contents/Resources/"
cp "$bin/NetworkMonitor" "$app/Contents/MacOS/"
strip -S -x "$app/Contents/MacOS/NetworkMonitor"
for bundle in "$bin"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$app/Contents/Resources/"
done
rsync -a --exclude test --exclude '.*' Extension/ "$app/Contents/Resources/Extension/"
codesign --force --deep --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
