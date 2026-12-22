"""Local Apple Silicon MLX LLM Predictor for SmartChinesePinyin (Bilingual Chinese + English).

Core capabilities (100% offline at runtime):
1. Per-task bounded LRU + TTL KV cache with strict MLX Metal buffer cache ceiling (`mx.set_cache_limit`).
2. Bilingual Automatic Next-Input Recommendation (`predict_next`): predicts natural Chinese phrases
   AND high-confidence English/tech words directly from the current task's retained context.
3. Bilingual Context-Aware Decoding & Candidate Rescoring (`predict_pinyin`):
   - Chinese Pinyin / Xiaohe Shuangpin constrained decoding + logprob reranking
   - English prefix completion + multi-token rollout + task-context identifier extraction
   - Unified `log P_LLM(cand | task_context)` disambiguation between Chinese words and English words!
"""

from __future__ import annotations

import gc
import os
import re
import resource
import time
from collections import OrderedDict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

# Strictly enforce offline mode before importing MLX/HF libraries
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

import numpy as np
from pypinyin import Style, lazy_pinyin

try:
    import mlx.core as mx
    import mlx.nn as nn
    from mlx_lm import load as mlx_load
    from mlx_lm.models.cache import make_prompt_cache
    HAS_MLX = True
except ImportError:
    mx = None  # type: ignore[assignment]
    nn = None  # type: ignore[assignment]
    mlx_load = None  # type: ignore[assignment]
    make_prompt_cache = None  # type: ignore[assignment]
    HAS_MLX = False

from pinyin_index import (
    ChineseTokenEntry,
    TokenPinyinIndex,
    is_simplified_chinese,
    normalize_syllable,
)

CJK_ONLY_RE = re.compile(r"^[\u4e00-\u9fff]+$")
ASCII_CAND_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.\-+/]*$")
CONTEXT_EN_WORD_RE = re.compile(r"[A-Za-z][A-Za-z0-9_.\-+]{1,40}")

# Fits inside a single KVCache allocation chunk (step=256), preventing 2x reallocation spikes
MAX_CONTEXT_TOKENS = 256
# Keep only the 3 most recently active apps in GPU/unified KV cache (LRU + TTL eviction)
MAX_TASK_SLOTS = 3
# Evict idle per-task KV cache after 3 minutes of inactivity
SLOT_TTL_SECONDS = 180.0
# Hard ceiling on MLX Metal scratch buffer cache (64 MB instead of unbounded multi-GB default)
DEFAULT_MLX_CACHE_LIMIT_MB = 64
# Flush transient Metal scratch cache after every N inference calls
PERIODIC_CACHE_FLUSH_INTERVAL = 12

# Standalone 1-char Chinese particles that feel unhelpful as isolated auto-recommendations
LOW_VALUE_SINGLE_PARTICLES = {
    "的", "了", "着", "过", "吗", "呢", "吧", "啊", "呀", "嘛", "之", "乎", "者", "也",
    "与", "及", "而", "但", "并", "且", "或", "于", "把", "被", "从", "向", "往",
}

# English function/stop words suppressed as standalone next-input recommendations after Chinese text
ENGLISH_STOPWORDS_NEXT = {
    "a", "an", "the", "of", "in", "on", "at", "to", "for", "by", "with", "from", "as",
    "is", "am", "are", "was", "were", "be", "been", "it", "its", "this", "that", "and",
    "or", "but", "if", "so", "no", "not", "do", "does", "did", "we", "you", "he", "she",
    "they", "my", "your", "his", "her", "our", "their", "can", "will", "would", "could",
}

# Unambiguous English proper nouns & grammatical words that are ALWAYS capitalized
# regardless of sentence position (mirrors Swift `InputEngine.alwaysCapitalizedEnglishWords`).
_ALWAYS_CAPITALIZED_WORDS = (
    "I", "I'm", "I've", "I'll", "I'd",
    "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
    "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays", "Sundays",
    "January", "February", "April", "June", "July", "August",
    "September", "October", "November", "December",
    "Christmas", "Thanksgiving", "Halloween", "Easter",
    "English", "Chinese", "Japanese", "Korean", "French", "German", "Spanish",
    "Italian", "Russian", "Portuguese", "Arabic", "Hindi", "Mandarin", "Cantonese",
    "American", "British", "European", "Asian", "African", "Australian", "Canadian",
    "Indian", "Mexican", "Brazilian", "Vietnamese", "Thai", "Dutch", "Swedish",
    "Norwegian", "Danish", "Finnish", "Greek", "Hebrew", "Latin", "Irish", "Scottish", "Welsh",
    "Asia", "Europe", "Africa", "America", "Americas", "Antarctica", "Oceania",
    "China", "Japan", "Korea", "England", "Britain", "France", "Germany", "Spain",
    "Italy", "Russia", "India", "Australia", "Canada", "Mexico", "Brazil", "Singapore",
    "Vietnam", "Thailand", "Indonesia", "Malaysia", "Philippines", "Switzerland",
    "Netherlands", "Sweden", "Norway", "Denmark", "Finland", "Belgium", "Austria",
    "Portugal", "Ireland", "Scotland", "Israel", "Egypt", "Greece", "Ukraine",
    "Argentina", "Taiwan", "Macau",
    "Beijing", "Shanghai", "Shenzhen", "Guangzhou", "Hangzhou", "Chengdu", "Nanjing",
    "Wuhan", "Suzhou", "Tianjin", "Chongqing", "Xiamen", "Tokyo", "Osaka", "Seoul",
    "London", "Paris", "Berlin", "Munich", "Sydney", "Melbourne", "Toronto", "Vancouver",
    "California", "Seattle", "Boston", "Chicago", "Texas", "Florida", "Manhattan",
    "Brooklyn", "Hollywood",
    "Google", "Microsoft", "GitHub", "MacBook", "macOS", "iPhone", "iPad", "iOS",
    "OpenAI", "ChatGPT", "Claude", "Anthropic", "NVIDIA", "Android", "Linux", "Windows",
    "YouTube", "LinkedIn", "WhatsApp", "WeChat", "TikTok", "Alibaba", "Tencent",
    "ByteDance", "Kubernetes", "PostgreSQL", "MySQL", "TypeScript", "JavaScript",
    "PyTorch", "TensorFlow", "Xcode", "Safari", "Firefox",
)
ALWAYS_CAPITALIZED_ENGLISH: Dict[str, str] = {w.lower(): w for w in _ALWAYS_CAPITALIZED_WORDS}


def _canonical_default_english_casing(word: str) -> str:
    low = word.lower()
    return ALWAYS_CAPITALIZED_ENGLISH.get(low, low)


@dataclass(slots=True)
class AutoRecItem:
    text: str
    syllables: Tuple[str, ...]
    score: float
    badge: str
    is_english: bool = False
    raw_logp: Optional[float] = None

    @property
    def pinyin(self) -> str:
        if self.is_english:
            return self.text.lower()
        return "'".join(self.syllables)


@dataclass(slots=True)
class TaskCacheSlot:
    task_id: str
    token_ids: List[int]
    kv_cache: Any
    last_log_probs: np.ndarray  # shape: (vocab_size,) float32
    last_used_ts: float = field(default_factory=time.monotonic)
    cached_recs: Optional[List[AutoRecItem]] = field(default=None)
    cached_en_recs: Optional[List[AutoRecItem]] = field(default=None)


def _phrase_syllables(text: str) -> Tuple[str, ...]:
    syls = [normalize_syllable(s) for s in lazy_pinyin(text, style=Style.NORMAL, errors="ignore")]
    if len(syls) == len(text):
        fixed = []
        for ch, s in zip(text, syls):
            if ch == "转" and s == "zhuai":
                fixed.append("zhuan")
            else:
                fixed.append(s)
        return tuple(fixed)
    return tuple(s for s in syls if s)


def _matches_prefix_spans(
    phrase_syls: Sequence[str],
    query_syls: Sequence[str],
    query_complete: Sequence[bool],
) -> bool:
    if len(phrase_syls) < len(query_syls):
        return False
    for ps, qs, comp in zip(phrase_syls, query_syls, query_complete):
        if comp:
            if ps != qs:
                return False
        else:
            if not ps.startswith(qs):
                return False
    return True


def _apply_user_casing(
    candidate: str,
    raw_input: str,
    auto_capitalize: bool = False,
    preserve_exact_case: bool = False,
) -> str:
    """Default all English candidates to lowercase unless the user explicitly typed uppercase in `raw_input`:
    - No uppercase in `raw_input` -> `candidate.lower()`.
    - ALL-CAPS `raw_input` (`API`, `BE`, `TODO`) -> `candidate.upper()`.
    - Internal CamelCase `raw_input` (`macO`, `gitH`) -> preserve CamelCase.
    - Leading uppercase `raw_input` (`The`, `Cac`, `Swi`, `De`) -> preserve leading uppercase (and internal CamelCase/acronym)."""
    if not raw_input or not candidate:
        return candidate.lower() if candidate else candidate
    if not any(c.isupper() for c in raw_input):
        return candidate.lower()
    if raw_input.isupper() and len(raw_input) >= 2:
        return candidate.upper()
    if any(c.isupper() for c in raw_input[1:]):
        if any(c.isupper() for c in candidate[1:]):
            if raw_input[0].isupper() and candidate[0].islower():
                return candidate[0].upper() + candidate[1:]
            return candidate
        low_c = candidate.lower()
        if low_c.startswith(raw_input.lower()):
            return raw_input + low_c[len(raw_input):]
        return candidate
    if raw_input[0].isupper():
        is_all_caps = len(candidate) >= 2 and any(c.isupper() for c in candidate) and all(c.isupper() or c.isdigit() for c in candidate)
        if is_all_caps or any(c.isupper() for c in candidate[1:]):
            return candidate[0].upper() + candidate[1:] if candidate[0].islower() else candidate
        low = candidate.lower()
        return low[0].upper() + low[1:]
    return candidate.lower()


def _extract_context_english_words(context: str, prefix: str, min_prefix_len: int = 2) -> List[str]:
    """Return unique ASCII words/identifiers from `context` matching `prefix` (most recent first)."""
    low = prefix.lower()
    if len(low) < min_prefix_len:
        return []
    found = CONTEXT_EN_WORD_RE.findall(context)
    results: List[str] = []
    seen: set[str] = set()
    for w in reversed(found):
        w_low = w.lower()
        if w_low.startswith(low) and w_low not in seen:
            seen.add(w_low)
            results.append(w)
            if len(results) >= 6:
                break
    return results


class MLXPinyinPredictor:
    """Offline MLX causal LM predictor with bounded memory, bilingual decoding & auto-recommendation."""

    def __init__(
        self,
        model_path: str,
        cache_dir: Path,
        cache_limit_mb: int = DEFAULT_MLX_CACHE_LIMIT_MB,
        max_task_slots: int = MAX_TASK_SLOTS,
        slot_ttl_seconds: float = SLOT_TTL_SECONDS,
    ) -> None:
        self.model_path = str(model_path)
        self.model_name = Path(model_path).name
        self.cache_dir = cache_dir
        self.cache_limit_mb = max(16, int(cache_limit_mb))
        self.max_task_slots = max(1, int(max_task_slots))
        self.slot_ttl_seconds = max(15.0, float(slot_ttl_seconds))
        self._request_count: int = 0
        self._last_activity_ts: float = time.monotonic()

        use_llama = self.model_path.lower().endswith(".gguf") or (not HAS_MLX)
        self._llama_backend: Any = None
        self.model: Any = None

        t0 = time.time()
        if use_llama:
            from llama_backend import LlamaCppBackend

            self.backend_name = "llama.cpp"
            print(f"[predictor] Loading offline llama.cpp GGUF model from {self.model_path} ...")
            self._llama_backend = LlamaCppBackend(
                self.model_path,
                max_task_slots=self.max_task_slots,
                max_context_tokens=MAX_CONTEXT_TOKENS,
            )
            self.tokenizer = self._llama_backend.tokenizer
            print(f"[predictor] llama.cpp GGUF model loaded in {time.time() - t0:.2f}s.")
        else:
            self.backend_name = "mlx"
            mx.set_cache_limit(self.cache_limit_mb * 1024 * 1024)
            print(f"[predictor] Loading offline MLX model from {self.model_path} ...")
            self.model, self.tokenizer = mlx_load(self.model_path)
            print(f"[predictor] Model loaded in {time.time() - t0:.2f}s.")

        self.pinyin_index = TokenPinyinIndex.build_or_load(
            self.tokenizer, self.model_name, cache_dir
        )
        self._chinese_ids_np = np.array(self.pinyin_index.chinese_token_ids, dtype=np.int32)
        self._english_ids_np = np.array(self.pinyin_index.english_token_ids, dtype=np.int32)
        self._bos_token_id = self._resolve_anchor_token()

        self._slots: OrderedDict[str, TaskCacheSlot] = OrderedDict()

        self._warmup()
        self.trim_memory(evict_all_slots=False)

    def _resolve_anchor_token(self) -> int:
        for attr in ("bos_token_id", "eos_token_id"):
            val = getattr(self.tokenizer, attr, None)
            if isinstance(val, int) and val >= 0:
                return val
        encoded = self.tokenizer.encode("\n", add_special_tokens=False)
        return int(encoded[0]) if encoded else 0

    def _alloc_kv_cache(self) -> Any:
        if self._llama_backend is not None:
            return self._llama_backend.alloc_kv_slot()
        return make_prompt_cache(self.model)

    def _release_kv_cache(self, kv_cache: Any) -> None:
        if self._llama_backend is not None and kv_cache is not None:
            self._llama_backend.free_kv_slot(kv_cache)

    def _clear_backend_cache(self) -> None:
        if self._llama_backend is None and mx is not None:
            mx.clear_cache()

    def _warmup(self) -> None:
        t0 = time.time()
        _ = self._sync_task_cache("__warmup__", "你好，今天我们")
        warm_slot = self._slots.pop("__warmup__", None)
        if warm_slot is not None:
            self._release_kv_cache(warm_slot.kv_cache)
        label = "CPU/BLAS" if self._llama_backend is not None else "Metal"
        print(f"[predictor] {label} warmup complete in {(time.time() - t0)*1000:.0f}ms.")

    @property
    def active_kv_slots(self) -> int:
        return len(self._slots)

    def memory_stats(self) -> Dict[str, Any]:
        if self._llama_backend is not None:
            m = self._llama_backend.memory_stats()
            return {
                **m,
                "cache_limit_mb": self.cache_limit_mb,
                "kv_cache_slots": len(self._slots),
                "max_kv_slots": self.max_task_slots,
            }
        active_mb = mx.get_active_memory() / (1024 * 1024)
        cache_mb = mx.get_cache_memory() / (1024 * 1024)
        peak_mb = mx.get_peak_memory() / (1024 * 1024)
        maxrss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1024 * 1024)
        return {
            "active_mem_mb": round(active_mb, 1),
            "cache_mem_mb": round(cache_mb, 1),
            "peak_mem_mb": round(peak_mb, 1),
            "max_rss_mb": round(maxrss_mb, 1),
            "cache_limit_mb": self.cache_limit_mb,
            "kv_cache_slots": len(self._slots),
            "max_kv_slots": self.max_task_slots,
        }

    def trim_memory(self, evict_all_slots: bool = False) -> Dict[str, Any]:
        evicted = 0
        if evict_all_slots:
            evicted = len(self._slots)
            for slot in self._slots.values():
                self._release_kv_cache(slot.kv_cache)
            self._slots.clear()
        else:
            now = time.monotonic()
            expired = [
                tid for tid, slot in self._slots.items()
                if (now - slot.last_used_ts) > self.slot_ttl_seconds
            ]
            for tid in expired:
                slot = self._slots.pop(tid, None)
                if slot is not None:
                    self._release_kv_cache(slot.kv_cache)
                evicted += 1
        self._clear_backend_cache()
        gc.collect()
        stats = self.memory_stats()
        stats["evicted_slots"] = evicted
        return stats

    def periodic_maintenance(self, idle_flush_seconds: float = 45.0) -> Optional[Dict[str, Any]]:
        now = time.monotonic()
        has_expired = any(
            (now - s.last_used_ts) > self.slot_ttl_seconds for s in self._slots.values()
        )
        cache_bytes = mx.get_cache_memory() if (self._llama_backend is None and mx is not None) else 0
        is_idle = (now - self._last_activity_ts) >= idle_flush_seconds

        if has_expired or (is_idle and cache_bytes > 4 * 1024 * 1024):
            return self.trim_memory(evict_all_slots=False)
        return None

    def _after_inference_housekeeping(self) -> None:
        self._last_activity_ts = time.monotonic()
        self._request_count += 1
        if self._llama_backend is None and mx is not None:
            if (
                self._request_count % PERIODIC_CACHE_FLUSH_INTERVAL == 0
                or mx.get_cache_memory() > self.cache_limit_mb * 1024 * 1024
            ):
                mx.clear_cache()

    def clear_task(self, task_id: str) -> None:
        slot = self._slots.pop(task_id, None)
        if slot is not None:
            self._release_kv_cache(slot.kv_cache)
            self._clear_backend_cache()

    def _encode_context(self, context: str) -> List[int]:
        if not context:
            return [self._bos_token_id]
        # Strip trailing horizontal space after a word/char before BPE encoding: in Qwen2.5 BPE,
        # English word tokens carry their own leading `'Ġ'` space (`Ġwant`, `Ġto`). Leaving a bare
        # trailing `" "` encodes as standalone token 220 (`Ġ`), which collapses `'Ġ'`-word probabilities
        # and breaks incremental KV cache prefix alignment on the next committed word!
        enc_ctx = context
        if enc_ctx[-1] in (" ", "\t"):
            stripped = enc_ctx.rstrip(" \t")
            if stripped and (stripped[-1].isalnum() or ("\u4e00" <= stripped[-1] <= "\u9fff") or stripped[-1] in (".", "!", "?", ",", ";", ":", "。", "！", "？")):
                enc_ctx = stripped
        tokens = self.tokenizer.encode(enc_ctx, add_special_tokens=False)
        if not tokens:
            return [self._bos_token_id]
        if len(tokens) > MAX_CONTEXT_TOKENS:
            tokens = tokens[-MAX_CONTEXT_TOKENS:]
        return [int(t) for t in tokens]

    def _forward_log_probs(self, token_ids: Sequence[int], cache: Any) -> np.ndarray:
        if self._llama_backend is not None:
            return self._llama_backend.forward_log_probs(token_ids, cache)
        x = mx.array([list(token_ids)], dtype=mx.int32)
        logits = self.model(x, cache=cache)
        last_logits = logits[0, -1, :].astype(mx.float32)
        log_probs = nn.log_softmax(last_logits, axis=-1)
        mx.eval(log_probs)
        return np.array(log_probs, copy=False)

    def _forward_sequence_log_probs(self, token_ids: Sequence[int], cache: Any) -> np.ndarray:
        if self._llama_backend is not None:
            return self._llama_backend.forward_sequence_log_probs(token_ids, cache)
        x = mx.array([list(token_ids)], dtype=mx.int32)
        logits = self.model(x, cache=cache)
        log_probs = nn.log_softmax(logits[0].astype(mx.float32), axis=-1)
        mx.eval(log_probs)
        return np.array(log_probs, copy=False)

    @staticmethod
    def _trim_cache(cache: Any, n: int) -> None:
        if n <= 0:
            return
        if hasattr(cache, "trim"):
            cache.trim(n)
            return
        for layer_cache in cache:
            if hasattr(layer_cache, "trim"):
                layer_cache.trim(n)
            elif hasattr(layer_cache, "offset"):
                layer_cache.offset = max(0, layer_cache.offset - n)

    def _sync_task_cache(self, task_id: str, context: str) -> Tuple[TaskCacheSlot, bool]:
        target_ids = self._encode_context(context)

        now = time.monotonic()
        slot = self._slots.get(task_id)
        if slot is not None:
            self._slots.move_to_end(task_id)
            slot.last_used_ts = now
            old_ids = slot.token_ids

            if old_ids == target_ids:
                return slot, True

            lcp = 0
            max_lcp = min(len(old_ids), len(target_ids))
            while lcp < max_lcp and old_ids[lcp] == target_ids[lcp]:
                lcp += 1

            if lcp == len(target_ids) and lcp > 0:
                lcp -= 1

            if lcp > 0:
                trim_count = len(old_ids) - lcp
                self._trim_cache(slot.kv_cache, trim_count)
                delta = target_ids[lcp:]
                log_probs = self._forward_log_probs(delta, slot.kv_cache)
                slot.token_ids = target_ids
                slot.last_log_probs = log_probs
                slot.cached_recs = None
                slot.cached_en_recs = None
                return slot, True

            # Completely divergent context for same task: release old KV sequence before reallocating
            old_slot = self._slots.pop(task_id, None)
            if old_slot is not None:
                self._release_kv_cache(old_slot.kv_cache)

        while len(self._slots) >= self.max_task_slots:
            _, evicted = self._slots.popitem(last=False)
            self._release_kv_cache(evicted.kv_cache)
            self._clear_backend_cache()

        cache = self._alloc_kv_cache()
        log_probs = self._forward_log_probs(target_ids, cache)
        slot = TaskCacheSlot(
            task_id=task_id,
            token_ids=target_ids,
            kv_cache=cache,
            last_log_probs=log_probs,
            last_used_ts=now,
            cached_recs=None,
            cached_en_recs=None,
        )
        self._slots[task_id] = slot
        return slot, False

    def warm_context(self, task_id: str, context: str) -> Dict[str, Any]:
        t0 = time.perf_counter()
        _, hit = self._sync_task_cache(task_id, context)
        self._after_inference_housekeeping()
        return {
            "ok": True,
            "kv_cache_hit": hit,
            "latency_ms": round((time.perf_counter() - t0) * 1000.0, 2),
        }

    # ------------------------------------------------------------------
    # 1. Bilingual Proactive Auto-Recommendation (`predict_next`)
    # ------------------------------------------------------------------

    def _compute_auto_recommendations(self, slot: TaskCacheSlot, max_items: int = 8) -> List[AutoRecItem]:
        if slot.cached_recs is not None:
            return slot.cached_recs[:max_items]

        lp0 = slot.last_log_probs
        zh_lps = lp0[self._chinese_ids_np]
        top_k = min(18, len(zh_lps))
        top_rel = np.argpartition(zh_lps, -top_k)[-top_k:]
        top_rel = top_rel[np.argsort(zh_lps[top_rel])[::-1]]

        candidates: List[Tuple[str, float, str, bool, float]] = []  # (text, score, badge, is_english, raw_logp)
        seen: set[str] = set()

        def add_zh_cand(text: str, score: float, badge: str, raw_logp: float) -> None:
            if not text or not is_simplified_chinese(text):
                return
            if text[0] in LOW_VALUE_SINGLE_PARTICLES or text[-1] in LOW_VALUE_SINGLE_PARTICLES:
                return
            if text[-1] in ("和", "为", "在", "于", "与"):
                return
            if text in seen:
                return
            seen.add(text)
            candidates.append((text, score, badge, False, raw_logp))

        # A. Chinese multi-token phrase rollout
        # Keep rollout snappy for larger (>1B) models like Qwen3-1.7B while still surfacing rich AI continuations!
        is_large_model = ("1.5b" in self.model_name.lower() or "1.7b" in self.model_name.lower() or "3b" in self.model_name.lower())
        rollout_budget = 4 if is_large_model else 6
        for rank_idx, idx in enumerate(top_rel):
            tid = int(self._chinese_ids_np[idx])
            s0 = float(zh_lps[idx])
            if s0 < -7.0:
                continue
            t0_text = self.pinyin_index.token_id_to_text.get(tid, "")
            if not t0_text or not is_simplified_chinese(t0_text):
                continue

            add_zh_cand(t0_text, s0, "AI推荐", s0)

            if rank_idx < rollout_budget and s0 > -4.8 and len(t0_text) <= 4:
                step1_lp = self._forward_log_probs([tid], slot.kv_cache)
                s1_zh = step1_lp[self._chinese_ids_np]
                k2 = min(2, len(s1_zh))
                rel1 = np.argpartition(s1_zh, -k2)[-k2:]
                rel1 = rel1[np.argsort(s1_zh[rel1])[::-1]]

                best_ext_tid: Optional[int] = None
                best_ext_text = ""
                best_ext_score = -99.0

                for r1 in rel1:
                    tid1 = int(self._chinese_ids_np[r1])
                    s1 = float(s1_zh[r1])
                    if s1 < -2.6:
                        continue
                    t1_text = self.pinyin_index.token_id_to_text.get(tid1, "")
                    if not t1_text or not is_simplified_chinese(t1_text):
                        continue
                    phrase1 = t0_text + t1_text
                    if len(phrase1) > 5:
                        continue
                    if len(t1_text) == 1 and t1_text in LOW_VALUE_SINGLE_PARTICLES:
                        if best_ext_tid is None:
                            best_ext_tid = tid1
                            best_ext_text = phrase1
                            best_ext_score = s0 + s1
                        continue
                    cohesion_bonus = 0.35 if s1 > -1.2 else 0.10
                    avg1 = (s0 + s1) / 1.75 + cohesion_bonus
                    add_zh_cand(phrase1, avg1, "AI续写", s0 + s1)
                    if best_ext_tid is None:
                        best_ext_tid = tid1
                        best_ext_text = phrase1
                        best_ext_score = s0 + s1

                if rank_idx < 2 and best_ext_tid is not None and len(best_ext_text) <= 4:
                    step2_lp = self._forward_log_probs([best_ext_tid], slot.kv_cache)
                    s2_zh = step2_lp[self._chinese_ids_np]
                    r2 = int(np.argmax(s2_zh))
                    s2 = float(s2_zh[r2])
                    if s2 > -1.8:
                        tid2 = int(self._chinese_ids_np[r2])
                        t2_text = self.pinyin_index.token_id_to_text.get(tid2, "")
                        phrase2 = best_ext_text + t2_text
                        if (
                            t2_text
                            and is_simplified_chinese(t2_text)
                            and len(phrase2) <= 6
                            and not (len(t2_text) == 1 and t2_text in LOW_VALUE_SINGLE_PARTICLES)
                        ):
                            avg2 = (best_ext_score + s2) / 2.35 + 0.15
                            add_zh_cand(phrase2, avg2, "AI续写", best_ext_score + s2)
                    self._trim_cache(slot.kv_cache, 2)
                else:
                    self._trim_cache(slot.kv_cache, 1)

        # B. High-confidence English word recommendations from the same KV cache (e.g. GitHub, Python, Swift, Cache)
        if len(self._english_ids_np) > 0:
            en_lps = lp0[self._english_ids_np]
            en_k = min(8, len(en_lps))
            en_rel = np.argpartition(en_lps, -en_k)[-en_k:]
            en_rel = en_rel[np.argsort(en_lps[en_rel])[::-1]]
            seen_en_lower: set[str] = set()
            for r in en_rel:
                s_en = float(en_lps[r])
                # Only surface English in auto-recommendations when model is genuinely confident
                if s_en < -4.2:
                    continue
                tid = int(self._english_ids_np[r])
                word = self.pinyin_index.en_token_id_to_word.get(tid, "")
                low = word.lower()
                if not word or len(word) < 2 or low in ENGLISH_STOPWORDS_NEXT or low in seen_en_lower:
                    continue
                seen_en_lower.add(low)
                if word not in seen:
                    seen.add(word)
                    candidates.append((word, s_en, "AI·EN", True, s_en))

        candidates.sort(key=lambda x: x[1], reverse=True)

        recs: List[AutoRecItem] = []
        for text, score, badge, is_en, raw_lp in candidates[: max(max_items, 14)]:
            if is_en:
                recs.append(AutoRecItem(text=text, syllables=(), score=score, badge=badge, is_english=True, raw_logp=raw_lp))
            else:
                syls = _phrase_syllables(text)
                if syls:
                    recs.append(AutoRecItem(text=text, syllables=syls, score=score, badge=badge, is_english=False, raw_logp=raw_lp))

        slot.cached_recs = recs
        return recs[:max_items]

    def _compute_english_auto_recommendations(
        self,
        slot: TaskCacheSlot,
        context: str,
        max_items: int = 6,
    ) -> List[AutoRecItem]:
        """Dedicated English next-word recommendations for continuous English typing (keeps natural connectors
        like `to`, `the`, `for`, `with`, `this` and applies sentence-boundary auto-capitalization)."""
        if len(self._english_ids_np) == 0:
            slot.cached_en_recs = []
            return []

        lp0 = slot.last_log_probs
        en_lps = lp0[self._english_ids_np]
        en_k = min(32, len(en_lps))
        en_rel = np.argpartition(en_lps, -en_k)[-en_k:]
        en_rel = en_rel[np.argsort(en_lps[en_rel])[::-1]]

        best_by_lower: Dict[str, Tuple[float, str]] = {}
        for r in en_rel:
            s_en = float(en_lps[r])
            if s_en < -5.8:
                continue
            tid = int(self._english_ids_np[r])
            word = self.pinyin_index.en_token_id_to_word.get(tid, "")
            if not word or not word.isascii():
                continue
            low = word.lower()
            if len(word) == 1 and low not in ("a", "i"):
                continue
            prev = best_by_lower.get(low)
            if prev is None or s_en > prev[0]:
                best_by_lower[low] = (s_en, word)

        ranked = sorted(best_by_lower.values(), key=lambda x: x[0], reverse=True)
        recs: List[AutoRecItem] = []
        for s_en, word in ranked[: max(max_items, 8)]:
            cased = _canonical_default_english_casing(word)
            recs.append(AutoRecItem(text=cased, syllables=(), score=s_en, badge="AI·EN", is_english=True))

        slot.cached_en_recs = recs
        return recs[:max_items]

    def predict_next(
        self,
        task_id: str,
        context: str,
        max_results: int = 6,
        english_mode: bool = False,
    ) -> Dict[str, Any]:
        t0 = time.perf_counter()
        if not context.strip():
            return {"ok": True, "predictions": [], "latency_ms": 0.0, "kv_cache_hit": False}

        slot, hit = self._sync_task_cache(task_id, context)
        if english_mode:
            recs = self._compute_english_auto_recommendations(slot, context, max_items=max_results)
        else:
            recs = self._compute_auto_recommendations(slot, max_items=max_results)

        predictions = [
            {
                "text": r.text,
                "pinyin": r.pinyin,
                "score": round(r.score, 4),
                "source": "llm_english" if r.is_english else "llm_next_predict",
                "consumed_syllables": 0,
                "annotation": r.badge,
            }
            for r in recs[:max_results]
        ]

        self._after_inference_housekeeping()
        return {
            "ok": True,
            "predictions": predictions,
            "latency_ms": round((time.perf_counter() - t0) * 1000.0, 2),
            "kv_cache_hit": hit,
        }

    # ------------------------------------------------------------------
    # 2. Bilingual Pinyin + English Decoding & Context-Aware Rescoring
    # ------------------------------------------------------------------

    def predict_pinyin(
        self,
        task_id: str,
        context: str,
        scheme: str,
        raw_input: str,
        segmentations: Sequence[Sequence[str]],
        is_complete_flags: Sequence[Sequence[bool]],
        base_candidates: Sequence[Dict[str, Any]],
        max_results: int = 10,
        english_mode: bool = False,
        prefer_english: bool = False,
    ) -> Dict[str, Any]:
        t0 = time.perf_counter()
        if not raw_input and (not segmentations or not segmentations[0]):
            return {"ok": True, "candidates": [], "latency_ms": 0.0, "kv_cache_hit": False}

        has_context = len(context.strip()) > 0
        slot, hit = self._sync_task_cache(task_id, context)
        lp0 = slot.last_log_probs

        primary_syls = list(segmentations[0]) if (segmentations and segmentations[0]) else []
        primary_flags = (
            list(is_complete_flags[0])
            if is_complete_flags and primary_syls and len(is_complete_flags[0]) == len(primary_syls)
            else [True] * len(primary_syls)
        )
        total_syls = max(1, len(primary_syls))

        # ---- Step A: Chinese Pinyin-Constrained Decoding (skipped when purely Uppercase/English-mode) ----
        generated_zh: Dict[str, Tuple[float, str, int, str]] = {}
        if not english_mode and primary_syls:
            if has_context and len(primary_syls) <= 4:
                recs = self._compute_auto_recommendations(slot, max_items=12)
                for rec in recs:
                    if not rec.is_english and _matches_prefix_spans(rec.syllables, primary_syls, primary_flags):
                        est_lp = rec.raw_logp if rec.raw_logp is not None else (rec.score * (len(rec.text) ** 0.72))
                        badge = "AI推荐" if len(rec.syllables) > len(primary_syls) else "AI预测"
                        generated_zh[rec.text] = (est_lp, rec.pinyin, len(primary_syls), badge)

            self._constrained_beam_search(
                slot=slot,
                lp0=lp0,
                syllables=primary_syls,
                is_complete=primary_flags,
                has_context=has_context,
                out_generated=generated_zh,
            )

        # ---- Step B: English Word Inference & Task-Context Identifier Completion ----
        # Runs in English mode, forced/preferred English input, and 2+ letter inline English in Chinese mode.
        generated_en: Dict[str, Tuple[float, str]] = {}  # word -> (llm_logp, badge)
        if (english_mode or prefer_english or len(raw_input) >= 2) and len(raw_input) >= 1 and raw_input[0].isalpha():
            self._predict_english_words(
                slot=slot,
                lp0=lp0,
                context=context,
                raw_input=raw_input,
                english_mode=english_mode,
                out_english=generated_en,
            )

        # ---- Step C: Unified Bilingual Candidate Pool & Exact Context Logprob Rescoring ----
        pool: Dict[str, Dict[str, Any]] = {}

        is_large_model = ("1.5b" in self.model_name.lower() or "1.7b" in self.model_name.lower() or "3b" in self.model_name.lower())
        base_pool_limit = 10 if is_large_model else 16
        for bc in base_candidates[:base_pool_limit]:
            text = bc.get("text", "")
            if not text:
                continue
            is_zh = bool(CJK_ONLY_RE.match(text))
            is_en = bool(ASCII_CAND_RE.match(text))
            if not is_zh and not is_en:
                continue
            if english_mode and is_zh:
                continue
            pool[text] = {
                "text": text,
                "pinyin": bc.get("pinyin", text.lower() if is_en else ""),
                "base_score": float(bc.get("score", 0.0)),
                "consumed_syllables": int(bc.get("consumed_syllables", total_syls)),
                "from_llm_gen": False,
                "gen_logp": None,
                "badge": bc.get("annotation"),
                "is_english": is_en,
            }

        # Anchor LLM-generated Chinese phrases to the live base-candidate corpus scale.
        # Keep proactive longer extensions (`len(text) > total_syls`) concise (`<= total_syls + 2` chars,
        # e.g. 2-3 char crisp words like `会议`/`输入法` on 1 syllable, never 4-8 char long phrases!),
        # and strictly AFTER Position #1 so Space ALWAYS commits the exact syllable length typed!
        zh_base_scores = [info["base_score"] for info in pool.values() if not info["is_english"]]
        ref_zh_base = max(zh_base_scores[:3]) if zh_base_scores else 10.5
        max_composing_ext_chars = total_syls + 2

        for text, (gen_lp, py, consumed, badge) in generated_zh.items():
            is_longer_ext = (len(text) > total_syls)
            if is_longer_ext and len(text) > max_composing_ext_chars:
                continue
            if text in pool:
                pool[text]["gen_logp"] = gen_lp
                if badge in ("AI推荐", "AI续写"):
                    pool[text]["badge"] = badge
            else:
                norm_gen_lp = gen_lp / (len(text) ** 0.72)
                if norm_gen_lp < -4.5 and badge != "AI推荐":
                    continue
                if is_longer_ext:
                    # Require reasonable LLM confidence before offering a longer proactive continuation
                    if norm_gen_lp < -3.9 and badge != "AI推荐":
                        continue
                    gen_base = ref_zh_base - 0.85
                else:
                    gen_base = (ref_zh_base - 0.25) if badge == "AI推荐" else (ref_zh_base - 0.85)
                pool[text] = {
                    "text": text,
                    "pinyin": py,
                    "base_score": gen_base,
                    "consumed_syllables": consumed,
                    "from_llm_gen": True,
                    "gen_logp": gen_lp,
                    "badge": badge,
                    "is_english": False,
                }

        for word, (en_lp, badge) in generated_en.items():
            # Avoid duplicate lowercase/capitalized versions unless explicitly distinct
            existing_key = next((k for k in pool if k.lower() == word.lower()), None)
            if existing_key is not None:
                # Prefer user's explicit casing or curated/context casing
                best_text = word if (badge == "任务词" or (raw_input[0].isupper() and word[0].isupper())) else existing_key
                entry = pool.pop(existing_key)
                entry["text"] = best_text
                entry["gen_logp"] = max(en_lp, entry["gen_logp"] if entry["gen_logp"] is not None else -99.0)
                if badge == "任务词" or (badge == "AI·EN" and entry.get("badge") != "常用"):
                    entry["badge"] = badge
                pool[best_text] = entry
            else:
                pool[word] = {
                    "text": word,
                    "pinyin": word.lower(),
                    "base_score": 7.0 if badge == "任务词" else 6.0,
                    "consumed_syllables": total_syls,
                    "from_llm_gen": True,
                    "gen_logp": en_lp,
                    "badge": badge,
                    "is_english": True,
                }

        scored_items: List[Dict[str, Any]] = []
        ctx_len = len(context.strip())
        if len(raw_input) == 1 and not english_mode:
            # Single-letter prefix (e.g. `j`, `h`, `x`):
            # - With rich task context (`ctx_len >= 4`), let high-confidence LLM predictions (`会`/`会议`/`性能`) shine!
            # - With empty/short context, keep corpus frequency dominant so everyday chars (`就/家/几/机`) stay #1.
            if ctx_len >= 4:
                llm_weight = 0.95
                dict_weight = 0.72
            elif ctx_len >= 1:
                llm_weight = 0.35
                dict_weight = 1.00
            else:
                llm_weight = 0.08
                dict_weight = 1.05
        else:
            llm_weight = 1.20 if ctx_len >= 6 else (0.80 if ctx_len >= 2 else 0.40)
            dict_weight = 0.55 if ctx_len >= 6 else 0.85

        multi_token_evals = 0
        for text, info in pool.items():
            is_en = info["is_english"]
            if info["gen_logp"] is not None:
                llm_lp = info["gen_logp"]
            elif is_en:
                llm_lp = self._score_english_candidate(slot, lp0, text, multi_token_evals < 10)
                if len(self.tokenizer.encode(" " + text, add_special_tokens=False)) > 1:
                    multi_token_evals += 1
            else:
                tok_ids = self.tokenizer.encode(text, add_special_tokens=False)
                if not tok_ids:
                    continue
                if len(tok_ids) == 1:
                    llm_lp = float(lp0[tok_ids[0]])
                elif multi_token_evals < 10:
                    multi_token_evals += 1
                    llm_lp = self._score_multi_token_candidate(slot, lp0, tok_ids)
                else:
                    llm_lp = float(lp0[tok_ids[0]]) - 2.5 * (len(tok_ids) - 1)

            # Length normalization:
            # - Chinese multi-character phrases span multiple syllables/morphemes, so divide by `len**0.72`
            #   to keep coherent multi-char phrases competitive with single chars.
            # - Every English candidate is ONE single word; dividing negative log-prob by character length
            #   would artificially reward obscure ultra-long words (e.g. `Codeclination` over `Coder`/`Codes`).
            if is_en:
                norm_lp = llm_lp
            else:
                norm_lp = llm_lp / (len(text) ** 0.72)

            consumed = info["consumed_syllables"]
            coverage_ratio = min(1.0, consumed / max(1, total_syls))
            coverage_bonus = coverage_ratio * 4.5

            is_longer_zh_ext = (not is_en) and (len(text) > total_syls)
            is_proactive_ext = info["badge"] in ("AI推荐", "AI续写")
            if is_longer_zh_ext:
                # Reward genuinely high-confidence proactive continuations (`norm_lp >= -1.2` can compete for #1;
                # `-2.5 <= norm_lp < -1.2` earns front #2/#3 placement) while keeping low-confidence guesses modest.
                if ctx_len >= 2 and norm_lp >= -1.2:
                    ext_bonus = 1.65
                elif ctx_len >= 2 and norm_lp >= -2.5:
                    ext_bonus = 0.75
                else:
                    ext_bonus = -0.35 if norm_lp > -3.6 else -1.0
            elif is_proactive_ext and norm_lp > -3.6:
                ext_bonus = 1.05 if (ctx_len >= 2 and norm_lp >= -1.2) else 0.65
            elif is_proactive_ext:
                ext_bonus = -0.8
            else:
                ext_bonus = 0.0

            en_bias = 0.0
            if is_en:
                exact_match = (text.lower() == raw_input.lower())
                extra_chars = max(0, len(text) - len(raw_input))
                # Prefer shorter English completions matching the user's current prefix unless
                # a longer word is strongly favored by context or is an explicit task identifier.
                len_penalty = min(2.4, extra_chars * 0.28)
                if english_mode or prefer_english:
                    if info["badge"] == "任务词":
                        en_bias += 1.6 if exact_match else (1.0 - min(0.6, extra_chars * 0.06))
                    else:
                        en_bias += 1.5 if exact_match else (0.6 - len_penalty)
                else:
                    # Lowercase Chinese-pinyin input (e.g. `de` with `DES` in context, or `cache` vs `擦车`):
                    # Never let a task-context English word override high-frequency Chinese or user history!
                    if exact_match:
                        if info["badge"] == "任务词" and norm_lp > -5.5:
                            en_bias += 0.8
                        elif norm_lp > -3.5:
                            # Ambiguous lowercase word (e.g. `cache` vs `擦车`) strongly favored by LLM context
                            en_bias += 1.0
                    else:
                        # Partial English prefix while typing normal Chinese pinyin (e.g. `de` -> `DES`):
                        # keep Chinese #1 unless user explicitly capitalizes (`De`/`DES`) or types `des`!
                        en_bias -= 1.8 if len(raw_input) <= 2 else 0.9

            fused_score = (
                llm_weight * norm_lp
                + dict_weight * info["base_score"]
                + coverage_bonus
                + ext_bonus
                + en_bias
            )

            if is_en:
                source = "llm_english"
                badge = info["badge"] or ("AI·EN" if (has_context and norm_lp > -4.5) else "EN")
            else:
                source = "llm_generated" if info["from_llm_gen"] else "llm_reranked"
                badge = info["badge"]
                if badge is None:
                    if source == "llm_generated":
                        badge = "AI预测"
                    elif has_context and norm_lp > -3.6 and coverage_ratio >= 0.99:
                        badge = "AI"

            scored_items.append(
                {
                    "text": text,
                    "pinyin": info["pinyin"],
                    "score": round(fused_score, 4),
                    "source": source,
                    "consumed_syllables": consumed,
                    "annotation": badge,
                    "llm_logp": round(norm_lp, 4) if ctx_len >= 2 else None,
                    "_norm_lp": norm_lp,
                    "_is_longer_zh_ext": is_longer_zh_ext,
                    "_is_partial_en": is_en and (text.lower() != raw_input.lower()),
                }
            )

        scored_items.sort(key=lambda x: x["score"], reverse=True)
        if english_mode and raw_input:
            low_raw = raw_input.lower()
            exact_idx = next(
                (
                    i for i, it in enumerate(scored_items)
                    if it["text"].lower() == low_raw
                    and (float(pool.get(it["text"], {}).get("base_score", 0.0)) >= 9.0 or len(raw_input) == 1)
                ),
                None,
            )
            if exact_idx is not None and exact_idx > 0:
                scored_items.insert(0, scored_items.pop(exact_idx))
        if not english_mode and primary_syls:
            scored_items = self._apply_ux_guardrails(
                scored_items=scored_items,
                pool=pool,
                total_syls=total_syls,
                all_complete=all(primary_flags),
                prefer_english=prefer_english,
                has_context=(ctx_len >= 2),
            )

        final_candidates = [
            {k: v for k, v in it.items() if not k.startswith("_")}
            for it in scored_items[:max_results]
        ]

        self._after_inference_housekeeping()
        return {
            "ok": True,
            "candidates": final_candidates,
            "latency_ms": round((time.perf_counter() - t0) * 1000.0, 2),
            "kv_cache_hit": hit,
        }

    @staticmethod
    def _apply_ux_guardrails(
        scored_items: List[Dict[str, Any]],
        pool: Dict[str, Dict[str, Any]],
        total_syls: int,
        all_complete: bool,
        prefer_english: bool,
        has_context: bool = False,
    ) -> List[Dict[str, Any]]:
        """Post-ranking guardrails keeping Space-bar defaults crisp while surfacing proactive AI extensions."""
        items = list(scored_items)
        # 1. Partial English prefix (`DES` on `de`) must never steal Position #1 from Chinese (`的`);
        #    exact-match English (`Cache` on `cache`) remains eligible to win when strongly favored by context.
        if not prefer_english and items and items[0]["_is_partial_en"]:
            first_non_partial = next(
                (i for i, it in enumerate(items) if not it["_is_partial_en"] and not it["_is_longer_zh_ext"]),
                None,
            )
            if first_non_partial is not None:
                items.insert(0, items.pop(first_non_partial))

        # 2. For complete single-syllable inputs (`de`, `yi`, `dui`), keep high-frequency dictionary
        #    anchors (`base_score >= 11.0`, e.g. 的/得/地) ahead of low-frequency homophones.
        #    Ultra-high-confidence contextual AI candidates (`_norm_lp >= -1.2`) remain eligible for the front.
        if not prefer_english and total_syls == 1 and all_complete:
            ultra_high_non_anchors = [
                it for it in items
                if has_context
                and not it["_is_partial_en"]
                and not str(it.get("source", "")).startswith("llm_english")
                and float(it.get("_norm_lp", -99.0)) >= -1.2
                and float(pool.get(it["text"], {}).get("base_score", 0.0)) < 11.0
            ]
            anchors = [
                it for it in items
                if not it["_is_partial_en"] and not it["_is_longer_zh_ext"]
                and not str(it.get("source", "")).startswith("llm_english")
                and float(pool.get(it["text"], {}).get("base_score", 0.0)) >= 11.0
            ]
            if anchors:
                anchors.sort(key=lambda it: float(pool.get(it["text"], {}).get("base_score", 0.0)), reverse=True)
                anchor_texts = {it["text"] for it in anchors}
                ultra_texts = {it["text"] for it in ultra_high_non_anchors}
                ultra_anchors = [it for it in anchors if has_context and float(it.get("_norm_lp", -99.0)) >= -1.2]
                rest_anchors = [it for it in anchors if it not in ultra_anchors]
                front = sorted(ultra_anchors + ultra_high_non_anchors, key=lambda it: it["score"], reverse=True)
                front_texts = {it["text"] for it in front}
                items = front + rest_anchors + [
                    it for it in items
                    if it["text"] not in front_texts and it["text"] not in anchor_texts and it["text"] not in ultra_texts
                ]

        # 2b. For complete multi-syllable inputs (`yin'wei` -> 因为, `wo'men` -> 我们), prevent obscure
        #     homophones (>150x rarer in corpus: base_score <= anchor - 2.2) with weak LLM probability
        #     from jumping ahead of dominant dictionary words (`base_score >= 11.0`).
        if not prefer_english and total_syls >= 2 and all_complete:
            exact_zh_bases = [
                float(pool.get(it["text"], {}).get("base_score", 0.0))
                for it in items
                if not it["_is_partial_en"] and not it["_is_longer_zh_ext"]
                and not str(it.get("source", "")).startswith("llm_english")
                and int(it.get("consumed_syllables", 0)) >= total_syls
            ]
            top_base = max(exact_zh_bases) if exact_zh_bases else 0.0
            if top_base >= 11.0:
                dominant_anchors = [
                    it for it in items
                    if not it["_is_partial_en"] and not it["_is_longer_zh_ext"]
                    and not str(it.get("source", "")).startswith("llm_english")
                    and int(it.get("consumed_syllables", 0)) >= total_syls
                    and float(pool.get(it["text"], {}).get("base_score", 0.0)) >= 11.0
                ]
                if dominant_anchors:
                    anchor_texts = {it["text"] for it in dominant_anchors}
                    first_anchor_idx = next(i for i, it in enumerate(items) if it["text"] in anchor_texts)
                    # Only keep non-anchor items ahead of the first dominant anchor if they are either
                    # comparable in frequency (`base_score > top_base - 2.2`) OR strongly predicted by LLM (`_norm_lp > -2.5`).
                    leading_valid: List[Dict[str, Any]] = []
                    demoted_obscure: List[Dict[str, Any]] = []
                    for it in items[:first_anchor_idx]:
                        it_base = float(pool.get(it["text"], {}).get("base_score", 0.0))
                        it_lp = float(it.get("_norm_lp", -99.0))
                        is_exact_en = str(it.get("source", "")).startswith("llm_english") and not it["_is_partial_en"]
                        if is_exact_en or it_base > (top_base - 2.2) or it_lp > -2.5:
                            leading_valid.append(it)
                        else:
                            demoted_obscure.append(it)
                    if demoted_obscure:
                        rest = items[first_anchor_idx:]
                        # Place demoted obscure items right after the dominant anchors
                        last_anchor_pos = max(i for i, it in enumerate(rest) if it["text"] in anchor_texts)
                        items = (
                            leading_valid
                            + rest[: last_anchor_pos + 1]
                            + demoted_obscure
                            + rest[last_anchor_pos + 1 :]
                        )

        # 3. Position #1 must remain exact-length; interleave up to 3 concise proactive AI continuations right after #1.
        # 3. Proactive longer AI continuations:
        #    - Ultra-high contextual probability (`_norm_lp >= -1.2`) that ALREADY outscored exact #1 earns Position #1!
        #    - Otherwise keep exact #1 and place high-confidence continuations (`_norm_lp >= -2.5`) immediately at #2/#3.
        exact_items = [it for it in items if not it["_is_longer_zh_ext"]]
        longer_exts = [it for it in items if it["_is_longer_zh_ext"]]
        if exact_items and longer_exts:
            top_exts = longer_exts[:3]
            top_ext = top_exts[0]
            allow_ext_first = (
                has_context
                and float(top_ext.get("_norm_lp", -99.0)) >= -1.2
                and top_ext["score"] >= exact_items[0]["score"]
            )
            if allow_ext_first:
                reordered: List[Dict[str, Any]] = [top_ext, exact_items[0]]
                ei, xi = 1, 1
            else:
                reordered = [exact_items[0]]
                ei, xi = 1, 0
                if (has_context and float(top_ext.get("_norm_lp", -99.0)) >= -2.5) or top_ext["score"] >= exact_items[0]["score"] - 2.0:
                    reordered.append(top_ext)
                    xi = 1
            while ei < len(exact_items) or xi < len(top_exts):
                if ei < len(exact_items):
                    reordered.append(exact_items[ei])
                    ei += 1
                if xi < len(top_exts):
                    reordered.append(top_exts[xi])
                    xi += 1
            items = reordered

        return items

    def _score_english_candidate(
        self,
        slot: TaskCacheSlot,
        lp0: np.ndarray,
        word: str,
        allow_multi_forward: bool,
    ) -> float:
        """Compute `max(log P(' ' + word | context), log P(word | context))` so BPE space-prefixed English
        words are scored accurately right after Chinese or English text without upward clamping."""
        best_lp: Optional[float] = None
        for variant in (" " + word, word):
            tok_ids = self.tokenizer.encode(variant, add_special_tokens=False)
            if not tok_ids:
                continue
            if len(tok_ids) == 1:
                lp = float(lp0[tok_ids[0]])
            elif allow_multi_forward and len(tok_ids) <= 4:
                lp = self._score_multi_token_candidate(slot, lp0, tok_ids)
            else:
                lp = float(lp0[tok_ids[0]]) - 4.5 * (len(tok_ids) - 1)
            if best_lp is None or lp > best_lp:
                best_lp = lp
        return best_lp if best_lp is not None else -30.0

    def _predict_english_words(
        self,
        slot: TaskCacheSlot,
        lp0: np.ndarray,
        context: str,
        raw_input: str,
        english_mode: bool,
        out_english: Dict[str, Tuple[float, str]],
    ) -> None:
        """Combine task-context English identifiers + LLM vocab English prefix predictions."""
        # 1. Task-context English words/identifiers (e.g. `lldb-rpc-server`, `SmartPinyinIM`, `KVCache`)
        # Use TRUE LLM log-probability (never forge an upward clamp like max(lp, -2.5)!) so task words
        # only win when genuinely appropriate in context or explicitly requested (uppercase / non-pinyin).
        # Skip ordinary dictionary words that merely happened to start an earlier sentence (`The`, `This`, `Please`)
        # so they never hijack lowercase mid-sentence typing (`the`) with forced TitleCase!
        ctx_words = _extract_context_english_words(context, raw_input, min_prefix_len=1 if english_mode else 2)
        for cw in ctx_words[:4]:
            is_plain_title_or_lower = (
                cw.isalpha()
                and len(cw) >= 2
                and cw[1:].islower()
                and not (cw.isupper())
            )
            if is_plain_title_or_lower:
                low_cw = cw.lower()
                # If the exact lowercase word is already a normal indexed English token, do not force it as `任务词`
                if any(e.word == low_cw for e in self.pinyin_index.match_english_prefix(low_cw, limit=12)):
                    continue
            cased_cw = _apply_user_casing(cw, raw_input)
            lp = self._score_english_candidate(slot, lp0, cased_cw, allow_multi_forward=True)
            out_english[cased_cw] = (lp, "任务词")

        # 2. Direct O(1) lookup over Qwen2.5's indexed English tokens matching `raw_input`
        en_matches = self.pinyin_index.match_english_prefix(raw_input, limit=80)
        if not en_matches:
            return

        best_by_lower: Dict[str, Tuple[float, str]] = {}
        for entry in en_matches:
            lp = float(lp0[entry.token_id])
            prev = best_by_lower.get(entry.lower)
            if prev is None or lp > prev[0]:
                best_by_lower[entry.lower] = (lp, entry.word)

        ranked = sorted(best_by_lower.values(), key=lambda x: x[0], reverse=True)
        threshold = -9.5 if english_mode else -6.5
        for lp, word in ranked[:6]:
            if lp < threshold:
                continue
            cased = _apply_user_casing(word, raw_input)
            if cased not in out_english:
                out_english[cased] = (lp, "AI·EN")

    def _score_multi_token_candidate(
        self,
        slot: TaskCacheSlot,
        lp0: np.ndarray,
        tok_ids: Sequence[int],
    ) -> float:
        total_lp = float(lp0[tok_ids[0]])
        if len(tok_ids) == 1:
            return total_lp
        prefix = tok_ids[:-1]
        seq_lps = self._forward_sequence_log_probs(prefix, slot.kv_cache)
        self._trim_cache(slot.kv_cache, len(prefix))
        for step_idx, next_tid in enumerate(tok_ids[1:]):
            total_lp += float(seq_lps[step_idx, next_tid])
        return total_lp

    def _constrained_beam_search(
        self,
        slot: TaskCacheSlot,
        lp0: np.ndarray,
        syllables: Sequence[str],
        is_complete: Sequence[bool],
        has_context: bool,
        out_generated: Dict[str, Tuple[float, str, int, str]],
    ) -> None:
        n = len(syllables)
        if n == 0 or n > 12:
            return

        step1_matches = self.pinyin_index.match_prefix_tokens(
            syllables, is_complete, allow_extension=has_context
        )
        if not step1_matches:
            return

        scored_step1: List[Tuple[float, ChineseTokenEntry, int]] = []
        for entry, consumed in step1_matches:
            lp = float(lp0[entry.token_id])
            scored_step1.append((lp, entry, consumed))
        scored_step1.sort(key=lambda x: x[0], reverse=True)

        partial_beams: List[Tuple[float, List[int], str, List[str], int]] = []
        for lp, entry, consumed in scored_step1[:24]:
            if consumed == n:
                is_ext = len(entry.syllables) > n
                if is_ext and lp < -3.8:
                    continue
                badge = "AI推荐" if is_ext else "AI预测"
                py = "'".join(entry.syllables)
                prev = out_generated.get(entry.text)
                if prev is None or lp > prev[0]:
                    out_generated[entry.text] = (lp, py, n, badge)
            elif consumed < n and len(partial_beams) < 4 and lp > -8.5:
                partial_beams.append((lp, [entry.token_id], entry.text, list(entry.syllables), consumed))

        for _step in range(2):
            if not partial_beams:
                break
            next_beams: List[Tuple[float, List[int], str, List[str], int]] = []
            for beam_lp, tids, text, acc_syls, consumed in partial_beams[:3]:
                rem_syls = syllables[consumed:]
                rem_flags = is_complete[consumed:]
                matches = self.pinyin_index.match_prefix_tokens(rem_syls, rem_flags, allow_extension=False)
                if not matches:
                    continue

                step_lp = self._forward_log_probs(tids, slot.kv_cache)
                self._trim_cache(slot.kv_cache, len(tids))

                ranked: List[Tuple[float, ChineseTokenEntry, int]] = []
                for entry, add_c in matches:
                    ranked.append((beam_lp + float(step_lp[entry.token_id]), entry, add_c))
                ranked.sort(key=lambda x: x[0], reverse=True)

                for total_lp, entry, add_c in ranked[:4]:
                    new_text = text + entry.text
                    new_syls = acc_syls + list(entry.syllables)
                    new_consumed = consumed + add_c
                    if new_consumed == n:
                        py = "'".join(new_syls)
                        prev = out_generated.get(new_text)
                        if prev is None or total_lp > prev[0]:
                            out_generated[new_text] = (total_lp, py, n, "AI预测")
                    elif new_consumed < n:
                        next_beams.append((total_lp, tids + [entry.token_id], new_text, new_syls, new_consumed))

            next_beams.sort(key=lambda x: x[0], reverse=True)
            partial_beams = next_beams[:3]
