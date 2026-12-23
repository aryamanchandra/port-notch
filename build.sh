#!/bin/bash
# Builds build/Port Notch.app (ad-hoc signed, local use only).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Port Notch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 *.swift -o "$APP/Contents/MacOS/PortNotch"
cp Info.plist "$APP/Contents/"
codesign --force --sign - "$APP"
echo "Built $APP"
