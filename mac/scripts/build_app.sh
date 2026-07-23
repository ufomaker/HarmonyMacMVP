#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_ROOT="$(cd "$ROOT/.." && pwd)"
cd "$ROOT"
swift build -c release

if [[ -x "$PROJECT_ROOT/android-companion/gradlew" ]]; then
  export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
  (cd "$PROJECT_ROOT/android-companion" && ./gradlew :app:assembleDebug --offline >/dev/null)
fi

APP="$ROOT/dist/Harmony Mac协同.app"
CONTENTS="$APP/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$ROOT/.build/release/HarmonyMacMVP" "$CONTENTS/MacOS/HarmonyMacMVP"
if [[ -f "$PROJECT_ROOT/android-companion/app/build/outputs/apk/debug/app-debug.apk" ]]; then
  cp "$PROJECT_ROOT/android-companion/app/build/outputs/apk/debug/app-debug.apk" "$CONTENTS/Resources/android-input-bridge.apk"
fi
if [[ -f "$PROJECT_ROOT/third_party/scrcpy-server-v4.0" ]]; then
  cp "$PROJECT_ROOT/third_party/scrcpy-server-v4.0" "$CONTENTS/Resources/scrcpy-server-v4.0"
fi
if [[ -f "$PROJECT_ROOT/third_party/SCRCPY-LICENSE" ]]; then
  cp "$PROJECT_ROOT/third_party/SCRCPY-LICENSE" "$CONTENTS/Resources/SCRCPY-LICENSE"
fi
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>HarmonyMacMVP</string>
  <key>CFBundleIdentifier</key><string>com.aplier.harmonymacmvp.mac</string>
  <key>CFBundleName</key><string>Harmony Mac协同</string>
  <key>CFBundleDisplayName</key><string>Harmony Mac协同</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>连接同一局域网中的鸿蒙或 Android 手机进行屏幕协同与文件互传</string>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP"
echo "$APP"
