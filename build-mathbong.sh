#!/bin/bash
# Builds build/Jjabkydive-Mathbong.app and the Python environment it uses.
set -euo pipefail
cd "$(dirname "$0")"

support="$HOME/Library/Application Support/jjabkydive-mathbong"
app=build/Jjabkydive-Mathbong.app
mkdir -p "$support"

UV_PROJECT_ENVIRONMENT="$support/venv" uv sync --project agent --frozen --quiet
swift build --package-path app -c release

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp app/.build/release/Jjabkydive "$app/Contents/MacOS/"
cp agent/agent.py agent/blocks.py agent/mathbong*.py "$app/Contents/Resources/"
: > "$app/Contents/Resources/mathbong.enabled"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.jjabkydive.mathbong</string>
  <key>CFBundleName</key><string>Jjabkydive-Mathbong</string>
  <key>CFBundleExecutable</key><string>Jjabkydive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCalendarsWriteOnlyAccessUsageDescription</key><string>말한 일정을 캘린더에 넣을 때 써. 있는 일정은 읽지 않아.</string>
</dict></plist>
PLIST

# A real certificate keeps the macOS permissions across rebuilds; an ad-hoc signature (-) loses them.
identity=$(security find-identity -v -p codesigning | awk 'NR==1 && $2 ~ /^[0-9A-F]{40}$/ {print $2}')
codesign --force --options runtime --entitlements app/Jjabkydive.entitlements --sign "${identity:--}" "$app"

"$app/Contents/MacOS/Jjabkydive" --self-check
echo "built $app"
