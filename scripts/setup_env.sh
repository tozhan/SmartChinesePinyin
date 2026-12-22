#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_CHOICE="${SMART_PINYIN_MODEL:-auto}"
if [[ -n "${MODEL_REPO:-}" ]]; then
  case "$MODEL_REPO" in
    *Qwen3-1.7B*) MODEL_CHOICE="qwen3-1.7b" ;;
    *Qwen2.5-0.5B*) MODEL_CHOICE="qwen2.5-0.5b" ;;
    *) MODEL_CHOICE="$(basename "$MODEL_REPO")" ;;
  esac
fi
"$ROOT/scripts/ensure_dependencies.sh" --model "$MODEL_CHOICE" "$@"
echo "✅ Setup complete! Runtime is now 100% offline."
