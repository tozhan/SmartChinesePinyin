#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IM_DIR="$HOME/Library/Input Methods"
DEST_IM="$IM_DIR/SmartPinyin.app"
APP_SUPPORT="$HOME/Library/Application Support/SmartPinyin"

if [[ ! -d "$ROOT/dist/SmartPinyin.app" ]]; then
  "$ROOT/scripts/build_apps.sh"
fi

mkdir -p "$IM_DIR" "$APP_SUPPORT"

echo "==> Installing SmartPinyin.app to $IM_DIR ..."
rm -rf "$DEST_IM" "$IM_DIR/SmartPinyinStudio.app"
cp -R "$ROOT/dist/SmartPinyin.app" "$DEST_IM"

if [[ -f "$ROOT/data/lexicon.sqlite" ]]; then
  cp "$ROOT/data/lexicon.sqlite" "$APP_SUPPORT/lexicon.sqlite"
fi

echo "==> Restarting SmartPinyinIM & TextInputMenuAgent so new binary loads immediately ..."
killall -9 SmartPinyinIM SmartPinyinStudio 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true

echo "==> Registering input source with macOS Text Input Services ..."
swift - <<SWIFT "$DEST_IM"
import Carbon
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
let status = TISRegisterInputSource(url)
print("TISRegisterInputSource status:", status)
SWIFT

killall TextInputMenuAgent 2>/dev/null || true

echo "==> Installing LaunchAgent for auto-starting the 100% offline MLX LLM daemon ..."
LAUNCH_AGENTS="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_AGENTS/com.smartpinyin.llmd.plist"
mkdir -p "$LAUNCH_AGENTS"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smartpinyin.llmd</string>
    <key>ProgramArguments</key>
    <array>
        <string>$ROOT/llm_engine/.venv/bin/python</string>
        <string>$ROOT/llm_engine/server.py</string>
        <string>--socket</string>
        <string>/tmp/smart_pinyin_llm.sock</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/smart_pinyin_llm.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/smart_pinyin_llm.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HF_HUB_OFFLINE</key>
        <string>1</string>
        <key>TRANSFORMERS_OFFLINE</key>
        <string>1</string>
    </dict>
</dict>
</plist>
EOF

launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST" 2>/dev/null || true

echo ""
echo "✅ SmartChinesePinyin system input method installed!"
echo "   下一步启用或使用系统输入法："
echo "   1. 打开「系统设置」→「键盘」→「文字输入 / 输入法」→ 点击「编辑...」"
echo "   2. 在「简体中文」下选择「SmartChinesePinyin」并添加"
echo "   3. 切换到 SmartChinesePinyin 后即可在任意 macOS 应用中使用（顶部菜单栏可打开偏好设置与小鹤双拼键位图）"
