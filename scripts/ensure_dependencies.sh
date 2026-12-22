#!/usr/bin/env bash
set -euo pipefail

# Unified dependency bootstrapper for SmartChinesePinyin.
# Automatically detects and installs ALL missing build & runtime dependencies:
#   1. Xcode Command Line Tools (swift / clang)
#   2. uv + CPython 3.13 + Python MLX virtual environment (mlx, mlx-lm, pypinyin, jieba, wordfreq, huggingface-hub)
#   3. Local offline MLX LLM model(s) (auto-download with HuggingFace + hf-mirror fallback & auto 4-bit quantization)
#   4. Rime-Ice Chinese dictionary corpus + 113w offline SQLite lexicon (`data/lexicon.sqlite`)
#   5. Pre-warmed Token-to-Pinyin vocab index cache (`data/token_pinyin_cache_*.json`)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_CHOICE="${SMART_PINYIN_MODEL:-auto}"
CHECK_ONLY=0
NON_INTERACTIVE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)
      MODEL_CHOICE="${2:-auto}"
      shift 2
      ;;
    --check-only)
      CHECK_ONLY=1
      shift
      ;;
    -y|--yes)
      NON_INTERACTIVE=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
用法: ./scripts/ensure_dependencies.sh [选项]

选项:
  --model <auto|qwen3-1.7b|qwen2.5-0.5b|both>
                指定需要自动确保就绪的本地模型（默认: auto）
  --check-only  仅检测依赖状态并打印报告，不执行下载或安装
  -y, --yes     非交互模式
EOF
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument '$1'" >&2
      exit 1
      ;;
  esac
done

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

log_info() { echo "    $*"; }
log_ok()   { echo "  [OK] $*"; }
log_warn() { echo "  [WARN] $*"; }
log_miss() { echo "  [MISSING] $*"; }

# ------------------------------------------------------------------------------
# 1. Xcode Command Line Tools (Swift toolchain)
# ------------------------------------------------------------------------------
ensure_swift_toolchain() {
  if command -v swift >/dev/null 2>&1 && xcode-select -p >/dev/null 2>&1; then
    log_ok "Swift 工具链已就绪: $(swift --version 2>&1 | head -n 1)"
    return 0
  fi

  if [[ "$CHECK_ONLY" == "1" ]]; then
    log_miss "缺少 Xcode Command Line Tools (swift)"
    return 1
  fi

  log_warn "未检测到 Xcode Command Line Tools，正在触发自动安装 (xcode-select --install) ..."
  xcode-select --install 2>/dev/null || true
  if [[ "$NON_INTERACTIVE" == "1" ]]; then
    echo "ERROR: 请先完成弹出的 Xcode Command Line Tools 安装弹窗，然后重新运行安装脚本。" >&2
    exit 1
  fi
  echo "    请在系统弹窗中点击「安装」，安装完成后按回车继续（或 Ctrl+C 取消）..."
  while ! (command -v swift >/dev/null 2>&1 && xcode-select -p >/dev/null 2>&1); do
    read -r -p "    安装完成后请按回车键继续校验... " _
  done
  log_ok "Swift 工具链安装完成: $(swift --version 2>&1 | head -n 1)"
}

# ------------------------------------------------------------------------------
# 2. uv + CPython 3.13 + Python MLX virtual environment
# ------------------------------------------------------------------------------
python_deps_ready() {
  local py="$ROOT/llm_engine/.venv/bin/python"
  [[ -x "$py" ]] || return 1
  "$py" -c "
import importlib.util, sys
pkgs = ('mlx', 'mlx_lm', 'pypinyin', 'jieba', 'wordfreq', 'huggingface_hub')
sys.exit(0 if all(importlib.util.find_spec(p) is not None for p in pkgs) else 1)
" >/dev/null 2>&1
}

ensure_python_env() {
  if python_deps_ready; then
    log_ok "Python MLX 虚拟环境及依赖已就绪 (llm_engine/.venv)"
    return 0
  fi

  if [[ "$CHECK_ONLY" == "1" ]]; then
    log_miss "Python MLX 虚拟环境缺失或缺少依赖包 (mlx/mlx-lm/pypinyin/jieba/wordfreq/huggingface-hub)"
    return 1
  fi

  if ! command -v uv >/dev/null 2>&1; then
    log_warn "未检测到 uv，正在自动下载安装 uv ..."
    if command -v brew >/dev/null 2>&1; then
      brew install uv || true
    fi
    if ! command -v uv >/dev/null 2>&1; then
      curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    fi
    command -v uv >/dev/null 2>&1 || { echo "ERROR: 自动安装 uv 失败，请检查网络连接。" >&2; exit 1; }
    log_ok "uv 自动安装完成: $(uv --version)"
  fi

  log_info "正在通过 uv 自动安装 Python 运行时与 MLX 依赖（llm_engine/.venv）..."
  (
    cd "$ROOT/llm_engine"
    uv python install 3.13 >/dev/null 2>&1 || true
    if [[ -n "${PYPI_MIRROR:-}" ]]; then
      uv sync --extra dev --default-index "$PYPI_MIRROR"
    else
      uv sync --extra dev --default-index "https://pypi.tuna.tsinghua.edu.cn/simple" \
        || uv sync --extra dev
    fi
  )
  python_deps_ready || { echo "ERROR: Python 依赖校验未通过，请检查上方输出。" >&2; exit 1; }
  log_ok "Python MLX 虚拟环境及全部依赖安装完成"
}

# ------------------------------------------------------------------------------
# 3. Local offline MLX LLM model(s) (auto-download + auto 4-bit quantization)
# ------------------------------------------------------------------------------
model_is_valid() {
  local dir="$1"
  [[ -f "$dir/config.json" ]] || return 1
  find "$dir" -maxdepth 1 -name '*.safetensors' -size +1M 2>/dev/null | grep -q .
}

resolve_target_models() {
  TARGET_MODELS=()
  case "$MODEL_CHOICE" in
    auto)
      if model_is_valid "$ROOT/models/Qwen3-1.7B-Base-4bit"; then
        TARGET_MODELS=("Qwen3-1.7B-Base-4bit")
      elif model_is_valid "$ROOT/models/Qwen2.5-0.5B-4bit"; then
        TARGET_MODELS=("Qwen2.5-0.5B-4bit")
      else
        # Auto-pick based on physical RAM: >=12 GB -> Qwen3-1.7B-Base-4bit, <12 GB -> Qwen2.5-0.5B-4bit
        local mem_bytes mem_gb
        mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 17179869184)"
        mem_gb="$((mem_bytes / 1024 / 1024 / 1024))"
        if [[ "$mem_gb" -ge 12 ]]; then
          TARGET_MODELS=("Qwen3-1.7B-Base-4bit")
        else
          TARGET_MODELS=("Qwen2.5-0.5B-4bit")
        fi
      fi
      ;;
    qwen3-1.7b|Qwen3-1.7B-Base-4bit)
      TARGET_MODELS=("Qwen3-1.7B-Base-4bit")
      ;;
    qwen2.5-0.5b|Qwen2.5-0.5B-4bit)
      TARGET_MODELS=("Qwen2.5-0.5B-4bit")
      ;;
    both)
      TARGET_MODELS=("Qwen3-1.7B-Base-4bit" "Qwen2.5-0.5B-4bit")
      ;;
    *)
      echo "ERROR: 不支持的模型选项 '$MODEL_CHOICE'（可选: auto | qwen3-1.7b | qwen2.5-0.5b | both）" >&2
      exit 1
      ;;
  esac
}

download_hf_snapshot_with_fallback() {
  local repo_id="$1"
  local dest_dir="$2"
  local py="$ROOT/llm_engine/.venv/bin/python"
  local endpoints=()
  if [[ -n "${HF_ENDPOINT:-}" ]]; then
    endpoints+=("$HF_ENDPOINT")
  fi
  endpoints+=("https://huggingface.co" "https://hf-mirror.com")

  local ep
  for ep in "${endpoints[@]}"; do
    log_info "尝试从 ${ep} 下载 ${repo_id} -> ${dest_dir} ..."
    if env HF_HUB_OFFLINE=0 TRANSFORMERS_OFFLINE=0 HF_ENDPOINT="$ep" \
      "$py" -c "
from huggingface_hub import snapshot_download
snapshot_download(repo_id='${repo_id}', local_dir='${dest_dir}')
" 2>&1; then
      if model_is_valid "$dest_dir"; then
        return 0
      fi
    fi
    log_warn "从 ${ep} 下载 ${repo_id} 失败，尝试下一个镜像源 ..."
  done
  return 1
}

quantize_hf_model_to_4bit() {
  local base_repo="$1"
  local dest_dir="$2"
  local py="$ROOT/llm_engine/.venv/bin/python"
  local tmp_dir="${dest_dir}.tmp.$$"
  local endpoints=()
  if [[ -n "${HF_ENDPOINT:-}" ]]; then
    endpoints+=("$HF_ENDPOINT")
  fi
  endpoints+=("https://huggingface.co" "https://hf-mirror.com")

  local ep
  for ep in "${endpoints[@]}"; do
    rm -rf "$tmp_dir"
    log_info "尝试从 ${ep} 拉取 ${base_repo} 并本地量化为 4-bit MLX 格式 ..."
    if env HF_HUB_OFFLINE=0 TRANSFORMERS_OFFLINE=0 HF_ENDPOINT="$ep" \
      "$py" -m mlx_lm.convert \
        --hf-path "$base_repo" \
        -q --q-bits 4 --q-group-size 64 \
        --mlx-path "$tmp_dir" 2>&1; then
      if model_is_valid "$tmp_dir"; then
        rm -rf "$dest_dir"
        mv "$tmp_dir" "$dest_dir"
        return 0
      fi
    fi
    rm -rf "$tmp_dir"
    log_warn "从 ${ep} 拉取/量化 ${base_repo} 失败，尝试下一个镜像源 ..."
  done
  return 1
}

ensure_single_model() {
  local model_name="$1"
  local model_dir="$ROOT/models/$model_name"

  if model_is_valid "$model_dir"; then
    log_ok "本地离线模型已就绪: $model_name ($(du -sh "$model_dir" | awk '{print $1}'))"
    return 0
  fi

  if [[ "$CHECK_ONLY" == "1" ]]; then
    log_miss "缺少本地模型: models/$model_name"
    return 1
  fi

  mkdir -p "$ROOT/models"
  if [[ "$model_name" == "Qwen3-1.7B-Base-4bit" ]]; then
    # Try pre-quantized community repo first; fall back to official Qwen/Qwen3-1.7B-Base + local 4-bit MLX quantization.
    if download_hf_snapshot_with_fallback "mlx-community/Qwen3-1.7B-Base-4bit" "$model_dir"; then
      log_ok "已自动下载模型: $model_name"
      return 0
    fi
    log_info "未找到预量化仓库，切换为官方 Qwen/Qwen3-1.7B-Base 自动下载并量化为 4-bit ..."
    if quantize_hf_model_to_4bit "Qwen/Qwen3-1.7B-Base" "$model_dir"; then
      log_ok "已自动下载并完成 4-bit 量化: $model_name"
      return 0
    fi
    echo "ERROR: 自动下载/量化 $model_name 失败。可尝试设置 HF_ENDPOINT=https://hf-mirror.com 后重试。" >&2
    exit 1
  elif [[ "$model_name" == "Qwen2.5-0.5B-4bit" ]]; then
    if download_hf_snapshot_with_fallback "mlx-community/Qwen2.5-0.5B-4bit" "$model_dir"; then
      log_ok "已自动下载模型: $model_name"
      return 0
    fi
    echo "ERROR: 自动下载 $model_name 失败。可尝试设置 HF_ENDPOINT=https://hf-mirror.com 后重试。" >&2
    exit 1
  else
    local repo="${MODEL_REPO:-mlx-community/$model_name}"
    if download_hf_snapshot_with_fallback "$repo" "$model_dir"; then
      log_ok "已自动下载模型: $model_name"
      return 0
    fi
    echo "ERROR: 自动下载 $repo 失败。" >&2
    exit 1
  fi
}

# ------------------------------------------------------------------------------
# 4. Rime-Ice dictionary corpus + 113w offline SQLite lexicon (`data/lexicon.sqlite`)
# ------------------------------------------------------------------------------
ensure_rime_ice_dicts() {
  local rime_dir="$ROOT/data/rime_ice"
  local files=("8105.dict.yaml" "base.dict.yaml" "ext.dict.yaml" "others.dict.yaml")
  local missing=()
  local f
  for f in "${files[@]}"; do
    if [[ ! -s "$rime_dir/$f" ]]; then
      missing+=("$f")
    fi
  done

  if [[ "${#missing[@]}" -eq 0 ]]; then
    log_ok "雾凇拼音（rime-ice）开源词库源文件已就绪"
    return 0
  fi

  if [[ "$CHECK_ONLY" == "1" ]]; then
    log_miss "缺少雾凇拼音词典源文件: ${missing[*]}"
    return 1
  fi

  mkdir -p "$rime_dir"
  for f in "${missing[@]}"; do
    local dest="$rime_dir/$f"
    local tmp="${dest}.tmp.$$"
    local urls=(
      "https://cdn.jsdelivr.net/gh/iDvel/rime-ice@main/cn_dicts/${f}"
      "https://raw.githubusercontent.com/iDvel/rime-ice/main/cn_dicts/${f}"
      "https://ghfast.top/https://raw.githubusercontent.com/iDvel/rime-ice/main/cn_dicts/${f}"
    )
    local downloaded=0
    local u
    for u in "${urls[@]}"; do
      log_info "下载词库文件 ${f} (${u}) ..."
      if curl -fsSL --connect-timeout 15 --max-time 180 "$u" -o "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        mv "$tmp" "$dest"
        downloaded=1
        break
      fi
      rm -f "$tmp"
    done
    if [[ "$downloaded" == "0" ]]; then
      log_warn "未能下载 ${f}（将回退使用内置 jieba + pypinyin 词库继续构建）。"
    fi
  done
}

ensure_lexicon_sqlite() {
  if [[ -s "$ROOT/data/lexicon.sqlite" ]]; then
    log_ok "离线 SQLite 词库已就绪: data/lexicon.sqlite ($(du -sh "$ROOT/data/lexicon.sqlite" | awk '{print $1}'))"
    return 0
  fi

  if [[ "$CHECK_ONLY" == "1" ]]; then
    log_miss "缺少离线词库: data/lexicon.sqlite"
    return 1
  fi

  ensure_rime_ice_dicts
  log_info "正在构建 113 万离线中英文 SQLite 词库 (data/lexicon.sqlite) ..."
  "$ROOT/llm_engine/.venv/bin/python" "$ROOT/scripts/build_lexicon.py"
  [[ -s "$ROOT/data/lexicon.sqlite" ]] || { echo "ERROR: 构建 data/lexicon.sqlite 失败。" >&2; exit 1; }
  log_ok "离线 SQLite 词库构建完成: data/lexicon.sqlite ($(du -sh "$ROOT/data/lexicon.sqlite" | awk '{print $1}'))"
}

# ------------------------------------------------------------------------------
# 5. Pre-warm Token-to-Pinyin vocab cache for each installed model
# ------------------------------------------------------------------------------
ensure_token_pinyin_cache() {
  local model_name="$1"
  local model_dir="$ROOT/models/$model_name"
  local py="$ROOT/llm_engine/.venv/bin/python"

  if [[ "$CHECK_ONLY" == "1" ]]; then
    return 0
  fi
  if ! model_is_valid "$model_dir"; then
    return 0
  fi

  log_info "校验/预热模型词表拼音索引缓存: $model_name ..."
  env HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 "$py" - "$ROOT/llm_engine" "$model_dir" "$ROOT/data" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from transformers import AutoTokenizer
from pinyin_index import TokenPinyinIndex

model_dir = Path(sys.argv[2])
cache_dir = Path(sys.argv[3])
tok = AutoTokenizer.from_pretrained(str(model_dir), local_files_only=True)
idx = TokenPinyinIndex.build_or_load(tok, model_dir.name, cache_dir)
print(f"    [OK] 词表索引就绪: {idx.size:,} 中文 + {idx.english_size:,} 英文 tokens ({model_dir.name})")
PY
}

# ------------------------------------------------------------------------------
# Run full dependency audit / bootstrap
# ------------------------------------------------------------------------------
resolve_target_models
MISSING_COUNT=0

ensure_swift_toolchain || MISSING_COUNT=$((MISSING_COUNT + 1))
ensure_python_env || MISSING_COUNT=$((MISSING_COUNT + 1))
for MNAME in "${TARGET_MODELS[@]}"; do
  ensure_single_model "$MNAME" || MISSING_COUNT=$((MISSING_COUNT + 1))
done
ensure_lexicon_sqlite || MISSING_COUNT=$((MISSING_COUNT + 1))
for MNAME in "${TARGET_MODELS[@]}"; do
  ensure_token_pinyin_cache "$MNAME" || true
done

if [[ "$CHECK_ONLY" == "1" ]]; then
  if [[ "$MISSING_COUNT" -gt 0 ]]; then
    echo ""
    echo "检测完成：发现 ${MISSING_COUNT} 项缺失依赖（运行 ./install.sh 将全部自动下载与安装）。"
    exit 2
  fi
  echo ""
  echo "检测完成：全部依赖已就绪！"
fi
