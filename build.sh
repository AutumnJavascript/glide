#!/bin/sh
# Builds the sender once and packages it two ways:
#
#   ./sender   plain CLI binary (same as before)
#   Glide.app  menu bar app: double-click to run, no Dock icon, permission
#              prompts attach to "Glide" instead of the terminal
#
# Usage:  ./build.sh && open Glide.app
set -eu
cd "$(dirname "$0")"

swiftc -O sender.swift -o sender

APP=Glide.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp sender "$APP/Contents/MacOS/glide"
cp assets/Glide.icns "$APP/Contents/Resources/Glide.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
    <key>CFBundleName</key>                  <string>Glide</string>
    <key>CFBundleDisplayName</key>           <string>Glide</string>
    <key>CFBundleIconFile</key>               <string>Glide.icns</string>
    <key>CFBundleIdentifier</key>            <string>dev.glide.sender</string>
    <key>CFBundleExecutable</key>            <string>glide</string>
    <key>CFBundlePackageType</key>           <string>APPL</string>
    <key>CFBundleVersion</key>               <string>3</string>
    <key>CFBundleShortVersionString</key>    <string>3.0</string>
    <key>LSMinimumSystemVersion</key>        <string>12.0</string>
    <!-- status item only: no Dock icon, no app switcher entry -->
    <key>LSUIElement</key>                   <true/>
    <key>NSHighResolutionCapable</key>       <true/>
</dict>
</plist>
PLIST

# Signing matters more than it looks. An ad-hoc signature produces a designated
# requirement of `cdhash H"..."`, i.e. a hash of this exact binary, so TCC sees
# every rebuild as a brand-new app and silently drops the Accessibility / Input
# Monitoring grant. A real identity produces a requirement keyed to the bundle
# id and certificate instead, so the grant survives rebuilds.
IDENTITY=${CODESIGN_IDENTITY:-}
if [ -z "$IDENTITY" ]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE 's/.*"((Apple Development|Developer ID Application)[^"]*)".*/\1/p' \
        | head -1)
fi

if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" "$APP" >/dev/null
    echo "signed as: $IDENTITY"
    echo "  (permissions survive rebuilds; grant them once)"
else
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
    echo "warning: no codesigning identity found; ad-hoc signing means macOS" >&2
    echo "         forgets the permission after every rebuild." >&2
    echo "         Set CODESIGN_IDENTITY=\"Apple Development: you (TEAMID)\" to fix." >&2
fi

echo "built ./sender and $APP"
