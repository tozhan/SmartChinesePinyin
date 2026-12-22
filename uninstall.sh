#!/usr/bin/env bash
set -euo pipefail

# SmartChinesePinyin (智拼输入法) 一键干净卸载脚本
# 同时兼容源码安装（~/Library/Input Methods）与独立发行版安装（/Library/Input Methods）

PURGE_DATA=0
ASSUME_YES=0

usage() {
  cat <<'EOF'
SmartChinesePinyin（智拼输入法）一键卸载工具

用法:
  ./uninstall.sh [选项]

选项:
  --purge-data   同时删除个人词库、打字统计与偏好设置
  -y, --yes      跳过交互确认，直接执行卸载
  -h, --help     显示本帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge-data)
      PURGE_DATA=1
      shift
      ;;
    -y|--yes)
      ASSUME_YES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "错误: 未知参数 '$1'（运行 ./uninstall.sh --help 查看用法）" >&2
      exit 1
      ;;
  esac
done

echo "========================================================================"
echo "  卸载 SmartChinesePinyin（智拼输入法）"
echo "========================================================================"
echo ""

if [[ "$ASSUME_YES" == "0" ]]; then
  read -r -p "确定要卸载 SmartChinesePinyin 吗？[y/N] " CONFIRM
  if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "已取消卸载。"
    exit 0
  fi
fi

UID_NUM="$(id -u)"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

echo "==> [1/4] 停止本地离线 AI 守护进程与输入法进程 ..."
launchctl bootout "gui/${UID_NUM}/com.smartpinyin.llmd" 2>/dev/null || true
launchctl unload "$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist"
pkill -f "llm_engine/server\.py" 2>/dev/null || true
killall -9 SmartPinyinIM 2>/dev/null || true
rm -f /tmp/smart_pinyin_llm.sock /tmp/smart_pinyin_llm.log

echo "==> [2/4] 在 macOS Text Input Services 中停用 SmartChinesePinyin 输入源 ..."
if command -v swift >/dev/null 2>&1; then
  swift - <<'SWIFT' 2>/dev/null || true
import Carbon
import Foundation
let filter = [kTISPropertyBundleID!: "com.smartpinyin.inputmethod.SmartPinyin" as CFString] as CFDictionary
if let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] {
    for src in list {
        _ = TISDisableInputSource(src)
    }
}
SWIFT
fi

echo "==> [3/4] 移除已安装的 SmartPinyin.app 应用包 ..."
for APP_PATH in "$HOME/Library/Input Methods/SmartPinyin.app" "/Library/Input Methods/SmartPinyin.app"; do
  if [[ -d "$APP_PATH" ]]; then
    "$LSREG" -u "$APP_PATH" 2>/dev/null || true
    if [[ "$APP_PATH" == /Library/* ]]; then
      echo "    移除系统目录副本（需要管理员密码）: $APP_PATH"
      sudo rm -rf "$APP_PATH"
    else
      rm -rf "$APP_PATH"
    fi
  fi
done

CACHE_DIR="$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
if [[ -n "$CACHE_DIR" && -d "$CACHE_DIR" ]]; then
  find "$CACHE_DIR" -maxdepth 2 -name 'com.apple.IntlDataCache.le*' -delete 2>/dev/null || true
fi
killall imklaunchagent 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true

echo "==> [4/4] 处理个人词库与偏好设置 ..."
if [[ "$PURGE_DATA" == "0" && "$ASSUME_YES" == "0" ]]; then
  read -r -p "是否同时删除个人词库、打字统计与偏好设置？[y/N] " DEL_DATA
  if [[ "$DEL_DATA" =~ ^[Yy]$ ]]; then
    PURGE_DATA=1
  fi
fi

if [[ "$PURGE_DATA" == "1" ]]; then
  rm -rf "$HOME/Library/Application Support/SmartPinyin"
  defaults delete com.smartpinyin.inputmethod 2>/dev/null || true
  defaults delete com.smartpinyin.inputmethod.SmartPinyin 2>/dev/null || true
  echo "    已彻底清除个人词库、打字统计与偏好设置。"
else
  echo "    已保留个人词库于 ~/Library/Application Support/SmartPinyin。"
fi

echo ""
echo "✅ SmartChinesePinyin 已卸载完成！"
