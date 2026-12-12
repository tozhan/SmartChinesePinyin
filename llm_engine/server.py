#!/usr/bin/env python3
"""100% Offline Local MLX LLM Daemon for SmartPinyin.

Listens on a local Unix Domain Socket (`/tmp/smart_pinyin_llm.sock`) using NDJSON IPC.
Zero TCP sockets, zero outbound network connections (`HF_HUB_OFFLINE=1`).
"""

from __future__ import annotations

import argparse
import asyncio
import fcntl
import json
import os
import signal
import sys
from pathlib import Path
from typing import Any, Dict

# Enforce strict offline mode at process start
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

# Ensure local modules resolve cleanly regardless of cwd
ENGINE_DIR = Path(__file__).resolve().parent
if str(ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(ENGINE_DIR))

from predictor import MLXPinyinPredictor  # noqa: E402


class SmartPinyinDaemon:
    def __init__(self, predictor: MLXPinyinPredictor, socket_path: Path) -> None:
        self.predictor = predictor
        self.socket_path = socket_path
        self._stop_event = asyncio.Event()

    def handle_request(self, req: Dict[str, Any]) -> Dict[str, Any]:
        action = req.get("action", "")

        if action == "ping":
            mem = self.predictor.memory_stats()
            return {
                "ok": True,
                "model_name": self.predictor.model_name,
                "backend": getattr(self.predictor, "backend_name", "mlx"),
                "offline": True,
                "vocab_indexed": self.predictor.pinyin_index.size,
                "kv_cache_slots": mem["kv_cache_slots"],
                "max_kv_slots": mem["max_kv_slots"],
                "active_mem_mb": mem["active_mem_mb"],
                "cache_mem_mb": mem["cache_mem_mb"],
                "cache_limit_mb": mem["cache_limit_mb"],
            }

        if action == "trim_memory":
            evict_all = bool(req.get("evict_all", False))
            stats = self.predictor.trim_memory(evict_all_slots=evict_all)
            return {"ok": True, **stats}

        if action == "predict_pinyin":
            return self.predictor.predict_pinyin(
                task_id=str(req.get("task_id", "default")),
                context=str(req.get("context", "")),
                scheme=str(req.get("scheme", "full")),
                raw_input=str(req.get("raw_input", "")),
                segmentations=req.get("segmentations", []),
                is_complete_flags=req.get("is_complete_flags", []),
                base_candidates=req.get("base_candidates", []),
                max_results=int(req.get("max_results", 10)),
                english_mode=bool(req.get("english_mode", False)),
                prefer_english=bool(req.get("prefer_english", False)),
            )

        if action == "predict_next":
            return self.predictor.predict_next(
                task_id=str(req.get("task_id", "default")),
                context=str(req.get("context", "")),
                max_results=int(req.get("max_results", 6)),
                english_mode=bool(req.get("english_mode", False)),
            )

        if action == "warm_context":
            return self.predictor.warm_context(
                task_id=str(req.get("task_id", "default")),
                context=str(req.get("context", "")),
            )

        if action == "clear_context":
            self.predictor.clear_task(str(req.get("task_id", "default")))
            return {"ok": True}

        if action == "shutdown":
            self._stop_event.set()
            return {"ok": True}

        return {"ok": False, "error": f"unknown action: {action}"}

    async def handle_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            line = await asyncio.wait_for(reader.readline(), timeout=3.0)
            if not line:
                return
            req = json.loads(line.decode("utf-8"))
            # Run synchronous MLX Metal computation cleanly on the single worker thread
            resp = self.handle_request(req)
            out = (json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8")
            writer.write(out)
            await writer.drain()
        except Exception as exc:
            err = (json.dumps({"ok": False, "error": str(exc)}) + "\n").encode("utf-8")
            try:
                writer.write(err)
                await writer.drain()
            except Exception:
                pass
        finally:
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    async def _memory_janitor_loop(self) -> None:
        """Periodically evict expired per-task KV caches and flush idle MLX Metal scratch buffers."""
        while not self._stop_event.is_set():
            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=30.0)
                break
            except asyncio.TimeoutError:
                stats = self.predictor.periodic_maintenance(idle_flush_seconds=45.0)
                if stats is not None:
                    print(
                        f"[daemon] Memory trim: active={stats['active_mem_mb']}MB "
                        f"cache={stats['cache_mem_mb']}MB slots={stats['kv_cache_slots']}/{stats['max_kv_slots']} "
                        f"(evicted={stats['evicted_slots']})",
                        flush=True,
                    )

    async def serve(self) -> None:
        if self.socket_path.exists():
            self.socket_path.unlink()
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)

        server = await asyncio.start_unix_server(
            self.handle_client, path=str(self.socket_path)
        )
        os.chmod(self.socket_path, 0o600)

        mem = self.predictor.memory_stats()
        print(
            f"[daemon] SmartPinyin Local MLX LLM Daemon READY (100% offline)\n"
            f"         Model   : {self.predictor.model_name}\n"
            f"         Vocab   : {self.predictor.pinyin_index.size:,} Chinese tokens indexed\n"
            f"         Memory  : active={mem['active_mem_mb']}MB, cache={mem['cache_mem_mb']}MB (limit={mem['cache_limit_mb']}MB, max_slots={mem['max_kv_slots']})\n"
            f"         Socket  : {self.socket_path}",
            flush=True,
        )

        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, self._stop_event.set)
            except NotImplementedError:
                pass

        janitor_task = asyncio.create_task(self._memory_janitor_loop())
        async with server:
            await self._stop_event.wait()
        janitor_task.cancel()
        try:
            await janitor_task
        except asyncio.CancelledError:
            pass

        if self.socket_path.exists():
            try:
                self.socket_path.unlink()
            except OSError:
                pass
        print("[daemon] Shutdown cleanly.", flush=True)


def resolve_default_model_dir() -> Path:
    root = ENGINE_DIR.parent
    candidates = [
        root / "models" / "Qwen2.5-0.5B-4bit",
        root / "models" / "Qwen2.5-1.5B-4bit",
        root / "models" / "Qwen2.5-0.5B-GGUF" / "qwen2.5-0.5b-instruct-q4_k_m.gguf",
        Path.home() / "Library" / "Application Support" / "SmartPinyin" / "models" / "Qwen2.5-0.5B-4bit",
        Path.home() / "Library" / "Application Support" / "SmartPinyin" / "models" / "Qwen2.5-0.5B-GGUF" / "qwen2.5-0.5b-instruct-q4_k_m.gguf",
    ]
    for p in candidates:
        if p.is_file() and p.suffix.lower() == ".gguf":
            return p
        if p.is_dir() and (p / "config.json").exists():
            return p
    return candidates[0]


def main() -> None:
    parser = argparse.ArgumentParser(description="SmartPinyin Offline Local MLX LLM Daemon")
    parser.add_argument(
        "--model",
        type=str,
        default=str(resolve_default_model_dir()),
        help="Path to local offline MLX model directory",
    )
    parser.add_argument(
        "--socket",
        type=str,
        default="/tmp/smart_pinyin_llm.sock",
        help="Local Unix domain socket path",
    )
    parser.add_argument(
        "--cache-dir",
        type=str,
        default=str(ENGINE_DIR.parent / "data"),
        help="Directory to cache token-to-pinyin index",
    )
    parser.add_argument(
        "--cache-limit-mb",
        type=int,
        default=64,
        help="Hard ceiling for MLX Metal buffer cache in MB (default: 64)",
    )
    parser.add_argument(
        "--max-kv-slots",
        type=int,
        default=3,
        help="Maximum concurrent per-task KV cache slots (default: 3)",
    )
    args = parser.parse_args()

    model_path = Path(args.model).expanduser().resolve()
    if not model_path.exists():
        print(
            f"[daemon] ERROR: Local model directory not found: {model_path}\n"
            f"         Run `./scripts/setup_env.sh` once to download the offline model weights.",
            file=sys.stderr,
        )
        sys.exit(1)

    # Acquire a non-blocking single-instance flock tied to the socket path so LaunchAgent
    # and SmartPinyinIM's self-healing launcher can NEVER spawn duplicate daemons or unlink each other's socket!
    socket_path = Path(args.socket)
    lock_path = socket_path.with_suffix(".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_fd = open(lock_path, "w")
    try:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print(f"[daemon] Another instance already holds {lock_path}; exiting cleanly.", flush=True)
        lock_fd.close()
        sys.exit(0)

    try:
        predictor = MLXPinyinPredictor(
            str(model_path),
            Path(args.cache_dir).expanduser(),
            cache_limit_mb=args.cache_limit_mb,
            max_task_slots=args.max_kv_slots,
        )
        daemon = SmartPinyinDaemon(predictor, socket_path)
        asyncio.run(daemon.serve())
    finally:
        try:
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
            lock_fd.close()
        except Exception:
            pass


if __name__ == "__main__":
    main()
