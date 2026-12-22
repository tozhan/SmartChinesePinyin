#!/usr/bin/env bash
set -euo pipefail

# SmartChinesePinyin (智拼输入法) 一键安装脚本
# 适用于 macOS 14.0+ (Apple Silicon M1/M2/M3/M4 推荐；支持本地源码一键编译安装或生成可分发 .pkg/.dmg)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL_CHOICE="auto"
BUILD_DMG=0
SKIP_ENV=0
CHECK_ONLY=0
OPEN_SETTINGS=0
NON_INTERACTIVE=0

usage() {
  cat <<'EOF'
SmartChinesePinyin（智拼输入法）一键安装工具

用法:
  ./install.sh [选项]

选项:
  --model <auto|qwen3-1.7b|qwen2.5-0.5b|both>
                   指定本地离线大模型（默认: auto；本地缺失时全部自动下载/量化安装，
                   12GB+ 内存自动选 Qwen3-1.7B-Base-4bit，8GB 内存自动选 Qwen2.5-0.5B-4bit；
                   both 会同时安装两个模型以支持偏好设置一键热切换）
  --check-only     仅检查系统依赖、词库与本地模型是否齐全，不执行下载与安装
  --skip-env       跳过 Python/词库/模型环境检查（已初始化过环境时可大幅提速）
  --release-dmg    额外构建完全独立的离线 .pkg / .dmg 安装包（输出到 release/ 目录）
  --open-settings  安装完成后自动打开「系统设置 → 键盘」页面
  -y, --yes        非交互模式（自动确认默认选项）
  -h, --help       显示本帮助信息

示例:
  ./install.sh                         # 一键安装并启动输入法（缺失依赖与模型均自动下载）
  ./install.sh --model qwen3-1.7b      # 使用 Qwen3-1.7B-Base-4bit 高精度模型安装
  ./install.sh --model qwen2.5-0.5b    # 使用 Qwen2.5-0.5B-4bit 轻量极速模型安装
  ./install.sh --model both            # 同时安装双模型（支持在线热切换）
  ./install.sh --release-dmg           # 顺便生成可分享给其他 Mac 的 .dmg 离线安装包
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)
      MODEL_CHOICE="${2:-}"
      shift 2
      ;;
    --check-only)
      CHECK_ONLY=1
      shift
      ;;
    --skip-env)
      SKIP_ENV=1
      shift
      ;;
    --release-dmg)
      BUILD_DMG=1
      shift
      ;;
    --open-settings)
      OPEN_SETTINGS=1
      shift
      ;;
    -y|--yes)
      NON_INTERACTIVE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "错误: 未知参数 '$1'（运行 ./install.sh --help 查看用法）" >&2
      exit 1
      ;;
  esac
done

if [[ -t 1 ]]; then
  C_BOLD=$'\033[1m'
  C_BLUE=$'\033[34m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_RESET=$'\033[0m'
else
  C_BOLD=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_RESET=""
fi

step() { echo ""; echo "${C_BLUE}${C_BOLD}==> $*${C_RESET}"; }
ok()   { echo "${C_GREEN}  [OK] $*${C_RESET}"; }
warn() { echo "${C_YELLOW}  [WARN] $*${C_RESET}"; }
fail() { echo "${C_RED}  [ERROR] $*${C_RESET}" >&2; exit 1; }

echo "${C_BOLD}========================================================================${C_RESET}"
echo "${C_BOLD}  SmartChinesePinyin（智拼输入法）一键安装向导${C_RESET}"
echo "  100% 本地离线 AI 拼音输入法 · 全拼 + 小鹤双拼 · 中英双模式"
echo "${C_BOLD}========================================================================${C_RESET}"

# ------------------------------------------------------------------------------
# 1. System & toolchain preflight check
# ------------------------------------------------------------------------------
step "[1/6] 检测系统环境与构建依赖 ..."

[[ "$(uname -s)" == "Darwin" ]] || fail "本输入法仅支持 macOS 系统。"

OS_VER="$(sw_vers -productVersion)"
OS_MAJOR="${OS_VER%%.*}"
ARCH="$(uname -m)"
if [[ "$OS_MAJOR" -lt 14 ]]; then
  fail "需要 macOS 14.0 及以上版本，当前为 macOS ${OS_VER}。"
fi
ok "macOS ${OS_VER} (${ARCH})"

if [[ "$ARCH" != "arm64" ]]; then
  warn "检测到 Intel (${ARCH}) Mac：本地 MLX Metal GPU 推理仅支持 Apple Silicon，Intel 建议使用 ./scripts/package_release.sh --arch x86_64 打包 GGUF 版本。"
fi

# ------------------------------------------------------------------------------
# 2. Auto-detect & install all missing dependencies (Xcode CLT / uv / Python MLX / models / lexicon)
# ------------------------------------------------------------------------------
step "[2/6] 自动检查并补齐所有依赖（Swift 工具链 / Python MLX / 离线模型 / 113 万词库）..."

DEP_ARGS=(--model "$MODEL_CHOICE")
[[ "$NON_INTERACTIVE" == "1" ]] && DEP_ARGS+=(--yes)

if [[ "$CHECK_ONLY" == "1" ]]; then
  "$ROOT/scripts/ensure_dependencies.sh" "${DEP_ARGS[@]}" --check-only
  exit $?
fi

if [[ "$SKIP_ENV" == "0" ]]; then
  "$ROOT/scripts/ensure_dependencies.sh" "${DEP_ARGS[@]}"
else
  [[ -f "$ROOT/data/lexicon.sqlite" ]] || fail "缺少 data/lexicon.sqlite，请去掉 --skip-env 以自动构建词库。"
  ok "已跳过依赖检查（--skip-env）"
fi

SELECTED_MODEL_NAME=""
case "$MODEL_CHOICE" in
  auto|both)
    if [[ -f "$ROOT/models/Qwen3-1.7B-Base-4bit/config.json" ]]; then
      SELECTED_MODEL_NAME="Qwen3-1.7B-Base-4bit"
    elif [[ -f "$ROOT/models/Qwen2.5-0.5B-4bit/config.json" ]]; then
      SELECTED_MODEL_NAME="Qwen2.5-0.5B-4bit"
    else
      fail "未找到可用的本地离线模型，请去掉 --skip-env 重新运行 ./install.sh 自动下载。"
    fi
    ;;
  qwen3-1.7b|Qwen3-1.7B-Base-4bit)
    SELECTED_MODEL_NAME="Qwen3-1.7B-Base-4bit"
    ;;
  qwen2.5-0.5b|Qwen2.5-0.5B-4bit)
    SELECTED_MODEL_NAME="Qwen2.5-0.5B-4bit"
    ;;
  *)
    fail "不支持的模型选项 '$MODEL_CHOICE'（可选: auto | qwen3-1.7b | qwen2.5-0.5b | both）"
    ;;
esac
[[ -f "$ROOT/models/$SELECTED_MODEL_NAME/config.json" ]] || fail "模型目录缺失: models/$SELECTED_MODEL_NAME"
ok "已选定默认本地模型: $SELECTED_MODEL_NAME"

# Persist user's chosen model so the daemon boots directly with it
APP_SUPPORT="$HOME/Library/Application Support/SmartPinyin"
mkdir -p "$APP_SUPPORT"
printf "%s\n" "$SELECTED_MODEL_NAME" > "$APP_SUPPORT/selected_model.txt"

# ------------------------------------------------------------------------------
# 3. Build & sign macOS IMKit app bundle
# ------------------------------------------------------------------------------
step "[3/6] 编译 Release 版本并签名 SmartPinyin.app ..."
"$ROOT/scripts/build_apps.sh"
ok "SmartPinyin.app 编译与签名完成"

# ------------------------------------------------------------------------------
# 4. Install to ~/Library/Input Methods, register TIS & launch offline MLX daemon
# ------------------------------------------------------------------------------
step "[4/6] 安装到 macOS 输入法目录、注册输入源并启动离线 AI 服务 ..."
"$ROOT/scripts/install_imkit.sh"
ok "系统输入法与 LaunchAgent 安装完成"

# ------------------------------------------------------------------------------
# 5. Optional: Build standalone redistributable .pkg & .dmg
# ------------------------------------------------------------------------------
if [[ "$BUILD_DMG" == "1" ]]; then
  step "[5/6] 构建独立离线 .pkg / .dmg 安装包 ..."
  "$ROOT/scripts/package_release.sh" --arch "$ARCH" --model "$MODEL_CHOICE"
  ok "发行包已生成在 $ROOT/release/"
else
  step "[5/6] 跳过 .dmg 离线发行包构建（如需打包分享给其他 Mac，可加 --release-dmg）"
fi

# ------------------------------------------------------------------------------
# 6. Live health check (Unix Socket ping + Accessibility status)
# ------------------------------------------------------------------------------
step "[6/6] 正在校验本地离线 AI 服务与系统权限状态 ..."

SOCK_PATH="/tmp/smart_pinyin_llm.sock"
PING_OK=0
for _ in $(seq 1 25); do
  if [[ -S "$SOCK_PATH" ]]; then
    PING_OUT="$("$ROOT/llm_engine/.venv/bin/python" - <<'PY' 2>/dev/null || true
import json, socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(2.0)
s.connect("/tmp/smart_pinyin_llm.sock")
s.sendall(b'{"action":"ping"}\n')
data = b""
while b"\n" not in data:
    c = s.recv(4096)
    if not c: break
    data += c
s.close()
obj = json.loads(data.decode("utf-8"))
if obj.get("ok"):
    print(f"{obj.get('model_name')} | mem={obj.get('active_mem_mb')}MB | vocab={obj.get('vocab_indexed')}")
PY
)"
    if [[ -n "$PING_OUT" ]]; then
      ok "本地离线 AI 守护进程运行正常: ${PING_OUT}"
      PING_OK=1
      break
    fi
  fi
  sleep 0.5
done

if [[ "$PING_OK" == "0" ]]; then
  warn "本地 AI 守护进程仍在后台预热（首次加载模型约需 3-10 秒），可运行 tail -f /tmp/smart_pinyin_llm.log 查看进度。"
fi

echo ""
echo "${C_GREEN}${C_BOLD}========================================================================${C_RESET}"
echo "${C_GREEN}${C_BOLD}  SmartChinesePinyin（智拼输入法）安装完成！${C_RESET}"
echo "${C_GREEN}${C_BOLD}========================================================================${C_RESET}"
echo ""
echo "${C_BOLD}快速启用（仅首次需要）：${C_RESET}"
echo "  1. 打开「系统设置 → 键盘 → 文字输入 / 输入法 → 编辑...」"
echo "  2. 点击左下角「+」，在「简体中文」下添加「SmartChinesePinyin」"
echo "     （如果系统已自动启用，直接按地球键 / Ctrl+Space 即可切换到 SmartChinesePinyin）"
echo "  3. （推荐）前往「系统设置 → 隐私与安全性 → 辅助功能」，勾选「SmartPinyin」"
echo "     以启用窗口前文上下文阅读、自动切换光标跟踪与 Tab/Enter 防穿透。"
echo ""
echo "${C_BOLD}核心上手提示：${C_RESET}"
echo "  • 双击 Command（⌘ ⌘）或点击顶部菜单栏「中 / En」图标：切换中英文模式"
echo "  • Ctrl + Shift + S：切换全拼 / 小鹤双拼"
echo "  • 空格 / Tab / 1-9：选词上屏；左⌘（可自定义）：采纳上屏后 AI 续写"
echo "  • 详细教程请阅读: $ROOT/docs/USER_GUIDE.md"
echo ""

if [[ "$OPEN_SETTINGS" == "1" ]]; then
  open "x-apple.systempreferences:com.apple.Keyboard-Settings.extension" 2>/dev/null || true
fi
