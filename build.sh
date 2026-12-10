#!/bin/bash
# Builds ChargeMonitor.app next to this script.
# Pass --install to move it into /Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")"

APP=ChargeMonitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O Sources/*.swift -o "$APP/Contents/MacOS/ChargeMonitor"

if [[ ! -f AppIcon.icns ]]; then
    TMP=$(mktemp -d)
    swiftc make_icon.swift -o "$TMP/make_icon"
    "$TMP/make_icon" "$TMP/AppIcon.iconset"
    iconutil -c icns "$TMP/AppIcon.iconset" -o AppIcon.icns
    rm -rf "$TMP"
fi
cp AppIcon.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>ChargeMonitor</string>
    <key>CFBundleDisplayName</key><string>ChargeMonitor</string>
    <key>CFBundleExecutable</key><string>ChargeMonitor</string>
    <key>CFBundleIdentifier</key><string>local.chargemonitor</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.1</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x ChargeMonitor || true
    while pgrep -x ChargeMonitor > /dev/null; do sleep 0.2; done
    rm -rf /Applications/"$APP"
    # Move rather than copy so there's only one ChargeMonitor.app for macOS to index.
    mv "$APP" /Applications/
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/"$APP"
    open /Applications/"$APP"
    echo "Installed to /Applications/$APP"
fi
