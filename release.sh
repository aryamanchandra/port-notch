#!/bin/bash
# Builds build/Port-Notch-<version>.dmg.
#   ./release.sh             signed for this Mac only, to check the installer
#   ./release.sh --notarize  for sharing: signed with a Developer ID and checked by Apple
# --notarize uses the Apple Developer account you're signed in to in Xcode. There are no passwords to set up.
# The first time, Xcode creates the Developer ID certificate on that account.
set -euo pipefail
cd "$(dirname "$0")"
TEAM="${TEAM_ID:-74ZJ8NCVPZ}"
APP="build/Port Notch.app"
VERSION=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
DMG="build/Port-Notch-$VERSION.dmg"

if [ "${1:-}" = --notarize ]; then
  SIGN_IDENTITY="Apple Development" ./build.sh
  # Xcode signs and notarizes archives, so wrap the app in one.
  ARCHIVE=build/PortNotch.xcarchive EXPORT=build/export OPTIONS=build/export.plist
  rm -rf "$ARCHIVE" "$EXPORT"
  mkdir -p "$ARCHIVE/Products/Applications"
  ditto "$APP" "$ARCHIVE/Products/Applications/Port Notch.app"
  cat > "$ARCHIVE/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>ApplicationProperties</key><dict>
<key>ApplicationPath</key><string>Applications/Port Notch.app</string>
<key>Architectures</key><array><string>arm64</string><string>x86_64</string></array>
<key>CFBundleIdentifier</key><string>$(plutil -extract CFBundleIdentifier raw Resources/Info.plist)</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw Resources/Info.plist)</string>
<key>SigningIdentity</key><string>Apple Development</string>
<key>Team</key><string>$TEAM</string>
</dict>
<key>ArchiveVersion</key><integer>2</integer>
<key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
<key>Name</key><string>Port Notch</string>
<key>SchemeName</key><string>Port Notch</string>
</dict></plist>
EOF
  cat > "$OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>destination</key><string>upload</string>
<key>signingStyle</key><string>automatic</string>
<key>teamID</key><string>$TEAM</string>
</dict></plist>
EOF
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" -exportOptionsPlist "$OPTIONS" -allowProvisioningUpdates
  echo "Waiting for Apple…"
  for _ in $(seq 40); do
    xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$EXPORT" >/dev/null 2>&1 && break
    sleep 15
  done
  xcrun stapler validate "$EXPORT/Port Notch.app"
  rm -rf "$APP"
  ditto "$EXPORT/Port Notch.app" "$APP"
else
  ./build.sh
fi

# The app next to a shortcut to Applications. dmg-layout is the Finder window's saved look.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Port Notch.app"
ln -s /Applications "$STAGE/Applications"
[ -f Resources/dmg-layout ] && cp Resources/dmg-layout "$STAGE/.DS_Store"
rm -f "$DMG"
hdiutil create -quiet -volname "Port Notch" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
echo "Built $DMG"
spctl --assess --type execute -v "$APP" 2>&1 || echo "NOT NOTARIZED: other Macs will block it. Run ./release.sh --notarize"
