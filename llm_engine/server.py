#!/usr/bin/env python3
"""100% Offline Local MLX LLM Daemon for SmartPinyin.

Listens on a local Unix Domain Socket (`/tmp/smart_pinyin_llm.sock`) using NDJSON IPC.
Zero TCP sockets, zero outbound network connections (`HF_HUB_OFFLINE=1`).
"""

from __future__ import annotations

import argparse
import asyncio
import fcntl
import gc
import json
import os
import signal
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

# Enforce strict offline mode at process start
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

# Ensure local modules resolve cleanly regardless of cwd
ENGINE_DIR = Path(__file__).resolve().parent
if str(ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(ENGINE_DIR))

from predictor import MLXPinyinPredictor  # noqa: E402

SELECTED_MODEL_FILE = Path.home() / "Library" / "Application Support" / "SmartPinyin" / "selected_model.txt"


def discover_available_models(models_root: Path) -> List[Path]:
    """Discover all locally installed offline MLX model directories under `models_root`."""
    if not models_root.is_dir():
        return []
    found: List[Path] = []
    for child in sorted(models_root.iterdir(), key=lambda p: p.name.lower()):
        if child.is_dir() and (child / "config.json").exists():
            found.append(child)
    return found


def load_persisted_model_choice(models_root: Path) -> Optional[Path]:
    try:
        if not SELECTED_MODEL_FILE.is_file():
            return None
        name = SELECTED_MODEL_FILE.read_text(encoding="utf-8").strip()
        if not name or "/" in name or "\\" in name or ".." in name:
            return None
        candidate = models_root / name
        if candidate.is_dir() and (candidate / "config.json").exists():
            return candidate.resolve()
    except OSError:
        pass
    return None


def save_persisted_model_choice(model_name: str) -> None:
    try:
        SELECTED_MODEL_FILE.parent.mkdir(parents=True, exist_ok=True)
        SELECTED_MODEL_FILE.write_text(model_name + "\n", encoding="utf-8")
    except OSError:
        pass


class SmartPinyinDaemon:
    def __init__(
        self,
        predictor: MLXPinyinPredictor,
        socket_path: Path,
        models_root: Path,
        cache_dir: Path,
        cache_limit_mb: int,
        max_kv_slots: int,
    ) -> None:
        self.predictor = predictor
        self.socket_path = socket_path
        self.models_root = models_root
        self.cache_dir = cache_dir
        self.cache_limit_mb = cache_limit_mb
        self.max_kv_slots = max_kv_slots
        self._stop_event = asyncio.Event()

    def _ping_payload(self) -> Dict[str, Any]:
        mem = self.predictor.memory_stats()
        avail = [p.name for p in discover_available_models(self.models_root)]
        if self.predictor.model_name not in avail:
            avail.insert(0, self.predictor.model_name)
        return {
            "ok": True,
            "model_name": self.predictor.model_name,
            "available_models": avail,
            "backend": getattr(self.predictor, "backend_name", "mlx"),
            "offline": True,
            "vocab_indexed": self.predictor.pinyin_index.size,
            "kv_cache_slots": mem["kv_cache_slots"],
            "max_kv_slots": mem["max_kv_slots"],
            "active_mem_mb": mem["active_mem_mb"],
            "cache_mem_mb": mem["cache_mem_mb"],
            "cache_limit_mb": mem["cache_limit_mb"],
        }

    def _switch_model(self, target_name: str) -> Dict[str, Any]:
        target_name = target_name.strip()
        if not target_name or "/" in target_name or "\\" in target_name or ".." in target_name:
            return {"ok": False, "error": f"invalid model name: {target_name}"}
        if target_name == self.predictor.model_name:
            save_persisted_model_choice(target_name)
            return self._ping_payload()
        target_path = (self.models_root / target_name).resolve()
        if not target_path.is_dir() or not (target_path / "config.json").exists():
            return {"ok": False, "error": f"model not found: {target_name}"}

        t0 = time.perf_counter()
        print(f"[daemon] Switching local MLX model: {self.predictor.model_name} -> {target_name} ...", flush=True)
        old_predictor = self.predictor
        try:
            old_predictor.trim_memory(evict_all_slots=True)
        except Exception:
            pass
        # Release old weights before loading the new model to avoid peaking unified RAM
        try:
            old_predictor.model = None
            old_predictor.tokenizer = None
            old_predictor._slots.clear()
        except Exception:
            pass
        self.predictor = None  # type: ignore[assignment]
        del old_predictor
        gc.collect()
        gc.collect()
        try:
            import mlx.core as mx
            mx.clear_cache()
        except Exception:
            pass

        try:
            self.predictor = MLXPinyinPredictor(
                str(target_path),
                self.cache_dir,
                cache_limit_mb=self.cache_limit_mb,
                max_task_slots=self.max_kv_slots,
            )
        except Exception as exc:
            # Best-effort recovery if the new model fails to load
            fallback = resolve_default_model_dir()
            self.predictor = MLXPinyinPredictor(
                str(fallback),
                self.cache_dir,
                cache_limit_mb=self.cache_limit_mb,
                max_task_slots=self.max_kv_slots,
            )
            return {"ok": False, "error": f"failed to load {target_name}: {exc}"}

        save_persisted_model_choice(target_name)
        elapsed = time.perf_counter() - t0
        payload = self._ping_payload()
        payload["switch_seconds"] = round(elapsed, 2)
        print(
            f"[daemon] Switched model to {self.predictor.model_name} in {elapsed:.2f}s "
            f"(active={payload['active_mem_mb']}MB)",
            flush=True,
        )
        return payload

    def handle_request(self, req: Dict[str, Any]) -> Dict[str, Any]:
        action = req.get("action", "")

        if action == "ping":
            return self._ping_payload()

        if action == "switch_model":
            return self._switch_model(str(req.get("model_name", "")))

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
        root / "models" / "Qwen3-1.7B-Base-4bit",
        root / "models" / "Qwen2.5-1.5B-4bit",
        root / "models" / "Qwen2.5-0.5B-4bit",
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
    models_root = model_path.parent if model_path.is_dir() else model_path.parent.parent
    persisted = load_persisted_model_choice(models_root)
    if persisted is not None:
        model_path = persisted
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
        cache_dir = Path(args.cache_dir).expanduser()
        predictor = MLXPinyinPredictor(
            str(model_path),
            cache_dir,
            cache_limit_mb=args.cache_limit_mb,
            max_task_slots=args.max_kv_slots,
        )
        daemon = SmartPinyinDaemon(
            predictor,
            socket_path,
            models_root=models_root,
            cache_dir=cache_dir,
            cache_limit_mb=args.cache_limit_mb,
            max_kv_slots=args.max_kv_slots,
        )
        # Drop local reference so hot-swapping models via `switch_model` frees 100% of old GPU weights!
        del predictor
        asyncio.run(daemon.serve())
    finally:
        try:
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
            lock_fd.close()
        except Exception:
            pass


if __name__ == "__main__":
    main()
