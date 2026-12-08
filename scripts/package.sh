#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
destination="${1:-$PWD/dist}"
mkdir -p "$destination"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
swift build -c release
app="$stage/剪见.app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/JianJian" "$app/Contents/MacOS/"
cp "$(swift build -c release --show-bin-path)/JianJianMCP" "$app/Contents/MacOS/"
codesign --force --sign - "$app/Contents/MacOS/JianJianMCP"
mkdir -p "$app/Contents/Resources"
cp -R Sources/JianJian/Analysis "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.jianjian.editor</string>
<key>CFBundleName</key><string>剪见</string>
<key>CFBundleExecutable</key><string>JianJian</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.5.19</string>
<key>CFBundleVersion</key><string>24</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -volname "剪见" -srcfolder "$stage" -format UDZO "$destination/剪见-0.5.19-$(uname -m).dmg"
