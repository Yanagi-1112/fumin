#!/bin/bash
# Fumin.app をユニバーサルビルドし、/Applications/Fumin.app（または第1引数）へ配置する。再実行OK。
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-/Applications/Fumin.app}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fumin-build.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

STAGE_APP="$TMP_DIR/Fumin.app"
MACOS="$STAGE_APP/Contents/MacOS"
RES="$STAGE_APP/Contents/Resources"

echo "▶ ステージングディレクトリ作成"
mkdir -p "$MACOS" "$RES"

echo "▶ Info.plist 作成"
cat > "$STAGE_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Fumin</string>
  <key>CFBundleDisplayName</key><string>Fumin</string>
  <key>CFBundleIdentifier</key><string>com.yanagi.fumin</string>
  <key>CFBundleExecutable</key><string>Fumin</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3.0</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

echo "▶ Swift コンパイル（ユニバーサル: Apple Silicon + Intel・並列ビルド）"
COMMON_FLAGS=(-O -whole-module-optimization -swift-version 5 -framework Cocoa -framework ServiceManagement -framework IOKit)
swiftc "${COMMON_FLAGS[@]}" -target arm64-apple-macos13 \
  -o "$MACOS/Fumin-arm64" "$SRC_DIR/Fumin.swift" &
PID_ARM=$!
swiftc "${COMMON_FLAGS[@]}" -target x86_64-apple-macos13 \
  -o "$MACOS/Fumin-x86_64" "$SRC_DIR/Fumin.swift" &
PID_X64=$!

wait "$PID_ARM"
wait "$PID_X64"

lipo -create -output "$MACOS/Fumin" "$MACOS/Fumin-arm64" "$MACOS/Fumin-x86_64"
rm -f "$MACOS/Fumin-arm64" "$MACOS/Fumin-x86_64"

echo "▶ アドホック署名（ログイン項目登録に必要）"
codesign --force --sign - --identifier com.yanagi.fumin "$STAGE_APP"

# 配置先バイナリが稼働中なら安全終了（SIGTERM で disablesleep 0 へ戻し、サーバー維持設定は保持）
TARGET_BIN="${APP}/Contents/MacOS/Fumin"
find_running_pids() {
  ps -axo pid=,args= | awk -v bin="$TARGET_BIN" '
    {
      pid = $1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
      if ($0 == bin) print pid
    }
  ' || true
}

RUNNING_PIDS="$(find_running_pids)"
if [ -n "$RUNNING_PIDS" ]; then
  echo "▶ 稼働中の Fumin を安全に停止"
  for pid in $RUNNING_PIDS; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if [ -z "$(find_running_pids)" ]; then
      break
    fi
    sleep 0.2
  done
fi

echo "▶ 配置: $APP"
mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
mv "$STAGE_APP" "$APP"

echo "✅ 完成: $APP"
echo "   起動するには: open \"$APP\""
