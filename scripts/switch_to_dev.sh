#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYS_IM="/Library/Input Methods/SmartPinyin.app"

echo "==> [1/4] Checking system-wide formal installation at $SYS_IM ..."
if [[ -d "$SYS_IM" ]]; then
  echo "    Removing system-wide formal SmartPinyin.app (requires sudo password once) ..."
  sudo rm -rf "$SYS_IM"
  sudo pkgutil --forget com.smartpinyin.inputmethod.SmartPinyin.pkg 2>/dev/null || true
else
  echo "    System-wide $SYS_IM already absent."
fi

echo "==> [2/4] Stopping any old bundled processes ..."
killall -9 SmartPinyinIM 2>/dev/null || true
pkill -f "/Library/Input Methods/SmartPinyin.app" 2>/dev/null || true

echo "==> [3/4] Building & installing local debug/dev SmartPinyin.app to ~/Library/Input Methods/ ..."
"$ROOT/scripts/build_apps.sh"
"$ROOT/scripts/install_imkit.sh"

echo "==> [4/4] Verifying active paths (all processes should point to ~/Library/Input Methods & local workspace) ..."
sleep 2
ps aux | grep -iE 'SmartPinyin|server\.py' | grep -v grep || true
echo ""
echo "✅ 已切回本地调试版本！后续修改代码后只需运行："
echo "   ./scripts/build_apps.sh && ./scripts/install_imkit.sh"
