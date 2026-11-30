#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOCK="${SMART_PINYIN_SOCKET:-/tmp/smart_pinyin_llm.sock}"
LOG="/tmp/smart_pinyin_llm.log"
PYTHON="$ROOT/llm_engine/.venv/bin/python"

if [[ ! -x "$PYTHON" ]]; then
  echo "ERROR: Python venv not found at $PYTHON. Run ./scripts/setup_env.sh first." >&2
  exit 1
fi

check_alive() {
  "$PYTHON" -c "
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(0.5)
try:
    s.connect('$SOCK')
    s.sendall(b'{\"action\":\"ping\"}\n')
    data = s.recv(4096)
    resp = json.loads(data.decode())
    sys.exit(0 if resp.get('ok') else 1)
except Exception:
    sys.exit(1)
finally:
    s.close()
" 2>/dev/null
}

if check_alive; then
  echo "✅ SmartPinyin offline MLX LLM daemon is already running at $SOCK"
  exit 0
fi

if [[ "${1:-}" == "--bg" ]]; then
  echo "==> Starting offline MLX LLM daemon in background (log: $LOG) ..."
  nohup "$PYTHON" "$ROOT/llm_engine/server.py" --socket "$SOCK" > "$LOG" 2>&1 &
  for _ in $(seq 1 40); do
    if check_alive; then
      echo "✅ Local MLX LLM daemon ready at $SOCK (100% offline)."
      exit 0
    fi
    sleep 0.25
  done
  echo "⚠️  Daemon did not respond in time. Inspect $LOG:"
  tail -n 30 "$LOG" || true
  exit 1
else
  exec "$PYTHON" "$ROOT/llm_engine/server.py" --socket "$SOCK" "$@"
fi
