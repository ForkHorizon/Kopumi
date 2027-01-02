#!/bin/sh
# Build Kopumi.app and launch it. Usage: ./run.sh [release]
#   SIGN_ID=…        signing identity (default: your "Apple Development" cert, else ad-hoc).
#                    A real identity keeps macOS's Accessibility grant across rebuilds.
#   CODESIGN_FLAGS=… extra codesign flags (release.sh passes hardened runtime + timestamp)
#   VERSION=…        CFBundleShortVersionString (default 0.1)
#   NO_LAUNCH=1      build and sign only
set -e
cd "$(dirname "$0")"
CONF=${1:-debug}
swift build -c "$CONF"

APP=.build/Kopumi.app
# Stop the running copy before its bundle is replaced: a process whose bundle changed on disk
# loses macOS's trust while its key tap is still installed, and that stalls input system-wide.
[ -n "$NO_LAUNCH" ] || pkill -x Kopumi || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
cp ".build/$CONF/Kopumi" "$APP/Contents/MacOS/"
# Icon master: `.build/debug/Kopumi --icon icon.png`, then sips + iconutil into Resources/AppIcon.icns
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.daliys.kopumi</string>
  <key>CFBundleName</key><string>Kopumi</string>
  <key>CFBundleExecutable</key><string>Kopumi</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION:-0.1}</string>
  <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Kopumi sends pictures and files directly to your other devices on the same Wi-Fi.</string>
  <key>NSBonjourServices</key><array><string>_kopumi._tcp</string></array>
</dict></plist>
EOF
# "Open at login" (Autostart.swift). Crashed, not SuccessfulExit: exit(1) after an error message
# must not bring the message back.
AGENT=com.daliys.kopumi.autostart
cat > "$APP/Contents/Library/LaunchAgents/$AGENT.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$AGENT</string>
  <key>BundleProgram</key><string>Contents/MacOS/Kopumi</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>Crashed</key><true/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
# The actions for Apple's Shortcuts app (Shortcuts.swift). Shortcuts only knows an app's actions from
# this folder, and only Xcode has the tool that makes it. Its input comes from `swift build`: the
# constant values of each source file, listed in the build's output map (old files may lie next to them).
xcrun --find appintentsmetadataprocessor >/dev/null 2>&1 || {
  echo "The Shortcuts actions need Xcode (the Command Line Tools lack appintentsmetadataprocessor)." >&2
  echo "Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
}
BIN=$(swift build -c "$CONF" --show-bin-path)  # …/out/Products/Debug
OBJ=${BIN%/Products/*}/Intermediates.noindex/Kopumi.build/${BIN##*/}/Kopumi-p.build/Objects-normal/arm64
CONSTS=.build/shortcuts-$CONF.list
sed -n 's/.*"const-values" : "\(.*\)".*/\1/p' "$OBJ/Kopumi-OutputFileMap.json" > "$CONSTS"
XCODE=$(xcode-select -p)
xcrun appintentsmetadataprocessor --force --no-app-shortcuts-localization \
  --output "$APP/Contents/Resources" --module-name Kopumi \
  --source-file-list "$OBJ/Kopumi.SwiftFileList" --swift-const-vals-list "$CONSTS" \
  --toolchain-dir "$XCODE/Toolchains/XcodeDefault.xctoolchain" \
  --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" \
  --xcode-version "$(xcodebuild -version | sed -n 's/^Build version //p')" \
  --platform-family macOS --deployment-target 26.0 --target-triple arm64-apple-macos26.0
ACTIONS=$(plutil -extract actions raw "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata" |
  sort | xargs)
[ "$ACTIONS" = "FindClipsIntent RecentClipsIntent SaveTextIntent" ] || {
  echo "The app bundle has the wrong Shortcuts actions: ${ACTIONS:-none}" >&2
  exit 1
}
DEV_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
SIGN_ID=${SIGN_ID:-${DEV_ID:--}}
# shellcheck disable=SC2086 # CODESIGN_FLAGS is a list of flags
codesign --force --sign "$SIGN_ID" $CODESIGN_FLAGS "$APP"
echo "Signed with: $SIGN_ID"
[ -n "$NO_LAUNCH" ] && exit 0

# Run binary directly so print() logs show in this terminal
"$APP/Contents/MacOS/Kopumi"
