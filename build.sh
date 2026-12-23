#!/bin/bash
# Builds build/Port Notch.app for Apple silicon and Intel.
#   ./build.sh                                    signed for this Mac only
#   SIGN_IDENTITY="Apple Development" ./build.sh  signed with your certificate
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Port Notch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macosx14.0" *.swift -o "build/PortNotch-$arch" &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
lipo -create build/PortNotch-{arm64,x86_64} -output "$APP/Contents/MacOS/PortNotch"
rm build/PortNotch-{arm64,x86_64}
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $APP"
