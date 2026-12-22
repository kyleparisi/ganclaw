#!/bin/bash
# Builds GanclawDesktop.app from the Swift package so macOS TCC permissions
# (Accessibility and Screen Recording) stay attached to a proper .app bundle.
#
# Usage: ./build-app.sh [install_dir]
#   Default install_dir: "$HOME/Library/Application Support/ganclaw"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="${1:-$HOME/Library/Application Support/ganclaw}"
APP_DIR="$INSTALL_DIR/GanclawDesktop.app"
BUNDLE_ID="dev.ganclaw.desktop"

command -v swift >/dev/null 2>&1 || {
  echo "swift toolchain not found. Install Xcode Command Line Tools with: xcode-select --install" >&2
  exit 1
}

cd "$SCRIPT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/GanclawDesktop"
[ -x "$BIN_PATH" ] || { echo "Built binary not found at $BIN_PATH" >&2; exit 1; }

mkdir -p "$APP_DIR/Contents/MacOS"
# Remove before copying so macOS creates a fresh inode instead of modifying a
# running signed Mach-O binary in place.
rm -f "$APP_DIR/Contents/MacOS/GanclawDesktop"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/GanclawDesktop"
chmod 755 "$APP_DIR/Contents/MacOS/GanclawDesktop"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>GanclawDesktop</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>GanclawDesktop</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAccessibilityUsageDescription</key><string>Ganclaw Desktop reads UI accessibility trees and sends clicks/keystrokes when requested by your agents.</string>
  <key>NSScreenCaptureUsageDescription</key><string>Ganclaw Desktop captures window or screen snapshots when requested by your agents.</string>
  <key>NSMicrophoneUsageDescription</key><string>Ganclaw Desktop captures microphone audio when you use local voice commands or Gemini Live mode in the command bar.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Ganclaw Desktop uses on-device Apple Speech recognition for instant local voice commands.</string>
</dict>
</plist>
EOF

SIGN_ID="${GANCLAW_CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  # Prefer an installed Apple Development certificate so macOS TCC permissions
  # survive rebuilds; fall back to ad-hoc signing with a fixed bundle identifier.
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
fi

if [ -n "$SIGN_ID" ]; then
  if codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_DIR" 2>/dev/null; then
    echo "Signed $APP_DIR with '$SIGN_ID'"
  else
    echo "Warning: signing with '$SIGN_ID' failed (keychain may be locked); falling back to ad-hoc signature" >&2
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
    echo "Ad-hoc signed $APP_DIR (run locally with an unlocked keychain to use '$SIGN_ID')"
  fi
else
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
  echo "Ad-hoc signed $APP_DIR (TCC permissions may need re-granting after rebuilds)"
fi

echo "Built $APP_DIR"
