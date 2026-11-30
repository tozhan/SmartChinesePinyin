"""Offline Bilingual (Simplified Chinese Pinyin + English) Token Index for MLX LLM.

Precomputes:
1. Every pure Simplified Chinese BPE token in Qwen2.5's vocabulary -> valid Pinyin syllable sequences.
2. Clean whole-word English BPE tokens in Qwen2.5's vocabulary -> prefix buckets for fast
   English completion, Chinese-vs-English disambiguation, and bilingual next-input prediction.
"""

from __future__ import annotations

import gc
import hashlib
import json
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Sequence, Set, Tuple

from pypinyin import Style, lazy_pinyin

CJK_ONLY_RE = re.compile(r"^[\u4e00-\u9fff]+$")
ENGLISH_TOKEN_RE = re.compile(r"^ ?([A-Za-z]{2,20})$")

# Common everyday Mandarin polyphones (多音字) — avoids archaic classical readings like 前->jian, 喊->jian.
COMMON_POLYPHONES: Dict[str, Tuple[str, ...]] = {
    "长": ("chang", "zhang"),
    "行": ("xing", "hang"),
    "重": ("zhong", "chong"),
    "乐": ("le", "yue"),
    "地": ("di", "de"),
    "得": ("de", "dei"),
    "还": ("hai", "huan"),
    "觉": ("jue", "jiao"),
    "调": ("tiao", "diao"),
    "朝": ("chao", "zhao"),
    "着": ("zhe", "zhao", "zhuo"),
    "都": ("dou", "du"),
    "和": ("he", "huo"),
    "会": ("hui", "kuai"),
    "藏": ("cang", "zang"),
    "降": ("jiang", "xiang"),
    "弹": ("dan", "tan"),
    "传": ("chuan", "zhuan"),
    "率": ("lv", "shuai"),
    "参": ("can", "shen"),
    "差": ("cha", "chai"),
    "单": ("dan", "shan"),
    "度": ("du", "duo"),
    "给": ("gei", "ji"),
    "解": ("jie", "xie"),
    "劲": ("jin", "jing"),
    "卡": ("ka", "qia"),
    "落": ("luo", "la"),
    "露": ("lu", "lou"),
    "绿": ("lv", "lu"),
    "没": ("mei", "mo"),
    "模": ("mo", "mu"),
    "奇": ("qi", "ji"),
    "强": ("qiang", "jiang"),
    "省": ("sheng", "xing"),
    "盛": ("sheng", "cheng"),
    "似": ("si", "shi"),
    "宿": ("su", "xiu"),
    "提": ("ti", "di"),
    "系": ("xi", "ji"),
    "削": ("xue", "xiao"),
    "校": ("xiao", "jiao"),
    "血": ("xue", "xie"),
    "咽": ("yan", "ye"),
    "择": ("ze", "zhai"),
    "折": ("zhe", "she"),
    "便": ("bian", "pian"),
    "薄": ("bao", "bo"),
    "泊": ("bo", "po"),
    "背": ("bei",),
    "曾": ("ceng", "zeng"),
    "查": ("cha", "zha"),
    "称": ("cheng", "chen"),
    "乘": ("cheng", "sheng"),
    "仇": ("chou", "qiu"),
    "佛": ("fo", "fu"),
    "龟": ("gui", "jun"),
    "贾": ("jia", "gu"),
    "角": ("jiao", "jue"),
    "秘": ("mi", "bi"),
    "娜": ("na", "nuo"),
    "胖": ("pang", "pan"),
    "区": ("qu", "ou"),
    "塞": ("sai", "se"),
    "刹": ("sha", "cha"),
    "厦": ("sha", "xia"),
    "石": ("shi", "dan"),
    "说": ("shuo", "shui"),
    "数": ("shu",),
    "吓": ("xia", "he"),
    "叶": ("ye", "xie"),
    "殷": ("yin", "yan"),
    "约": ("yue",),
    "员": ("yuan",),
    "爪": ("zhua", "zhao"),
    "综": ("zong",),
    "啊": ("a",),
    "嗯": ("en",),
}


def is_simplified_chinese(text: str) -> bool:
    if not text or not CJK_ONLY_RE.match(text):
        return False
    try:
        text.encode("gb2312")
        return True
    except UnicodeEncodeError:
        return False


def normalize_syllable(raw: str) -> str:
    s = raw.strip().lower().replace("ü", "v").replace("u:", "v")
    if s == "lue":
        return "lve"
    if s == "nue":
        return "nve"
    return re.sub(r"[^a-z]", "", s)


@dataclass(frozen=True, slots=True)
class ChineseTokenEntry:
    token_id: int
    text: str
    syllables: Tuple[str, ...]

    @property
    def initials(self) -> str:
        return "".join(s[0] for s in self.syllables if s)


@dataclass(frozen=True, slots=True)
class EnglishTokenEntry:
    token_id: int
    word: str           # stripped ASCII word, e.g. "Python", "cache"
    lower: str          # lowercase key, e.g. "python", "cache"
    leading_space: bool


class TokenPinyinIndex:
    """Fast in-memory bilingual index mapping Pinyin spans & English prefixes -> LLM token IDs."""

    def __init__(self) -> None:
        self.chinese_token_ids: List[int] = []
        self.token_id_to_text: Dict[int, str] = {}
        self.token_id_to_primary_pinyin: Dict[int, str] = {}
        self.by_first_letter: Dict[str, List[ChineseTokenEntry]] = {}
        self.by_first_syllable: Dict[str, List[ChineseTokenEntry]] = {}

        # English whole-word index
        self.english_token_ids: List[int] = []
        self.en_token_id_to_word: Dict[int, str] = {}
        self.en_by_first: Dict[str, List[EnglishTokenEntry]] = {}
        self.en_by_prefix2: Dict[str, List[EnglishTokenEntry]] = {}

    @property
    def size(self) -> int:
        return len(self.chinese_token_ids)

    @property
    def english_size(self) -> int:
        return len(self.english_token_ids)

    @classmethod
    def build_or_load(cls, tokenizer, model_id: str, cache_dir: Path) -> "TokenPinyinIndex":
        h = hashlib.sha256(f"v3_bilingual:{model_id}:{tokenizer.vocab_size}".encode("utf-8")).hexdigest()[:12]
        cache_name = f"token_pinyin_cache_{h}.json"
        fallback_dir = Path.home() / "Library" / "Application Support" / "SmartPinyin" / "cache"

        idx = cls()
        for candidate_path in (cache_dir / cache_name, fallback_dir / cache_name):
            if candidate_path.exists():
                t0 = time.time()
                try:
                    data = json.loads(candidate_path.read_text(encoding="utf-8"))
                    idx._populate_zh_records(data["records"])
                    idx._populate_en_records(data.get("en_records", []))
                    del data
                    gc.collect()
                    print(
                        f"[pinyin_index] Loaded {idx.size:,} zh + {idx.english_size:,} en tokens from cache "
                        f"{candidate_path.name} in {(time.time() - t0)*1000:.0f}ms."
                    )
                    return idx
                except Exception as exc:
                    print(f"[pinyin_index] Cache load failed ({exc}), rebuilding...")

        # Ensure a writable directory exists only when rebuilding cache (app bundle Resources may be read-only!)
        write_path = cache_dir / cache_name
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
            if not os.access(cache_dir, os.W_OK):
                fallback_dir.mkdir(parents=True, exist_ok=True)
                write_path = fallback_dir / cache_name
        except OSError:
            fallback_dir.mkdir(parents=True, exist_ok=True)
            write_path = fallback_dir / cache_name
        cache_path = write_path

        t0 = time.time()
        zh_records: List[Tuple[int, str, List[List[str]]]] = []
        en_records: List[Tuple[int, str, bool]] = []
        vocab_size = getattr(tokenizer, "vocab_size", len(tokenizer))

        # Load macOS dictionary (if present) so English token index stays clean & compact
        sys_dict: Set[str] = set()
        dict_path = Path("/usr/share/dict/words")
        if dict_path.exists():
            for line in dict_path.read_text(encoding="utf-8", errors="ignore").splitlines():
                w = line.strip()
                if 2 <= len(w) <= 20 and w.isalpha():
                    sys_dict.add(w.lower())

        for tid in range(vocab_size):
            try:
                raw_text = tokenizer.decode([tid])
            except Exception:
                continue
            if not raw_text:
                continue

            # 1. Pure Simplified Chinese tokens
            if len(raw_text) <= 8 and is_simplified_chinese(raw_text):
                syl_variants: List[List[str]] = []
                if len(raw_text) == 1:
                    if raw_text in COMMON_POLYPHONES:
                        for r in COMMON_POLYPHONES[raw_text]:
                            syl_variants.append([normalize_syllable(r)])
                    else:
                        primary = lazy_pinyin(raw_text, style=Style.NORMAL, errors="ignore")
                        if primary:
                            nr = normalize_syllable(primary[0])
                            if nr:
                                syl_variants.append([nr])
                else:
                    primary = [
                        normalize_syllable(s)
                        for s in lazy_pinyin(raw_text, style=Style.NORMAL, errors="ignore")
                    ]
                    if len(primary) == len(raw_text) and all(primary):
                        syl_variants.append(primary)
                        if raw_text[0] in COMMON_POLYPHONES:
                            for alt in COMMON_POLYPHONES[raw_text[0]]:
                                na = normalize_syllable(alt)
                                if na and na != primary[0]:
                                    variant = [na] + primary[1:]
                                    if variant not in syl_variants:
                                        syl_variants.append(variant)
                if syl_variants:
                    zh_records.append((tid, raw_text, syl_variants))
                continue

            # 2. Clean whole-word English tokens (with or without leading space)
            m = ENGLISH_TOKEN_RE.match(raw_text)
            if m:
                word = m.group(1)
                low = word.lower()
                has_space = raw_text.startswith(" ")
                # Keep real English words + high-frequency tech/code tokens (tid < 45000)
                if (sys_dict and low in sys_dict) or (tid < 45000 and len(word) >= 2):
                    en_records.append((tid, word, has_space))

        idx._populate_zh_records(zh_records)
        idx._populate_en_records(en_records)
        try:
            cache_path.write_text(
                json.dumps(
                    {"model_id": model_id, "records": zh_records, "en_records": en_records},
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
        except Exception as exc:
            print(f"[pinyin_index] Warning: failed to write cache: {exc}")

        del zh_records, en_records
        gc.collect()
        print(
            f"[pinyin_index] Indexed {idx.size:,} zh + {idx.english_size:,} en tokens "
            f"({vocab_size:,} total vocab) in {time.time() - t0:.2f}s."
        )
        return idx

    def _populate_zh_records(self, records: Sequence[Tuple[int, str, Sequence[Sequence[str]]]]) -> None:
        seen_tids: Set[int] = set()
        for tid, text, variants in records:
            tid_int = int(tid)
            if tid_int not in seen_tids:
                seen_tids.add(tid_int)
                self.chinese_token_ids.append(tid_int)
                self.token_id_to_text[tid_int] = text
                if variants:
                    self.token_id_to_primary_pinyin[tid_int] = "'".join(variants[0])

            for var in variants:
                syl_tuple = tuple(var)
                if not syl_tuple or not syl_tuple[0]:
                    continue
                entry = ChineseTokenEntry(token_id=tid_int, text=text, syllables=syl_tuple)
                first_syl = syl_tuple[0]
                self.by_first_letter.setdefault(first_syl[0], []).append(entry)
                self.by_first_syllable.setdefault(first_syl, []).append(entry)

    def _populate_en_records(self, records: Sequence[Tuple[int, str, bool]]) -> None:
        seen_tids: Set[int] = set()
        for tid, word, has_space in records:
            tid_int = int(tid)
            if tid_int in seen_tids:
                continue
            seen_tids.add(tid_int)
            low = word.lower()
            entry = EnglishTokenEntry(
                token_id=tid_int,
                word=word,
                lower=low,
                leading_space=bool(has_space),
            )
            self.english_token_ids.append(tid_int)
            self.en_token_id_to_word[tid_int] = word
            self.en_by_first.setdefault(low[0], []).append(entry)
            if len(low) >= 2:
                self.en_by_prefix2.setdefault(low[:2], []).append(entry)

    def match_prefix_tokens(
        self,
        syllables: Sequence[str],
        is_complete: Sequence[bool],
        allow_extension: bool = False,
    ) -> List[Tuple[ChineseTokenEntry, int]]:
        if not syllables:
            return []

        first_syl = syllables[0]
        first_complete = is_complete[0] if is_complete else True
        if not first_syl:
            return []

        pool = self.by_first_syllable.get(first_syl, ()) if first_complete else self.by_first_letter.get(first_syl[0], ())
        n = len(syllables)
        matches: List[Tuple[ChineseTokenEntry, int]] = []
        seen_tid_consumed: Set[Tuple[int, int]] = set()

        for entry in pool:
            m = len(entry.syllables)
            if m <= n:
                if _spans_match(entry.syllables, syllables[:m], is_complete[:m]):
                    key = (entry.token_id, m)
                    if key not in seen_tid_consumed:
                        seen_tid_consumed.add(key)
                        matches.append((entry, m))
            elif allow_extension and m <= n + 2:
                if _spans_match(entry.syllables[:n], syllables, is_complete):
                    key = (entry.token_id, n)
                    if key not in seen_tid_consumed:
                        seen_tid_consumed.add(key)
                        matches.append((entry, n))

        return matches

    def match_english_prefix(self, prefix: str, limit: int = 80) -> List[EnglishTokenEntry]:
        """Find all indexed English word tokens starting with `prefix` (case-insensitive)."""
        low = prefix.strip().lower()
        if not low or not low[0].isalpha():
            return []
        pool = self.en_by_prefix2.get(low[:2], ()) if len(low) >= 2 else self.en_by_first.get(low[0], ())
        if not pool:
            return []
        out: List[EnglishTokenEntry] = []
        for entry in pool:
            if entry.lower.startswith(low):
                out.append(entry)
                if len(out) >= limit:
                    break
        return out


def _spans_match(
    token_syls: Sequence[str],
    query_syls: Sequence[str],
    query_complete: Sequence[bool],
) -> bool:
    for ts, qs, comp in zip(token_syls, query_syls, query_complete):
        if comp:
            if ts != qs:
                return False
        else:
            if not ts.startswith(qs):
                return False
    return True
