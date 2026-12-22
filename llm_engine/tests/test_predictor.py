"""Integration and unit tests for the offline local MLX LLM predictor."""

from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

# Guarantee strict offline mode
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "llm_engine"))

from predictor import MLXPinyinPredictor  # noqa: E402

MODEL_DIR = ROOT / "models" / "Qwen2.5-0.5B-4bit"
CACHE_DIR = ROOT / "data"


@pytest.fixture(scope="module")
def predictor() -> MLXPinyinPredictor:
    assert MODEL_DIR.exists(), f"Missing local model at {MODEL_DIR}"
    return MLXPinyinPredictor(str(MODEL_DIR), CACHE_DIR)


def test_vocab_pinyin_index_coverage(predictor: MLXPinyinPredictor) -> None:
    assert predictor.pinyin_index.size > 15000
    # Verify exact syllable lookup finds common tokens
    matches = predictor.pinyin_index.match_prefix_tokens(["shu", "ru", "fa"], [True, True, True])
    texts = {m[0].text for m in matches}
    assert any(t in texts for t in ("输", "输入", "输入法"))


def test_zero_pinyin_next_input_prediction(predictor: MLXPinyinPredictor) -> None:
    res = predictor.predict_next(
        task_id="test_meeting",
        context="今天下午三点我们开个产品评审",
        max_results=6,
    )
    assert res["ok"] is True
    preds = [p["text"] for p in res["predictions"]]
    print("\n[next after 产品评审]:", preds, f"({res['latency_ms']}ms)")
    assert len(preds) > 0
    assert "的" not in preds, "Bare low-value particle '的' should be filtered out"
    assert any("会" in p for p in preds), f"Expected meeting continuation like 会/会议, got {preds}"

    # Multi-token phrase rollout: after "开发一个全程离线不联网的中文拼音", should recommend "输入法"!
    res2 = predictor.predict_next(
        task_id="test_ime_rollout",
        context="我正在苹果芯片上开发一个全程离线不联网的中文拼音",
        max_results=6,
    )
    preds2 = [p["text"] for p in res2["predictions"]]
    print("[next after 中文拼音]:", preds2, f"({res2['latency_ms']}ms)")
    assert any("输入法" in p for p in preds2), f"Expected multi-token rollout '输入法', got {preds2}"


def test_proactive_first_keystroke_recommendation(predictor: MLXPinyinPredictor) -> None:
    # Even when user only typed `sh` (1 incomplete initial!), proactive auto-recommendation should surface `输入法`!
    res = predictor.predict_pinyin(
        task_id="test_ime_rollout",
        context="我正在苹果芯片上开发一个全程离线不联网的中文拼音",
        scheme="full",
        raw_input="sh",
        segmentations=[["sh"]],
        is_complete_flags=[[False]],
        base_candidates=[
            {"text": "是", "pinyin": "shi", "score": 9.0, "consumed_syllables": 1},
            {"text": "上", "pinyin": "shang", "score": 8.8, "consumed_syllables": 1},
            {"text": "时", "pinyin": "shi", "score": 8.5, "consumed_syllables": 1},
        ],
        max_results=6,
    )
    texts = [c["text"] for c in res["candidates"]]
    print("[proactive 1st-keystroke 'sh']:", texts, f"({res['latency_ms']}ms)")
    # With Scheme 1 confidence-tiered promotion, ultra-high-confidence proactive AI ('输入'/'输入法')
    # can claim Position #1 directly when context strongly predicts it!
    assert "输入" in texts[0], f"Expected ultra-high-confidence '输入'/'输入法' at #1 for 'sh', got {texts}"
    assert res["candidates"][0].get("llm_logp") is not None and res["candidates"][0]["llm_logp"] >= -1.2
    assert any("输入法" in t for t in texts[:6]), f"Expected '输入法' in top-6 for 'sh', got {texts}"

    # Single-letter Xiaohe 1st keystroke with strong context (`产品评审` + `h` -> `会`/`会议` in top-2!)
    res_h = predictor.predict_pinyin(
        task_id="task_first_key_h",
        context="今天下午我们一起开一个产品评审",
        scheme="xiaohe",
        raw_input="h",
        segmentations=[["h"]],
        is_complete_flags=[[False]],
        base_candidates=[
            {"text": "和", "pinyin": "he", "score": 11.70, "consumed_syllables": 1},
            {"text": "会", "pinyin": "hui", "score": 11.50, "consumed_syllables": 1},
            {"text": "好", "pinyin": "hao", "score": 11.47, "consumed_syllables": 1},
            {"text": "很", "pinyin": "hen", "score": 11.41, "consumed_syllables": 1},
        ],
        max_results=6,
    )
    texts_h = [c["text"] for c in res_h["candidates"]]
    print("[proactive 1-letter 'h' after 产品评审]:", texts_h)
    # High-confidence context match (`会` / `会议`) must occupy top-2 slots!
    assert texts_h[0] in ("会", "会议"), f"Expected 会 or 会议 at #1 after 产品评审, got {texts_h}"
    assert {"会", "会议"}.issubset(set(texts_h[:3])), f"Expected both 会 and 会议 in top-3, got {texts_h}"
    assert res_h["candidates"][0].get("llm_logp") is not None

    # Single-letter with empty context (`j`) must keep everyday high-freq `就` at #1!
    res_empty_j = predictor.predict_pinyin(
        task_id="task_empty_j",
        context="",
        scheme="xiaohe",
        raw_input="j",
        segmentations=[["j"]],
        is_complete_flags=[[False]],
        base_candidates=[
            {"text": "就", "pinyin": "jiu", "score": 11.59, "consumed_syllables": 1},
            {"text": "家", "pinyin": "jia", "score": 11.36, "consumed_syllables": 1},
            {"text": "几", "pinyin": "ji", "score": 11.30, "consumed_syllables": 1},
            {"text": "解", "pinyin": "jie", "score": 10.34, "consumed_syllables": 1},
        ],
        max_results=6,
    )
    texts_j = [c["text"] for c in res_empty_j["candidates"]]
    print("[empty-context 1-letter 'j']:", texts_j)
    assert texts_j[0] == "就", f"Expected 就 #1 for empty-context j, got {texts_j}"
    assert all(c.get("llm_logp") is None for c in res_empty_j["candidates"]), "Empty context must not emit llm_logp"


def test_context_disambiguates_same_pinyin(predictor: MLXPinyinPredictor) -> None:
    # Same pinyin `kai'hui` vs `kai'fa` with abbreviated `kai` or exact `kai'hui` / `fang'an` vs `fan'gan`
    # Better yet: exact same pinyin `ji'shu` (技术 vs 计数 vs 寄宿) or `shi'jian` (时间 vs 实践 vs 事件)
    base_cands = [
        {"text": "时间", "pinyin": "shi'jian", "score": 9.0, "consumed_syllables": 2},
        {"text": "实践", "pinyin": "shi'jian", "score": 8.0, "consumed_syllables": 2},
        {"text": "事件", "pinyin": "shi'jian", "score": 8.2, "consumed_syllables": 2},
    ]

    r_time = predictor.predict_pinyin(
        task_id="task_schedule",
        context="明天会议的具体安排和开始",
        scheme="full",
        raw_input="shijian",
        segmentations=[["shi", "jian"]],
        is_complete_flags=[[True, True]],
        base_candidates=base_cands,
        max_results=6,
    )
    top_time = [c["text"] for c in r_time["candidates"]]
    print("\n[context=schedule, pinyin=shijian]:", top_time, f"({r_time['latency_ms']}ms, hit={r_time['kv_cache_hit']})")
    assert top_time[0] == "时间"

    r_practice = predictor.predict_pinyin(
        task_id="task_engineering",
        context="理论必须结合工程落地与最佳",
        scheme="full",
        raw_input="shijian",
        segmentations=[["shi", "jian"]],
        is_complete_flags=[[True, True]],
        base_candidates=base_cands,
        max_results=6,
    )
    top_practice = [c["text"] for c in r_practice["candidates"]]
    print("[context=engineering, pinyin=shijian]:", top_practice, f"({r_practice['latency_ms']}ms)")
    assert top_practice[0] == "实践"


def test_abbreviated_initials_with_task_context(predictor: MLXPinyinPredictor) -> None:
    # User typed abbreviated initials `srf` (or partial) after talking about developing a Chinese IME
    r = predictor.predict_pinyin(
        task_id="task_ime",
        context="我正在用本地大模型开发一个中文拼音",
        scheme="full",
        raw_input="shurufa",
        segmentations=[["shu", "ru", "fa"]],
        is_complete_flags=[[True, True, True]],
        base_candidates=[
            {"text": "输入法", "pinyin": "shu'ru'fa", "score": 9.0, "consumed_syllables": 3},
            {"text": "输入", "pinyin": "shu'ru", "score": 7.0, "consumed_syllables": 2},
        ],
        max_results=6,
    )
    top = [c["text"] for c in r["candidates"]]
    print("[context=IME, pinyin=shurufa]:", top, f"({r['latency_ms']}ms)")
    assert top[0] == "输入法"

    # Now test KV cache hit on incremental append in the SAME task!
    r2 = predictor.predict_pinyin(
        task_id="task_ime",
        context="我正在用本地大模型开发一个中文拼音输入法，支持小鹤",
        scheme="xiaohe",
        raw_input="ulpb",
        segmentations=[["shuang", "pin"]],
        is_complete_flags=[[True, True]],
        base_candidates=[
            {"text": "双拼", "pinyin": "shuang'pin", "score": 9.0, "consumed_syllables": 2},
            {"text": "双频", "pinyin": "shuang'pin", "score": 8.0, "consumed_syllables": 2},
        ],
        max_results=6,
    )
    top2 = [c["text"] for c in r2["candidates"]]
    print("[context=IME+xiaohe, ulpb=shuangpin]:", top2, f"({r2['latency_ms']}ms, hit={r2['kv_cache_hit']})")
    assert r2["kv_cache_hit"] is True
    assert top2[0] == "双拼"
    assert r2["latency_ms"] < 250.0


def test_task_isolation_and_clear(predictor: MLXPinyinPredictor) -> None:
    predictor.warm_context("temp_task", "这是一段测试文本")
    assert "temp_task" in predictor._slots
    predictor.clear_task("temp_task")
    assert "temp_task" not in predictor._slots


def test_memory_and_lru_cache_limits(predictor: MLXPinyinPredictor) -> None:
    # Fill more tasks than max_task_slots (3) and verify strict LRU eviction + bounded Metal cache
    for i in range(6):
        predictor.warm_context(f"lru_task_{i}", f"第{i}个应用的上下文内容，测试缓存淘汰策略。")
    assert predictor.active_kv_slots <= predictor.max_task_slots

    # Explicit trim should drop all slots when requested and flush MLX Metal cache close to 0
    stats = predictor.trim_memory(evict_all_slots=True)
    print("\n[memory after trim_memory]:", stats)
    assert stats["kv_cache_slots"] == 0
    assert stats["cache_mem_mb"] <= predictor.cache_limit_mb
    assert stats["active_mem_mb"] < 500.0


def test_bilingual_english_inference_and_context_disambiguation(predictor: MLXPinyinPredictor) -> None:
    assert predictor.pinyin_index.english_size > 10000

    # 1. Chinese vs English disambiguation for ambiguous lowercase `cache` (Cache vs 擦车)
    r_cache = predictor.predict_pinyin(
        task_id="task_en_cache",
        context="请帮我优化一下系统的内存和",
        scheme="full",
        raw_input="cache",
        segmentations=[["ca", "che"]],
        is_complete_flags=[[True, True]],
        base_candidates=[
            {"text": "擦车", "pinyin": "ca'che", "score": 8.0, "consumed_syllables": 2},
            {"text": "Cache", "pinyin": "cache", "score": 8.2, "consumed_syllables": 2, "annotation": "EN"},
        ],
        max_results=6,
        english_mode=False,
        prefer_english=False,
    )
    top_cache = [c["text"] for c in r_cache["candidates"]]
    print("\n[mixed context=内存和, raw=cache]:", top_cache, f"({r_cache['latency_ms']}ms)")
    assert top_cache[0].lower() == "cache", f"Expected Cache/cache #1, got {top_cache}"

    # 2. Uppercase English prefix completion (`Swi` -> `Swift`)
    r_swift = predictor.predict_pinyin(
        task_id="task_en_swift",
        context="我在 macOS 上开发原生输入法，使用",
        scheme="full",
        raw_input="Swi",
        segmentations=[],
        is_complete_flags=[],
        base_candidates=[
            {"text": "Swift", "pinyin": "swift", "score": 9.5, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "SwiftUI", "pinyin": "swiftui", "score": 9.0, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "Switch", "pinyin": "switch", "score": 8.5, "consumed_syllables": 1, "annotation": "EN"},
        ],
        max_results=6,
        english_mode=True,
        prefer_english=True,
    )
    top_swift = [c["text"] for c in r_swift["candidates"]]
    print("[english_mode context=macOS, raw=Swi]:", top_swift, f"({r_swift['latency_ms']}ms)")
    assert any(t.lower().startswith("swift") for t in top_swift[:2])

    # 3. Task-context identifier completion (`lldb-rpc-server` -> typing `lld`)
    r_ident = predictor.predict_pinyin(
        task_id="task_en_ident",
        context="我发现 lldb-rpc-server 的内存占用很大，请帮我排查",
        scheme="xiaohe",
        raw_input="lld",
        segmentations=[],
        is_complete_flags=[],
        base_candidates=[],
        max_results=6,
        english_mode=False,
        prefer_english=True,
    )
    top_ident = [c["text"] for c in r_ident["candidates"]]
    print("[task identifier context=lldb-rpc-server, raw=lld]:", top_ident, f"({r_ident['latency_ms']}ms)")
    assert top_ident[0] == "lldb-rpc-server"

    # 4. Bilingual next-input recommendation after tech context
    r_next = predictor.predict_next(
        task_id="task_en_push",
        context="请帮我把本地修改后的代码 push 到",
        max_results=6,
    )
    preds = [p["text"] for p in r_next["predictions"]]
    print("[bilingual next after 'push 到']:", preds, f"({r_next['latency_ms']}ms)")
    assert len(preds) > 0

    # 5. Obscure long English words (`Codeclination`, `Codelight`) must NEVER outrank common shorter words (`Codes`, `Coder`, `Codebase`)!
    r_code = predictor.predict_pinyin(
        task_id="task_en_code_rank",
        context="帮我看一下这个 Code 的问题",
        scheme="xiaohe",
        raw_input="Code",
        segmentations=[],
        is_complete_flags=[],
        base_candidates=[
            {"text": "Code", "pinyin": "code", "score": 13.0, "consumed_syllables": 1, "annotation": "任务词"},
            {"text": "Codes", "pinyin": "codes", "score": 10.1, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "Coder", "pinyin": "coder", "score": 10.0, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "Codebase", "pinyin": "codebase", "score": 10.0, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "Codeclination", "pinyin": "codeclination", "score": 8.4, "consumed_syllables": 1, "annotation": "EN"},
            {"text": "Codelight", "pinyin": "codelight", "score": 8.4, "consumed_syllables": 1, "annotation": "EN"},
        ],
        max_results=8,
        english_mode=True,
        prefer_english=True,
    )
    top_code = [c["text"] for c in r_code["candidates"]]
    print("[english_mode raw=Code anti-long-obscure]:", top_code, f"({r_code['latency_ms']}ms)")
    assert top_code[0] == "Code"
    idx_codes = top_code.index("Codes")
    idx_coder = top_code.index("Coder")
    idx_codeclination = top_code.index("Codeclination")
    assert idx_codes < idx_codeclination and idx_coder < idx_codeclination, (
        f"Common words Codes/Coder must outrank obscure Codeclination: {top_code}"
    )

    # 6. Task-context English word (`DES`) MUST NEVER hijack common Chinese `de` -> `的`,
    #    even when `DES` appeared in context! Meanwhile `De` (english_mode) or `des` still picks `DES` #1!
    r_de_vs_des = predictor.predict_pinyin(
        task_id="task_en_des_guard",
        context="我们使用 DES 加密算法来处理这个核心",
        scheme="xiaohe",
        raw_input="de",
        segmentations=[["de"]],
        is_complete_flags=[[True]],
        base_candidates=[
            {"text": "的", "pinyin": "de", "score": 11.98, "consumed_syllables": 1},
            {"text": "地", "pinyin": "de", "score": 11.45, "consumed_syllables": 1},
            {"text": "得", "pinyin": "de", "score": 11.38, "consumed_syllables": 1},
            {"text": "DES", "pinyin": "des", "score": 8.2, "consumed_syllables": 1, "annotation": "任务词"},
        ],
        max_results=6,
        english_mode=False,
        prefer_english=False,
    )
    top_de = [c["text"] for c in r_de_vs_des["candidates"]]
    print("[task_word DES vs Chinese de]:", top_de, f"({r_de_vs_des['latency_ms']}ms)")
    assert top_de[0] == "的", f"Expected 的 #1 over task word DES when typing lowercase de, got {top_de}"

    # 6b. Function-word anchors (的/得/地 with base_score >= 11) must stay on page 1 even when
    #     LLM next-token scores prefer content words after ordinary adjective contexts.
    r_de_anchor = predictor.predict_pinyin(
        task_id="task_de_anchor",
        context="我们需要一个更好",
        scheme="xiaohe",
        raw_input="de",
        segmentations=[["de"]],
        is_complete_flags=[[True]],
        base_candidates=[
            {"text": "的", "pinyin": "de", "score": 12.44, "consumed_syllables": 1, "annotation": "常用"},
            {"text": "得", "pinyin": "de", "score": 12.18, "consumed_syllables": 1, "annotation": "常用"},
            {"text": "地", "pinyin": "de", "score": 12.03, "consumed_syllables": 1, "annotation": "常用"},
            {"text": "德", "pinyin": "de", "score": 10.30, "consumed_syllables": 1},
            {"text": "锝", "pinyin": "de", "score": 9.20, "consumed_syllables": 1},
            {"text": "底", "pinyin": "de", "score": 7.32, "consumed_syllables": 1},
            {"text": "登", "pinyin": "de", "score": 7.04, "consumed_syllables": 1},
        ],
        max_results=8,
        english_mode=False,
        prefer_english=False,
    )
    top_anchor = [c["text"] for c in r_de_anchor["candidates"]]
    print("[function-word anchor de after 更好]:", top_anchor, f"({r_de_anchor['latency_ms']}ms)")
    assert top_anchor[0] == "的", f"Expected 的 pinned #1 after 更好, got {top_anchor}"
    assert set(top_anchor[:3]) == {"的", "得", "地"}, f"Expected 的/得/地 pinned in top 3, got {top_anchor[:3]}"

    r_des_upper = predictor.predict_pinyin(
        task_id="task_en_des_guard",
        context="我们使用 DES 加密算法来处理这个核心",
        scheme="xiaohe",
        raw_input="De",
        segmentations=[],
        is_complete_flags=[],
        base_candidates=[
            {"text": "DES", "pinyin": "des", "score": 10.2, "consumed_syllables": 1, "annotation": "任务词"},
            {"text": "Debug", "pinyin": "debug", "score": 10.1, "consumed_syllables": 1, "annotation": "EN"},
        ],
        max_results=6,
        english_mode=True,
        prefer_english=True,
    )
    top_des_upper = [c["text"] for c in r_des_upper["candidates"]]
    print("[english_mode De with DES in context]:", top_des_upper)
    assert top_des_upper[0] == "DES", f"Expected DES #1 when explicitly typing uppercase De, got {top_des_upper}"


def test_english_continuous_next_word_prediction_with_trailing_space(predictor: MLXPinyinPredictor) -> None:
    # 1. Trailing space after "I want " must NOT break BPE 'Ġ'-token prediction; should recommend "to" in lowercase!
    r1 = predictor.predict_next(
        task_id="task_en_chain",
        context="I want ",
        max_results=6,
        english_mode=True,
    )
    preds1 = [p["text"] for p in r1["predictions"]]
    print("\n[english next after 'I want ']:", preds1, f"({r1['latency_ms']}ms)")
    assert len(preds1) >= 3, f"Expected English next-word predictions after 'I want ', got {preds1}"
    assert "to" in preds1[:3], f"Expected natural connector 'to' in top-3 after 'I want ', got {preds1}"
    assert all(p == p.lower() or p == "I" for p in preds1[:3]), f"Mid-sentence English recs should stay lowercase: {preds1}"

    # 2. Chaining the next word ("I want to ") must hit incremental KV cache and keep recommending naturally!
    r2 = predictor.predict_next(
        task_id="task_en_chain",
        context="I want to ",
        max_results=6,
        english_mode=True,
    )
    preds2 = [p["text"] for p in r2["predictions"]]
    print("[english next after 'I want to ']:", preds2, f"({r2['latency_ms']}ms, hit={r2['kv_cache_hit']})")
    assert r2["kv_cache_hit"] is True
    assert len(preds2) >= 3

    # 3. Default ordinary next-word recommendations to lowercase while preserving always-capitalized proper nouns (`I`, `Friday`, etc.)
    from predictor import ALWAYS_CAPITALIZED_ENGLISH
    r3 = predictor.predict_next(
        task_id="task_en_chain_cap",
        context="It works well. ",
        max_results=6,
        english_mode=True,
    )
    preds3 = [p["text"] for p in r3["predictions"]]
    print("[english next after 'It works well. ']:", preds3)
    assert len(preds3) >= 2
    assert all(
        p == p.lower() or p == ALWAYS_CAPITALIZED_ENGLISH.get(p.lower())
        for p in preds3
    ), f"Expected lowercase (or always-capitalized proper noun) English recs by default, got {preds3}"

    # 3b. Always-capitalized proper noun next-word recommendation (e.g. Friday / Monday after "See you on ")
    r_day = predictor.predict_next(
        task_id="task_en_day",
        context="See you on ",
        max_results=6,
        english_mode=True,
    )
    day_preds = [p["text"] for p in r_day["predictions"]]
    print("[english next after 'See you on ']:", day_preds)
    for dp in day_preds:
        if dp.lower() in ALWAYS_CAPITALIZED_ENGLISH:
            assert dp == ALWAYS_CAPITALIZED_ENGLISH[dp.lower()], f"Expected canonical capitalization for {dp}"

    # 4. Exact complete typed word (`be`) MUST stay #1 ahead of longer prefix completions (`before`, `because`)!
    r_be = predictor.predict_pinyin(
        task_id="task_en_be",
        context="I want to ",
        scheme="xiaohe",
        raw_input="be",
        segmentations=[],
        is_complete_flags=[],
        base_candidates=[
            {"text": "be", "pinyin": "be", "score": 12.0, "consumed_syllables": 1},
            {"text": "before", "pinyin": "before", "score": 9.5, "consumed_syllables": 1},
            {"text": "because", "pinyin": "because", "score": 9.4, "consumed_syllables": 1},
            {"text": "best", "pinyin": "best", "score": 9.8, "consumed_syllables": 1},
        ],
        max_results=6,
        english_mode=True,
        prefer_english=True,
    )
    be_cands = [c["text"] for c in r_be["candidates"]]
    print("[english_mode raw='be']:", be_cands)
    assert be_cands[0] == "be", f"Expected exact complete word 'be' at #1, got {be_cands}"
