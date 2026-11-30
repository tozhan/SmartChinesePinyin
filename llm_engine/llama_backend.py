"""Intel (x86_64) Offline llama.cpp Backend for SmartChinesePinyin.

Wraps `libsmartpinyin_llama.dylib` (compiled directly against official llama.cpp headers)
via ctypes, providing the exact same KV-cache, tokenization, and log-probability interface
as the Apple Silicon MLX backend so all Chinese/English decoding & ranking logic is 100% shared.
"""

from __future__ import annotations

import ctypes
import os
import resource
from pathlib import Path
from typing import List, Optional, Sequence

import numpy as np


def _find_bridge_dylib() -> Path:
    """Locate `libsmartpinyin_llama.dylib` next to `llm_engine/`, inside app `Resources/llama/`,
    or in workspace `vendor/intel_runtime/llama_x64/`."""
    env_path = os.environ.get("SMART_PINYIN_LLAMA_LIB")
    if env_path and Path(env_path).exists():
        return Path(env_path)

    here = Path(__file__).resolve().parent
    candidates = [
        here.parent / "llama" / "libsmartpinyin_llama.dylib",
        here / "libsmartpinyin_llama.dylib",
        here.parent / "vendor" / "intel_runtime" / "llama_x64" / "llama-b12845" / "libsmartpinyin_llama.dylib",
    ]
    for p in candidates:
        if p.exists():
            return p

    # Fallback glob in vendor/intel_runtime/llama_x64
    vendor_dir = here.parent / "vendor" / "intel_runtime" / "llama_x64"
    if vendor_dir.exists():
        for match in vendor_dir.rglob("libsmartpinyin_llama.dylib"):
            return match

    raise FileNotFoundError(
        "libsmartpinyin_llama.dylib not found. Checked: " + ", ".join(str(c) for c in candidates)
    )


def _log_softmax_1d(logits: np.ndarray) -> np.ndarray:
    m = float(np.max(logits))
    shifted = logits - m
    lse = float(np.log(np.sum(np.exp(shifted, dtype=np.float32), dtype=np.float64)))
    return (shifted - lse).astype(np.float32, copy=False)


def _log_softmax_2d(logits: np.ndarray) -> np.ndarray:
    m = np.max(logits, axis=-1, keepdims=True)
    shifted = logits - m
    lse = np.log(np.sum(np.exp(shifted, dtype=np.float32), axis=-1, keepdims=True, dtype=np.float64))
    return (shifted - lse).astype(np.float32, copy=False)


class LlamaTokenizerAdapter:
    """HuggingFace-compatible lightweight tokenizer adapter backed directly by llama.cpp's GGUF vocab."""

    def __init__(self, backend: "LlamaCppBackend") -> None:
        self._backend = backend
        self.vocab_size: int = backend.vocab_size
        self.bos_token_id: int = backend.bos_token_id
        self.eos_token_id: int = backend.eos_token_id

    def __len__(self) -> int:
        return self.vocab_size

    def encode(self, text: str, add_special_tokens: bool = False) -> List[int]:
        if not text:
            return []
        return self._backend.tokenize(text)

    def decode(self, token_ids: Sequence[int]) -> str:
        if not token_ids:
            return ""
        parts = [self._backend.token_to_piece(int(tid)) for tid in token_ids]
        return "".join(parts)


class LlamaKVSlot:
    """Tracks one isolated KV-cache sequence inside the shared llama.cpp context."""

    def __init__(self, backend: "LlamaCppBackend", seq_id: int) -> None:
        self._backend = backend
        self.seq_id: int = seq_id
        self.offset: int = 0
        self.active: bool = True

    def trim(self, n: int) -> None:
        if not self.active or n <= 0:
            return
        self.offset = max(0, self.offset - n)
        self._backend._kv_trim(self.seq_id, self.offset)

    def clear(self) -> None:
        if not self.active:
            return
        self.offset = 0
        self._backend._kv_clear(self.seq_id)


class LlamaCppBackend:
    """Offline Intel CPU (AVX2 + Apple Accelerate BLAS) GGUF inference backend."""

    def __init__(
        self,
        gguf_path: str,
        max_task_slots: int = 3,
        max_context_tokens: int = 256,
        n_threads: Optional[int] = None,
    ) -> None:
        lib_path = _find_bridge_dylib()
        self._lib = ctypes.CDLL(str(lib_path))
        self._configure_signatures()

        cpu_count = os.cpu_count() or 4
        # Use physical-core sweet spot (max 6 threads) so Intel laptops stay responsive & cool
        threads = n_threads if (n_threads and n_threads > 0) else max(2, min(6, cpu_count // 2 or 2))
        self._n_seq_max = max(2, max_task_slots + 1)
        # Allocate enough shared KV context for all active slots + beam rollout tokens
        n_ctx = max(1024, self._n_seq_max * (max_context_tokens + 48))

        self._handle = self._lib.sp_llama_load(
            str(gguf_path).encode("utf-8"),
            ctypes.c_int32(n_ctx),
            ctypes.c_int32(threads),
            ctypes.c_int32(self._n_seq_max),
        )
        if not self._handle:
            raise RuntimeError(f"Failed to load GGUF model via llama.cpp: {gguf_path}")

        self.vocab_size: int = int(self._lib.sp_llama_vocab_size(self._handle))
        bos = int(self._lib.sp_llama_bos_token(self._handle))
        eos = int(self._lib.sp_llama_eos_token(self._handle))
        self.bos_token_id: int = bos if bos >= 0 else (eos if eos >= 0 else 151643)
        self.eos_token_id: int = eos if eos >= 0 else self.bos_token_id

        self._free_seq_ids: List[int] = list(range(self._n_seq_max))
        self._logits_buf = np.empty(self.vocab_size, dtype=np.float32)
        self._piece_buf = ctypes.create_string_buffer(256)
        self.tokenizer = LlamaTokenizerAdapter(self)

    def _configure_signatures(self) -> None:
        lib = self._lib
        lib.sp_llama_load.argtypes = [ctypes.c_char_p, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32]
        lib.sp_llama_load.restype = ctypes.c_void_p

        lib.sp_llama_free.argtypes = [ctypes.c_void_p]
        lib.sp_llama_free.restype = None

        lib.sp_llama_vocab_size.argtypes = [ctypes.c_void_p]
        lib.sp_llama_vocab_size.restype = ctypes.c_int32

        lib.sp_llama_bos_token.argtypes = [ctypes.c_void_p]
        lib.sp_llama_bos_token.restype = ctypes.c_int32

        lib.sp_llama_eos_token.argtypes = [ctypes.c_void_p]
        lib.sp_llama_eos_token.restype = ctypes.c_int32

        lib.sp_llama_tokenize.argtypes = [
            ctypes.c_void_p,
            ctypes.c_char_p,
            ctypes.c_int32,
            ctypes.POINTER(ctypes.c_int32),
            ctypes.c_int32,
        ]
        lib.sp_llama_tokenize.restype = ctypes.c_int32

        lib.sp_llama_token_to_piece.argtypes = [
            ctypes.c_void_p,
            ctypes.c_int32,
            ctypes.c_char_p,
            ctypes.c_int32,
        ]
        lib.sp_llama_token_to_piece.restype = ctypes.c_int32

        lib.sp_llama_kv_trim.argtypes = [ctypes.c_void_p, ctypes.c_int32, ctypes.c_int32]
        lib.sp_llama_kv_trim.restype = None

        lib.sp_llama_kv_clear.argtypes = [ctypes.c_void_p, ctypes.c_int32]
        lib.sp_llama_kv_clear.restype = None

        lib.sp_llama_eval.argtypes = [
            ctypes.c_void_p,
            ctypes.c_int32,
            ctypes.POINTER(ctypes.c_int32),
            ctypes.c_int32,
            ctypes.c_int32,
            ctypes.c_int32,
            ctypes.POINTER(ctypes.c_float),
        ]
        lib.sp_llama_eval.restype = ctypes.c_int32

    def close(self) -> None:
        if getattr(self, "_handle", None):
            self._lib.sp_llama_free(self._handle)
            self._handle = None

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:
            pass

    def tokenize(self, text: str) -> List[int]:
        raw = text.encode("utf-8")
        cap = max(32, len(raw) + 16)
        buf = (ctypes.c_int32 * cap)()
        n = int(self._lib.sp_llama_tokenize(self._handle, raw, len(raw), buf, cap))
        if n < 0:
            cap = -n + 8
            buf = (ctypes.c_int32 * cap)()
            n = int(self._lib.sp_llama_tokenize(self._handle, raw, len(raw), buf, cap))
        if n <= 0:
            return []
        return [int(buf[i]) for i in range(n)]

    def token_to_piece(self, token_id: int) -> str:
        n = int(self._lib.sp_llama_token_to_piece(self._handle, token_id, self._piece_buf, len(self._piece_buf)))
        if n <= 0:
            return ""
        raw = self._piece_buf.raw[:n]
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError:
            return ""

    def _kv_trim(self, seq_id: int, pos_from: int) -> None:
        self._lib.sp_llama_kv_trim(self._handle, seq_id, pos_from)

    def _kv_clear(self, seq_id: int) -> None:
        self._lib.sp_llama_kv_clear(self._handle, seq_id)

    def alloc_kv_slot(self) -> LlamaKVSlot:
        if not self._free_seq_ids:
            # Recycle highest slot defensively if caller forgot to release
            seq_id = self._n_seq_max - 1
        else:
            seq_id = self._free_seq_ids.pop(0)
        self._kv_clear(seq_id)
        return LlamaKVSlot(self, seq_id)

    def free_kv_slot(self, slot: LlamaKVSlot) -> None:
        if not slot.active:
            return
        self._kv_clear(slot.seq_id)
        slot.active = False
        slot.offset = 0
        if slot.seq_id not in self._free_seq_ids:
            self._free_seq_ids.append(slot.seq_id)
            self._free_seq_ids.sort()

    def forward_log_probs(self, token_ids: Sequence[int], kv_slot: LlamaKVSlot) -> np.ndarray:
        n = len(token_ids)
        arr = (ctypes.c_int32 * n)(*(int(t) for t in token_ids))
        out_ptr = self._logits_buf.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        rc = int(self._lib.sp_llama_eval(self._handle, kv_slot.seq_id, arr, n, kv_slot.offset, 0, out_ptr))
        if rc != 0:
            raise RuntimeError(f"llama_decode failed with code {rc} (seq={kv_slot.seq_id}, pos={kv_slot.offset}, n={n})")
        kv_slot.offset += n
        return _log_softmax_1d(self._logits_buf)

    def forward_sequence_log_probs(self, token_ids: Sequence[int], kv_slot: LlamaKVSlot) -> np.ndarray:
        n = len(token_ids)
        arr = (ctypes.c_int32 * n)(*(int(t) for t in token_ids))
        mat = np.empty((n, self.vocab_size), dtype=np.float32)
        out_ptr = mat.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        rc = int(self._lib.sp_llama_eval(self._handle, kv_slot.seq_id, arr, n, kv_slot.offset, 1, out_ptr))
        if rc != 0:
            raise RuntimeError(f"llama_decode(seq) failed with code {rc} (seq={kv_slot.seq_id}, pos={kv_slot.offset}, n={n})")
        kv_slot.offset += n
        return _log_softmax_2d(mat)

    def memory_stats(self) -> dict:
        rss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1024 * 1024)
        return {
            "active_mem_mb": round(rss_mb, 1),
            "cache_mem_mb": 0.0,
            "peak_mem_mb": round(rss_mb, 1),
            "max_rss_mb": round(rss_mb, 1),
        }
