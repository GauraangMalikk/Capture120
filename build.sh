#!/bin/zsh
# Builds Capture120.app (Apple Silicon, macOS 26+). Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Capture120.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos26.0 \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/Capture120"

cp Info.plist "$APP/Contents/Info.plist"
# Version from VERSION; build number = date and time.
VERSION=$(tr -d '[:space:]' < VERSION)
BUILD=$(date +%Y%m%d%H%M)
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# A fixed designated requirement keeps the app's identity stable across rebuilds, so macOS
# remembers the Camera/Microphone permission instead of treating each build as a new app. The identifier
# keeps the name this app had before it was called Capture120, so existing installs and their permissions carry over.
codesign --force --sign - -r='designated => identifier "com.gauraang.ps5picture"' "$APP"
echo "Built $PWD/$APP ($VERSION, build $BUILD)"
