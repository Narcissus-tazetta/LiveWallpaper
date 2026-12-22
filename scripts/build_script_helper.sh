#!/bin/bash
# Wraps the built LiveWallpaperScriptHelper executable into the XPC service that ships in
# the app's Contents/XPCServices, and signs it with its sandbox and JIT entitlements.
#
# usage: scripts/build_script_helper.sh <version> <executable> <output-dir>
#   CODESIGN_IDENTITY selects the signing identity (default: ad-hoc)
set -euo pipefail

VERSION="${1:?usage: build_script_helper.sh <version> <executable> <output-dir>}"
EXECUTABLE="${2:?missing executable}"
OUT_DIR="${3:?missing output directory}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NAME="LiveWallpaperScriptHelper"
SERVICE="$OUT_DIR/$NAME.xpc"

rm -rf "$SERVICE"
mkdir -p "$SERVICE/Contents/MacOS"
cp -f "$EXECUTABLE" "$SERVICE/Contents/MacOS/$NAME"
chmod +x "$SERVICE/Contents/MacOS/$NAME"

# The identifier is the name the app connects to (SceneScriptMessage.serviceName).
cat > "$SERVICE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.sakana.livewallpaper.ScriptHelper</string>
  <key>CFBundleName</key>
  <string>${NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${NAME}</string>
  <key>CFBundlePackageType</key>
  <string>XPC!</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>XPCService</key>
  <dict>
    <key>ServiceType</key>
    <string>Application</string>
  </dict>
</dict>
</plist>
PLIST

codesign --force --sign "${CODESIGN_IDENTITY:--}" \
  --entitlements "$ROOT_DIR/Sources/LiveWallpaperScriptHelper/ScriptHelper.entitlements" "$SERVICE"
