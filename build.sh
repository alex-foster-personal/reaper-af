#!/bin/bash
# Release-build reaper-af and assemble build/reaper-af.app. Installs nothing.
# Extra arguments are passed to `swift build`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$HERE/build/reaper-af.app"
EXE="reaper-af"
cd "$HERE"
swift build -c release "$@"
BIN_DIR="$(swift build -c release "$@" --show-bin-path)"
[[ -x "$BIN_DIR/$EXE" ]] || { echo "[ERROR] build produced no $BIN_DIR/$EXE" >&2; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$EXE" "$APP/Contents/MacOS/$EXE"
cp "$HERE/sampler/responsible.py" "$APP/Contents/Resources/responsible.py"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>reaper-af</string>
  <key>CFBundleDisplayName</key><string>reaper-af</string>
  <key>CFBundleIdentifier</key><string>io.github.alex-foster-personal.reaper-af</string>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
# Ad-hoc signature: no certificate or keychain needed.
codesign --force --sign - "$APP"
echo "[OK] built $APP"
