#!/bin/zsh
# Builds LocalCast.app: the menu-bar app, with the localcast command inside it (as
# localcast-cli: the Mac disk ignores case, so "localcast" would overwrite "LocalCast").
#
# Signing: with a code-signing certificate from your keychain, macOS keeps LocalCast's
# permissions across rebuilds. Name it in SIGN_IDENTITY, or put its name in
# scripts/.sign-identity (not committed). Without one the app is signed ad hoc, and macOS
# treats every build as a new app and asks for permissions again.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product localcast
swift build -c release --product LocalCastApp

APP=build/LocalCast.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LocalCastApp "$APP/Contents/MacOS/LocalCast"
cp .build/release/localcast "$APP/Contents/MacOS/localcast-cli"
[ -f build/AppIcon.icns ] || swift scripts/make-icon.swift build/AppIcon.icns
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>LocalCast</string>
    <key>CFBundleDisplayName</key><string>LocalCast</string>
    <key>CFBundleIdentifier</key><string>local.localcast.app</string>
    <key>CFBundleExecutable</key><string>LocalCast</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.2</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>LocalCast finds TVs on your network and sends your screen, sound and videos to them.</string>
    <key>NSBonjourServices</key>
    <array><string>_googlecast._tcp</string></array>
    <key>NSAudioCaptureUsageDescription</key>
    <string>LocalCast sends your Mac's sound to the TV.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>LocalCast shows your screen or a window on the TV.</string>
</dict>
</plist>
PLIST

IDENTITY="${SIGN_IDENTITY:-$(cat scripts/.sign-identity 2>/dev/null || echo -)}"
codesign --force --sign "$IDENTITY" "$APP/Contents/MacOS/localcast-cli"
codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
if [ "$IDENTITY" = "-" ]; then echo "Built $APP (signed ad hoc)"; else echo "Built $APP (signed with $IDENTITY)"; fi
