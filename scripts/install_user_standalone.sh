#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_imkit_common.sh
source "$ROOT/scripts/_imkit_common.sh"

SRC_APP="$ROOT/release/SmartPinyin.app"
DEST_APP="$HOME/Library/Input Methods/SmartPinyin.app"

if [[ ! -d "$SRC_APP" ]]; then
  echo "ERROR: $SRC_APP not found. Run ./scripts/package_release.sh first." >&2
  exit 1
fi

echo "==> [1/5] 清理系统级冲突副本 /Library/Input Methods/SmartPinyin.app ..."
killall -9 SmartPinyinIM 2>/dev/null || true
if [[ -d "/Library/Input Methods/SmartPinyin.app" ]]; then
  sudo rm -rf "/Library/Input Methods/SmartPinyin.app"
fi

echo "==> [2/5] 注销工作区构建副本的 LaunchServices 记录，避免重复冲突 ..."
sp_unregister_workspace_bundles "$ROOT"

echo "==> [3/5] 安装完整独立离线版 SmartPinyin.app 到 ~/Library/Input Methods/ ..."
rm -rf "$DEST_APP"
mkdir -p "$HOME/Library/Input Methods" "$HOME/Library/Application Support/SmartPinyin"
ditto "$SRC_APP" "$DEST_APP"
cp "$ROOT/llm_engine/server.py" "$DEST_APP/Contents/Resources/llm_engine/server.py"
xattr -cr "$DEST_APP" 2>/dev/null || true

SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
  codesign --force --deep --sign "$SIGN_ID" "$DEST_APP"
else
  codesign --force --deep --sign - "$DEST_APP"
fi
codesign --verify --deep --strict "$DEST_APP"
cp "$DEST_APP/Contents/Resources/lexicon.sqlite" "$HOME/Library/Application Support/SmartPinyin/lexicon.sqlite"

echo "==> [4/5] 配置并重启本地离线 LLM LaunchAgent ..."
BUNDLED_MODEL="$DEST_APP/Contents/Resources/models/Qwen2.5-0.5B-4bit"
if [[ -f "$DEST_APP/Contents/Resources/models/Qwen3-1.7B-Base-4bit/config.json" ]]; then
  BUNDLED_MODEL="$DEST_APP/Contents/Resources/models/Qwen3-1.7B-Base-4bit"
fi
sp_write_llmd_launchagent \
  "$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist" \
  "$DEST_APP/Contents/Resources/python/bin/python3" \
  "$DEST_APP/Contents/Resources/llm_engine/server.py" \
  "$BUNDLED_MODEL" \
  "$DEST_APP/Contents/Resources/data" \
  "$DEST_APP/Contents/Resources/python"

echo "==> [5/5] 清理旧缓存、注册输入法并校验安装状态 ..."
sp_register_and_enable_imkit "$DEST_APP"
sleep 1.2
codesign --verify --deep --strict "$DEST_APP"

swift - <<'SWIFT'
import AppKit
import Foundation
_ = dlopen("/System/Library/PrivateFrameworks/TextInputMenuUI.framework/TextInputMenuUI", RTLD_NOW)
if let isCls = NSClassFromString("InputSource") as? NSObject.Type,
   let owner = isCls.perform(NSSelectorFromString("currentInputSourceOwner"))?.takeUnretainedValue() {
    let arr = isCls.perform(NSSelectorFromString("inputSourceArrayForOwner:"), with: owner)?.takeUnretainedValue() as? [NSObject] ?? []
    print("当前顶部菜单栏已启用输入法 (\(arr.count)):")
    for item in arr {
        print("  • \(item.value(forKey: "displayName") ?? "nil")")
    }
}
SWIFT
echo "✅ 安装完成！请点击顶部菜单栏输入法图标或「系统设置 → 键盘 → 输入法」查看 SmartChinesePinyin。"
