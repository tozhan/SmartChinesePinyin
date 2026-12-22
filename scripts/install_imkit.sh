#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_imkit_common.sh
source "$ROOT/scripts/_imkit_common.sh"

IM_DIR="$HOME/Library/Input Methods"
DEST_IM="$IM_DIR/SmartPinyin.app"
APP_SUPPORT="$HOME/Library/Application Support/SmartPinyin"

if [[ ! -d "$ROOT/dist/SmartPinyin.app" ]]; then
  "$ROOT/scripts/build_apps.sh"
fi

mkdir -p "$IM_DIR" "$APP_SUPPORT"

echo "==> Installing SmartPinyin.app to $IM_DIR ..."
sp_unregister_workspace_bundles "$ROOT"
rm -rf "$DEST_IM"
cp -R "$ROOT/dist/SmartPinyin.app" "$DEST_IM"

if [[ -f "$ROOT/data/lexicon.sqlite" ]]; then
  cp "$ROOT/data/lexicon.sqlite" "$APP_SUPPORT/lexicon.sqlite"
fi

echo "==> Registering & enabling input source with macOS Text Input Services ..."
sp_register_and_enable_imkit "$DEST_IM"

echo "==> Installing LaunchAgent for auto-starting the 100% offline MLX LLM daemon (local workspace dev mode) ..."
DEFAULT_MODEL="$ROOT/models/Qwen2.5-0.5B-4bit"
if [[ -f "$ROOT/models/Qwen3-1.7B-Base-4bit/config.json" ]]; then
  DEFAULT_MODEL="$ROOT/models/Qwen3-1.7B-Base-4bit"
fi
sp_write_llmd_launchagent \
  "$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist" \
  "$ROOT/llm_engine/.venv/bin/python" \
  "$ROOT/llm_engine/server.py" \
  "$DEFAULT_MODEL" \
  "$ROOT/data"

echo ""
echo "✅ SmartChinesePinyin system input method installed!"
echo "   下一步启用或使用系统输入法："
echo "   1. 打开「系统设置」→「键盘」→「文字输入 / 输入法」→ 点击「编辑...」"
echo "   2. 在「简体中文」下选择「SmartChinesePinyin」并添加"
echo "   3. 切换到 SmartChinesePinyin 后即可在任意 macOS 应用中使用（顶部菜单栏可打开偏好设置与小鹤双拼键位图）"
