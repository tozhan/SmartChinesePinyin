#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_APP="$ROOT/release/SmartPinyin.app"
DEST_APP="$HOME/Library/Input Methods/SmartPinyin.app"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if [[ ! -d "$SRC_APP" ]]; then
  echo "ERROR: $SRC_APP not found. Run ./scripts/package_release.sh first." >&2
  exit 1
fi

echo "==> [1/6] 清理系统级冲突副本 /Library/Input Methods/SmartPinyin.app ..."
killall -9 SmartPinyinIM 2>/dev/null || true
if [[ -d "/Library/Input Methods/SmartPinyin.app" ]]; then
  sudo rm -rf "/Library/Input Methods/SmartPinyin.app"
fi

echo "==> [2/6] 注销工作区构建副本的 LaunchServices 记录，避免重复冲突 ..."
for stale in "$ROOT/dist/SmartPinyin.app" "$ROOT/release/SmartPinyin.app" "$ROOT/release/SmartPinyin-Intel.app"; do
  [[ -d "$stale" ]] && "$LSREG" -u "$stale" 2>/dev/null || true
done

echo "==> [3/6] 安装完整独立离线版 SmartPinyin.app 到 ~/Library/Input Methods/ ..."
rm -rf "$DEST_APP"
mkdir -p "$HOME/Library/Input Methods" "$HOME/Library/Application Support/SmartPinyin"
ditto "$SRC_APP" "$DEST_APP"
cp "$ROOT/llm_engine/server.py" "$DEST_APP/Contents/Resources/llm_engine/server.py"
xattr -cr "$DEST_APP" 2>/dev/null || true

SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
  codesign --force --options runtime --timestamp=none --sign "$SIGN_ID" "$DEST_APP"
else
  codesign --force --sign - "$DEST_APP"
fi
codesign --verify --deep --strict "$DEST_APP"
cp "$DEST_APP/Contents/Resources/lexicon.sqlite" "$HOME/Library/Application Support/SmartPinyin/lexicon.sqlite"

echo "==> [4/6] 配置并重启本地离线 LLM LaunchAgent ..."
PY_BIN="$DEST_APP/Contents/Resources/python/bin/python3"
PY_HOME="$DEST_APP/Contents/Resources/python"
SERVER_PY="$DEST_APP/Contents/Resources/llm_engine/server.py"
MODEL_DIR="$DEST_APP/Contents/Resources/models/Qwen2.5-0.5B-4bit"
DATA_DIR="$DEST_APP/Contents/Resources/data"
PLIST="$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist"

launchctl bootout "gui/$(id -u)/com.smartpinyin.llmd" 2>/dev/null || true
pkill -f "llm_engine/server.py" 2>/dev/null || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smartpinyin.llmd</string>
    <key>ProgramArguments</key>
    <array>
        <string>${PY_BIN}</string>
        <string>${SERVER_PY}</string>
        <string>--model</string>
        <string>${MODEL_DIR}</string>
        <string>--cache-dir</string>
        <string>${DATA_DIR}</string>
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
        <key>PYTHONDONTWRITEBYTECODE</key>
        <string>1</string>
        <key>PYTHONNOUSERSITE</key>
        <string>1</string>
        <key>PYTHONHOME</key>
        <string>${PY_HOME}</string>
    </dict>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "==> [5/6] 清理旧缓存、注册输入法并重启系统输入法服务 ..."
USER_CACHE_DIR="$(getconf DARWIN_USER_CACHE_DIR)"
find "$USER_CACHE_DIR" -maxdepth 2 -name 'com.apple.IntlDataCache.le*' -delete 2>/dev/null || true

"$LSREG" -f "$DEST_APP"
killall -9 SmartPinyinIM 2>/dev/null || true
killall KeyboardSettings 2>/dev/null || true
killall TextInputSwitcher 2>/dev/null || true
killall imklaunchagent 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true
sleep 1.2

env PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 PYTHONHOME="$PY_HOME" "$PY_BIN" -c '
import ctypes, os
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
carbon = ctypes.CDLL("/System/Library/Frameworks/Carbon.framework/Carbon")
cf.CFURLCreateFromFileSystemRepresentation.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool]
cf.CFURLCreateFromFileSystemRepresentation.restype = ctypes.c_void_p
cf.CFRelease.argtypes = [ctypes.c_void_p]
carbon.TISRegisterInputSource.argtypes = [ctypes.c_void_p]
carbon.TISRegisterInputSource.restype = ctypes.c_int32
p = os.path.expanduser("~/Library/Input Methods/SmartPinyin.app").encode("utf-8")
u = cf.CFURLCreateFromFileSystemRepresentation(None, p, len(p), True)
print("TISRegisterInputSource status:", carbon.TISRegisterInputSource(u))
cf.CFRelease(u)
'

open -g "$DEST_APP"
sleep 1.5

echo "==> [6/6] 校验安装状态 ..."
codesign --verify --deep --strict "$DEST_APP"
swift - <<'SWIFT'
import AppKit
import Carbon
import Foundation
let props = [kTISPropertyInputSourceID as String: "com.smartpinyin.inputmethod.SmartPinyin.hans"] as CFDictionary
if let list = TISCreateInputSourceList(props, true)?.takeRetainedValue() as? [TISInputSource] {
    print("TIS matches:", list.count)
    for src in list {
        let icon = TISGetInputSourceProperty(src, kTISPropertyIconImageURL).map { (Unmanaged<CFURL>.fromOpaque($0).takeUnretainedValue() as URL).path } ?? "nil"
        print("  -> path:", icon, "| enable:", TISEnableInputSource(src))
    }
}
_ = dlopen("/System/Library/PrivateFrameworks/TextInputMenuUI.framework/TextInputMenuUI", RTLD_NOW)
let isCls = NSClassFromString("InputSource") as! NSObject.Type
let owner = isCls.perform(NSSelectorFromString("currentInputSourceOwner"))!.takeUnretainedValue()
let arr = isCls.perform(NSSelectorFromString("inputSourceArrayForOwner:"), with: owner)?.takeUnretainedValue() as? [NSObject] ?? []
print("当前顶部菜单栏已启用输入法 (\(arr.count)):")
for item in arr {
    print("  • \(item.value(forKey: "displayName") ?? "nil")")
}
SWIFT
echo "✅ 安装完成！请点击顶部菜单栏输入法图标或「系统设置 → 键盘 → 输入法」查看 SmartChinesePinyin。"
