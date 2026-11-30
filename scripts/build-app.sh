#!/bin/sh
# Builds dist/AgentStrip.app: the HUD plus the hook program agents call, ad-hoc signed.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product AgentStrip
swift build -c release --product AgentStripHook
BIN=$(swift build -c release --show-bin-path)
APP=dist/AgentStrip.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AgentStrip" "$APP/Contents/MacOS/AgentStrip"
cp "$BIN/AgentStripHook" "$APP/Contents/MacOS/agentstrip-hook"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.agentstrip</string>
  <key>CFBundleName</key><string>AgentStrip</string>
  <key>CFBundleDisplayName</key><string>AgentStrip</string>
  <key>CFBundleExecutable</key><string>AgentStrip</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.3.0</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSAppleEventsUsageDescription</key><string>AgentStrip 需要控制終端機，才能把你帶回代理所在的分頁。</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP/Contents/MacOS/agentstrip-hook"
codesign --force --sign - "$APP"
echo "$APP"

# Drag-to-Applications disk image next to the app.
DMG=dist/AgentStrip.dmg
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname AgentStrip -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
echo "$DMG"
