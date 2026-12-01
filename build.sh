#!/bin/zsh
# Builds CRT.app next to this script.
set -e
cd "$(dirname "$0")"
APP=CRT.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
# Universal (Apple Silicon + Intel), runs on macOS 26 Tahoe and later
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 main.swift -o /tmp/crt-arm64.$$
swiftc -O -swift-version 5 -target x86_64-apple-macos26.0 main.swift -o /tmp/crt-x86.$$
lipo -create /tmp/crt-arm64.$$ /tmp/crt-x86.$$ -output $APP/Contents/MacOS/CRT
rm -f /tmp/crt-arm64.$$ /tmp/crt-x86.$$

# App icon (drawn by the app itself)
TMP=$(mktemp -d)
$APP/Contents/MacOS/CRT --iconset "$TMP/AppIcon.iconset"
iconutil -c icns "$TMP/AppIcon.iconset" -o $APP/Contents/Resources/AppIcon.icns
rm -rf "$TMP"

cat > $APP/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>CRT</string>
  <key>CFBundleDisplayName</key><string>CRT</string>
  <key>CFBundleIdentifier</key><string>local.crt.overlay</string>
  <key>CFBundleExecutable</key><string>CRT</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.entertainment</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
# Ad-hoc signature (no certificates or keychain needed).
codesign --force --sign - $APP
echo "Built $(pwd)/$APP"
