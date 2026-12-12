#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin ]] || { echo 'macOS is required' >&2; exit 1; }
swift build -c release --product MacMonitor
bin="$(swift build -c release --show-bin-path)/MacMonitor"
app="$PWD/.build/MacMonitor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/zh-Hans.lproj"
cp Resources/zh-Hans.lproj/Localizable.strings "$app/Contents/Resources/zh-Hans.lproj/"
cp "$bin" "$app/Contents/MacOS/MacMonitor"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>MacMonitor</string>
<key>CFBundleIdentifier</key><string>local.macmonitor.app</string>
<key>CFBundleName</key><string>Mac Monitor</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>2</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
echo "$app"
