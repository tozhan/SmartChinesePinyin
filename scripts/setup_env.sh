#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_REPO="${MODEL_REPO:-mlx-community/Qwen2.5-0.5B-4bit}"
MODEL_NAME="$(basename "$MODEL_REPO")"
MODEL_DIR="$ROOT/models/$MODEL_NAME"

echo "==> [1/3] Setting up Python MLX environment in llm_engine/.venv ..."
cd "$ROOT/llm_engine"
if [[ -n "${PYPI_MIRROR:-}" ]]; then
  uv sync --extra dev --default-index "$PYPI_MIRROR"
else
  uv sync --extra dev --default-index "https://pypi.tuna.tsinghua.edu.cn/simple" || uv sync --extra dev
fi

echo "==> [2/3] Building 100% offline SQLite lexicon (data/lexicon.sqlite) ..."
cd "$ROOT"
"$ROOT/llm_engine/.venv/bin/python" "$ROOT/scripts/build_lexicon.py"

echo "==> [3/3] Ensuring local MLX model exists at $MODEL_DIR ..."
if [[ ! -f "$MODEL_DIR/config.json" ]]; then
  "$ROOT/llm_engine/.venv/bin/python" -c "
from huggingface_hub import snapshot_download
snapshot_download(repo_id='$MODEL_REPO', local_dir='$MODEL_DIR')
"
else
  echo "    Local model already present at $MODEL_DIR (skipping download)."
fi

echo "✅ Setup complete! Runtime is now 100% offline."
