#!/usr/bin/env python3
"""Build a production-grade offline Chinese + English SQLite lexicon (`data/lexicon.sqlite`).

Sources (100% local/open-source, baked offline into SQLite at build time):
1. `rime-ice` (雾凇拼音) open-source Chinese dictionaries in `data/rime_ice/`
   (`base.dict.yaml`, `ext.dict.yaml`, `others.dict.yaml`: ~880k modern phrases, idioms & colloquial words).
2. `jieba` full built-in Chinese word frequency corpus (~337k multi-char CJK words, no 120k truncation).
3. `pypinyin` phrase dictionary (`phrases_dict`, ~47k proofread phrases/idioms) + single-character heteronyms.
4. Curated modern Chinese computing / AI / daily vocabulary boost list.
5. Offline English vocabulary combining `wordfreq` modern English corpus (~100k words with calibrated
   Zipf frequencies), Qwen2.5's local BPE vocabulary (`vocab.json`), macOS `/usr/share/dict/words`
   validity filtering, and curated software engineering / AI / macOS terminology.

Once generated, `data/lexicon.sqlite` is 100% self-contained and offline.
"""

from __future__ import annotations

import json
import math
import re
import sqlite3
import sys
import time
import unicodedata
from pathlib import Path
from typing import Dict, List, Set, Tuple

import jieba
from pypinyin import Style, lazy_pinyin, phrases_dict as pypinyin_phrases_mod, pinyin as pypinyin_full

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "llm_engine"))
from pinyin_index import normalize_syllable  # noqa: E402

CJK_RE = re.compile(r"^[\u4e00-\u9fff]+$")
ASCII_WORD_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.\-+']*$")


# High-frequency modern & everyday Chinese terms
MODERN_BOOST_WORDS: List[Tuple[str, str, int]] = [
    ("你好", "ni'hao", 950000),
    ("我们", "wo'men", 960000),
    ("你们", "ni'men", 820000),
    ("他们", "ta'men", 880000),
    ("今天", "jin'tian", 920000),
    ("明天", "ming'tian", 850000),
    ("昨天", "zuo'tian", 780000),
    ("现在", "xian'zai", 910000),
    ("现实", "xian'shi", 820000),
    ("现实生活", "xian'shi'sheng'huo", 880000),
    ("实际生活", "shi'ji'sheng'huo", 760000),
    ("日常生活", "ri'chang'sheng'huo", 800000),
    ("可以", "ke'yi", 930000),
    ("什么", "shen'me", 920000),
    ("怎么", "zen'me", 880000),
    ("为什么", "wei'shen'me", 860000),
    ("输入法", "shu'ru'fa", 850000),
    ("拼音输入法", "pin'yin'shu'ru'fa", 760000),
    ("中文输入法", "zhong'wen'shu'ru'fa", 760000),
    ("搜狗", "sou'gou", 780000),
    ("搜狗输入法", "sou'gou'shu'ru'fa", 740000),
    ("全拼", "quan'pin", 790000),
    ("双拼", "shuang'pin", 810000),
    ("小鹤", "xiao'he", 780000),
    ("小鹤双拼", "xiao'he'shuang'pin", 880000),
    ("自然码", "zi'ran'ma", 650000),
    ("大模型", "da'mo'xing", 860000),
    ("语言模型", "yu'yan'mo'xing", 750000),
    ("本地模型", "ben'di'mo'xing", 740000),
    ("本地部署", "ben'di'bu'shu", 740000),
    ("人工智能", "ren'gong'zhi'neng", 830000),
    ("机器学习", "ji'qi'xue'xi", 760000),
    ("深度学习", "shen'du'xue'xi", 750000),
    ("上下文", "shang'xia'wen", 840000),
    ("提示词", "ti'shi'ci", 740000),
    ("智能体", "zhi'neng'ti", 740000),
    ("代码补全", "dai'ma'bu'quan", 720000),
    ("候选词", "hou'xuan'ci", 740000),
    ("快捷键", "kuai'jie'jian", 740000),
    ("不联网", "bu'lian'wang", 710000),
    ("离线", "li'xian", 760000),
    ("离线运行", "li'xian'yun'xing", 700000),
    ("预测", "yu'ce", 800000),
    ("联想", "lian'xiang", 760000),
    ("续写", "xu'xie", 730000),
    ("微调", "wei'tiao", 720000),
    ("推理", "tui'li", 760000),
    ("延迟", "yan'chi", 740000),
    ("低延迟", "di'yan'chi", 710000),
    ("性能优化", "xing'neng'you'hua", 730000),
    ("产品评审", "chan'pin'ping'shen", 740000),
    ("评审会", "ping'shen'hui", 730000),
    ("需求评审", "xu'qiu'ping'shen", 720000),
    ("技术方案", "ji'shu'fang'an", 740000),
    ("架构设计", "jia'gou'she'ji", 730000),
    ("项目管理", "xiang'mu'guan'li", 720000),
    ("周报", "zhou'bao", 730000),
    ("日报", "ri'bao", 700000),
    ("会议纪要", "hui'yi'ji'yao", 730000),
    ("日程", "ri'cheng", 720000),
    ("飞书", "fei'shu", 760000),
    ("微信", "wei'xin", 850000),
    ("支付宝", "zhi'fu'bao", 800000),
    ("字节跳动", "zi'jie'tiao'dong", 760000),
    ("苹果", "ping'guo", 820000),
    ("电脑", "dian'nao", 830000),
    ("手机", "shou'ji", 860000),
    ("键盘", "jian'pan", 790000),
    ("程序员", "cheng'xu'yuan", 790000),
    ("工程师", "gong'cheng'shi", 790000),
    ("算法", "suan'fa", 800000),
    ("数据库", "shu'ju'ku", 780000),
    ("向量数据库", "xiang'liang'shu'ju'ku", 700000),
    ("知识库", "zhi'shi'ku", 740000),
    ("工作流", "gong'zuo'liu", 740000),
    ("客户端", "ke'hu'duan", 750000),
    ("服务端", "fu'wu'duan", 750000),
    ("前端", "qian'duan", 780000),
    ("后端", "hou'duan", 780000),
    ("全栈", "quan'zhan", 730000),
    ("开源", "kai'yuan", 780000),
    ("版本", "ban'ben", 810000),
    ("新版本", "xin'ban'ben", 750000),
    ("上线", "shang'xian", 790000),
    ("发布", "fa'bu", 810000),
    ("测试", "ce'shi", 820000),
    ("单元测试", "dan'yuan'ce'shi", 720000),
    ("集成测试", "ji'cheng'ce'shi", 710000),
    ("调试", "tiao'shi", 770000),
    ("排查", "pai'cha", 750000),
    ("修复", "xiu'fu", 780000),
    ("提交", "ti'jiao", 790000),
    ("合并", "he'bing", 760000),
    ("分支", "fen'zhi", 750000),
    ("仓库", "cang'ku", 760000),
    ("接口", "jie'kou", 790000),
    ("文档", "wen'dang", 810000),
    ("谢谢", "xie'xie", 880000),
    ("好的", "hao'de", 900000),
    ("没问题", "mei'wen'ti", 850000),
    ("收到", "shou'dao", 860000),
    ("辛苦了", "xin'ku'le", 810000),
    ("不好意思", "bu'hao'yi'si", 800000),
    ("没关系", "mei'guan'xi", 800000),
    ("再见", "zai'jian", 780000),
    ("加油", "jia'you", 800000),
    ("一起", "yi'qi", 860000),
    ("一下", "yi'xia", 890000),
    ("这个", "zhe'ge", 930000),
    ("那个", "na'ge", 890000),
    ("这样", "zhe'yang", 890000),
    ("那样", "na'yang", 820000),
    ("因为", "yin'wei", 900000),
    ("所以", "suo'yi", 900000),
    ("但是", "dan'shi", 910000),
    ("如果", "ru'guo", 910000),
    ("虽然", "sui'ran", 850000),
    ("然后", "ran'hou", 880000),
    ("或者", "huo'zhe", 870000),
    ("以及", "yi'ji", 860000),
    ("关于", "guan'yu", 850000),
    ("通过", "tong'guo", 870000),
    ("使用", "shi'yong", 880000),
    ("支持", "zhi'chi", 860000),
    ("需要", "xu'yao", 890000),
    ("希望", "xi'wang", 860000),
    ("觉得", "jue'de", 870000),
    ("知道", "zhi'dao", 890000),
    ("问题", "wen'ti", 900000),
    ("方案", "fang'an", 840000),
    ("西安", "xi'an", 790000),
    ("长安", "chang'an", 740000),
    ("安静", "an'jing", 770000),
    ("绿色", "lv'se", 760000),
    ("省略", "sheng'lve", 730000),
    ("女人", "nv'ren", 780000),
]

# High-frequency canonical English & software engineering / AI / macOS terms
CURATED_ENGLISH_WORDS: List[Tuple[str, int]] = [
    # Platforms & Apple ecosystem
    ("macOS", 420000), ("MacBook", 400000), ("iOS", 410000), ("iPad", 360000),
    ("iPhone", 390000), ("Apple", 390000), ("Xcode", 380000), ("Swift", 410000),
    ("SwiftUI", 395000), ("AppKit", 360000), ("IMKit", 350000), ("Metal", 370000),
    ("Safari", 340000), ("Finder", 340000), ("Spotlight", 330000), ("Homebrew", 350000),
    # AI & ML
    ("AI", 460000), ("LLM", 450000), ("MLX", 410000), ("Qwen", 400000),
    ("OpenAI", 390000), ("ChatGPT", 395000), ("Claude", 390000), ("Gemini", 385000),
    ("DeepSeek", 380000), ("Cursor", 410000), ("Agent", 395000), ("Prompt", 390000),
    ("Token", 390000), ("KVCache", 360000), ("Transformer", 360000), ("RAG", 360000),
    ("Embedding", 350000), ("Fine-tune", 340000), ("Inference", 350000), ("Benchmark", 350000),
    ("PyTorch", 380000), ("TensorFlow", 340000), ("HuggingFace", 360000), ("GGUF", 350000),
    ("Ollama", 365000), ("MCP", 370000), ("LoRA", 350000),
    # Programming languages & frameworks
    ("Python", 440000), ("JavaScript", 390000), ("TypeScript", 395000), ("Java", 390000),
    ("Golang", 370000), ("Rust", 385000), ("C++", 380000), ("HTML", 375000),
    ("CSS", 375000), ("SQL", 390000), ("SQLite", 385000), ("MySQL", 380000),
    ("PostgreSQL", 370000), ("Redis", 385000), ("MongoDB", 355000), ("Kafka", 360000),
    ("React", 390000), ("Vue", 375000), ("Next.js", 360000), ("Node.js", 370000),
    ("FastAPI", 365000), ("Django", 350000), ("Flask", 350000), ("Spring", 360000),
    ("GraphQL", 350000), ("gRPC", 365000), ("WebSocket", 360000),
    # DevOps, Git, Tools & Systems
    ("Git", 420000), ("GitHub", 425000), ("GitLab", 370000), ("Docker", 415000),
    ("Kubernetes", 385000), ("K8s", 380000), ("Linux", 405000), ("Ubuntu", 365000),
    ("Nginx", 365000), ("AWS", 380000), ("GCP", 355000), ("Cloud", 375000),
    ("VSCode", 390000), ("Vim", 360000), ("Neovim", 350000), ("Terminal", 370000),
    ("Shell", 370000), ("Bash", 365000), ("Zsh", 360000), ("SSH", 385000),
    ("HTTP", 395000), ("HTTPS", 390000), ("API", 435000), ("SDK", 400000),
    ("CLI", 390000), ("JSON", 405000), ("YAML", 375000), ("XML", 365000),
    ("Markdown", 385000), ("README", 395000), ("URL", 400000), ("URI", 340000),
    ("DNS", 370000), ("TCP", 375000), ("UDP", 365000), ("IPC", 360000),
    ("Socket", 375000), ("UUID", 365000), ("JWT", 365000), ("OAuth", 365000),
    ("SSL", 360000), ("TLS", 360000), ("CORS", 355000), ("CDN", 365000),
    ("RPC", 375000), ("LLDB", 365000), ("PID", 365000), ("CPU", 415000),
    ("GPU", 415000), ("RAM", 395000), ("SSD", 380000), ("Memory", 395000),
    ("Cache", 410000), ("Buffer", 365000), ("Thread", 375000), ("Async", 380000),
    ("Await", 370000), ("Lock", 365000), ("Queue", 370000), ("Stack", 370000),
    ("Heap", 355000), ("GC", 365000), ("OOM", 385000), ("QPS", 380000),
    ("TPS", 360000), ("SLA", 365000), ("SLO", 360000), ("Latency", 375000),
    ("Throughput", 350000), ("Timeout", 375000), ("Retry", 365000), ("Fallback", 365000),
    # Everyday engineering workflow & acronyms
    ("PR", 410000), ("MR", 380000), ("CR", 375000), ("CI", 385000), ("CD", 375000),
    ("CI/CD", 370000), ("PRD", 390000), ("RFC", 370000), ("OKR", 395000), ("KPI", 390000),
    ("ROI", 370000), ("MVP", 380000), ("POC", 370000), ("UI", 410000), ("UX", 395000),
    ("PM", 395000), ("QA", 390000), ("RD", 385000), ("FE", 375000), ("BE", 375000),
    ("SRE", 375000), ("DevOps", 375000), ("SaaS", 375000), ("B2B", 360000), ("B2C", 360000),
    ("TODO", 395000), ("FIXME", 365000), ("FYI", 375000), ("ASAP", 380000), ("TBD", 370000),
    ("OK", 430000), ("PDF", 395000), ("PNG", 385000), ("JPG", 380000), ("SVG", 375000),
    ("PPT", 395000), ("Excel", 390000), ("Word", 380000), ("Notion", 385000),
    ("Figma", 385000), ("Slack", 380000), ("Lark", 395000), ("Feishu", 390000),
    ("WeChat", 395000), ("Zoom", 375000), ("Google", 410000), ("Chrome", 400000),
    ("Obsidian", 375000), ("Jira", 375000), ("Linear", 370000), ("Datadog", 370000),
    ("Sentry", 365000), ("Grafana", 365000), ("Prometheus", 360000),
    # High-frequency daily/dev lowercase words
    ("debug", 410000), ("review", 410000), ("commit", 405000), ("push", 400000),
    ("pull", 395000), ("merge", 400000), ("branch", 395000), ("rebase", 375000),
    ("cherry-pick", 350000), ("deploy", 400000), ("release", 395000), ("build", 405000),
    ("test", 415000), ("pytest", 370000), ("bug", 420000), ("fix", 410000),
    ("hotfix", 375000), ("patch", 375000), ("log", 400000), ("error", 405000),
    ("warning", 385000), ("crash", 390000), ("config", 405000), ("setup", 390000),
    ("install", 395000), ("update", 400000), ("upgrade", 385000), ("delete", 390000),
    ("remove", 385000), ("create", 395000), ("check", 400000), ("sync", 395000),
    ("demo", 405000), ("mock", 385000), ("diff", 390000), ("code", 415000),
    ("codes", 392000), ("coder", 388000), ("coding", 395000), ("coded", 368000),
    ("codebase", 385000), ("codec", 372000), ("codecs", 350000), ("codegen", 365000),
    ("codespace", 355000), ("Codable", 360000),
    ("frontend", 390000), ("backend", 390000), ("fullstack", 365000),
    ("monorepo", 365000), ("worktree", 360000), ("webhook", 370000), ("hashmap", 360000),
    ("middleware", 370000), ("endpoint", 380000), ("payload", 375000), ("callback", 380000),
    ("debounce", 360000), ("tokenizer", 365000), ("checkpoint", 370000), ("profiler", 360000),
    ("linter", 360000), ("formatter", 355000), ("localhost", 380000), ("hostname", 365000),
    ("namespace", 370000), ("metadata", 380000), ("migration", 370000), ("rollback", 375000),
    ("snapshot", 380000), ("artifact", 365000), ("changelog", 365000), ("roadmap", 375000),
    ("milestone", 370000), ("standup", 360000), ("oncall", 365000), ("incident", 370000),
    ("telemetry", 360000), ("metrics", 385000), ("dashboard", 385000), ("sidebar", 375000),
    ("tooltip", 365000), ("dropdown", 370000), ("modal", 375000), ("popover", 360000),
    ("checkbox", 365000), ("textarea", 360000), ("viewport", 365000), ("stylesheet", 355000),
    ("animation", 375000), ("gradient", 365000), ("opacity", 370000), ("backdrop", 365000),
    ("file", 405000), ("path", 390000), ("data", 415000), ("model", 410000),
    ("server", 410000), ("client", 400000), ("service", 395000), ("system", 395000),
    ("script", 390000), ("plugin", 385000), ("package", 390000), ("module", 385000),
    ("import", 390000), ("export", 385000), ("return", 395000), ("class", 395000),
    ("struct", 385000), ("enum", 380000), ("func", 380000), ("function", 395000),
    ("method", 385000), ("interface", 385000), ("protocol", 380000), ("schema", 385000),
    ("table", 390000), ("index", 395000), ("query", 395000), ("search", 395000),
    ("filter", 385000), ("sort", 385000), ("map", 390000), ("list", 395000),
    ("array", 385000), ("dict", 380000), ("string", 390000), ("input", 395000),
    ("output", 395000), ("request", 395000), ("response", 395000), ("status", 390000),
    ("header", 380000), ("body", 380000), ("cookie", 375000), ("session", 385000),
    ("proxy", 385000), ("port", 385000), ("host", 385000), ("domain", 385000),
    ("local", 395000), ("remote", 385000), ("online", 395000), ("offline", 400000),
    ("hello", 410000), ("world", 405000), ("thanks", 405000), ("thank", 395000),
    ("please", 395000), ("sorry", 395000), ("welcome", 390000), ("morning", 385000),
    ("meeting", 400000), ("schedule", 385000), ("project", 400000), ("product", 395000),
    ("design", 395000), ("feature", 395000), ("issue", 400000), ("ticket", 385000),
    ("comment", 390000), ("document", 385000), ("doc", 395000), ("docs", 395000),
    ("email", 400000), ("mail", 390000), ("message", 390000), ("chat", 395000),
    ("team", 395000), ("user", 405000), ("admin", 385000), ("login", 395000),
    ("logout", 375000), ("auth", 390000), ("password", 390000), ("profile", 385000),
    ("setting", 390000), ("settings", 395000), ("theme", 390000), ("dark", 390000),
    ("light", 390000), ("window", 395000), ("panel", 385000), ("button", 390000),
    ("icon", 395000), ("font", 385000), ("color", 390000), ("layout", 390000),
    ("version", 400000), ("detail", 385000), ("summary", 390000), ("report", 390000),
    ("analysis", 385000), ("plan", 395000), ("goal", 385000), ("task", 395000),
    ("pipeline", 385000), ("workflow", 390000), ("script", 390000), ("tool", 395000),
    ("performance", 395000), ("optimize", 385000), ("refactor", 385000),
    ("architecture", 380000), ("component", 385000), ("framework", 385000),
    ("library", 385000), ("runtime", 385000), ("compiler", 380000), ("binary", 380000),
    ("sandbox", 385000), ("network", 390000), ("storage", 385000), ("database", 395000),
    ("cluster", 380000), ("container", 385000), ("image", 395000), ("video", 395000),
    ("audio", 385000), ("voice", 385000), ("text", 400000), ("context", 400000),
    ("english", 395000), ("chinese", 395000), ("pinyin", 400000), ("smart", 395000),
    ("keyboard", 395000), ("shortcut", 385000), ("hotkey", 380000), ("cursor", 400000),
    ("focus", 385000), ("hover", 380000), ("click", 395000), ("scroll", 385000),
    ("drag", 385000), ("drop", 385000), ("copy", 395000), ("paste", 395000),
    ("undo", 385000), ("redo", 380000), ("save", 395000), ("open", 395000),
    ("close", 395000), ("start", 400000), ("stop", 395000), ("restart", 395000),
    ("run", 400000), ("exec", 380000), ("eval", 380000), ("print", 390000),
    ("name", 395000), ("time", 400000), ("date", 395000), ("size", 395000),
    ("count", 390000), ("limit", 390000), ("max", 395000), ("min", 390000),
    ("true", 395000), ("false", 395000), ("null", 390000), ("none", 390000),
    ("default", 395000), ("custom", 390000), ("auto", 395000), ("manual", 385000),
    ("enable", 390000), ("disable", 390000), ("toggle", 385000), ("switch", 390000),
    ("check", 395000), ("verify", 385000), ("pass", 390000), ("fail", 390000),
    ("done", 395000), ("ready", 390000), ("wait", 390000), ("next", 395000),
    ("prev", 380000), ("back", 395000), ("home", 395000), ("page", 395000),
    ("view", 395000), ("show", 395000), ("hide", 395000), ("clear", 395000),
    ("reset", 390000), ("refresh", 390000), ("reload", 390000), ("download", 395000),
    ("upload", 395000), ("share", 395000), ("link", 395000), ("note", 395000),
    ("notes", 395000), ("idea", 390000), ("help", 395000), ("info", 395000),
    ("about", 390000), ("more", 390000), ("less", 385000), ("fast", 395000),
    ("slow", 390000), ("good", 395000), ("nice", 395000), ("great", 395000),
    ("cool", 395000), ("best", 395000), ("new", 395000), ("old", 390000),
    ("high", 390000), ("low", 390000), ("top", 395000), ("bottom", 390000),
    ("left", 390000), ("right", 390000), ("center", 390000), ("full", 395000),
]


def _is_english_inflection(low: str, sys_dict: Set[str]) -> bool:
    """Recognize regular modern English inflections (codes/coding/coded/helpers/running)
    whose base lemma is in `/usr/share/dict/words`, while rejecting BPE half-word fragments."""
    if len(low) < 4:
        return False
    if low.endswith("ies") and len(low) > 4 and (low[:-3] + "y") in sys_dict:
        return True
    if low.endswith("es") and len(low) > 4 and low[:-2] in sys_dict:
        return True
    if low.endswith("s") and not low.endswith("ss") and low[:-1] in sys_dict:
        return True
    if low.endswith("ied") and len(low) > 4 and (low[:-3] + "y") in sys_dict:
        return True
    if low.endswith("ed") and len(low) > 4:
        stem = low[:-2]
        if stem in sys_dict or (stem + "e") in sys_dict:
            return True
        if len(stem) >= 3 and stem[-1] == stem[-2] and stem[:-1] in sys_dict:
            return True
    if low.endswith("ing") and len(low) > 5:
        stem = low[:-3]
        if stem in sys_dict or (stem + "e") in sys_dict:
            return True
        if len(stem) >= 3 and stem[-1] == stem[-2] and stem[:-1] in sys_dict:
            return True
    for suf in ("ers", "er", "est", "ly", "ness", "ment", "able", "ible", "ful", "less", "ize", "ise", "izing", "ized"):
        if low.endswith(suf) and len(low) > len(suf) + 2:
            stem = low[:-len(suf)]
            if stem in sys_dict or (stem + "e") in sys_dict:
                return True
            if stem.endswith("i") and (stem[:-1] + "y") in sys_dict:
                return True
            if len(stem) >= 3 and stem[-1] == stem[-2] and stem[:-1] in sys_dict:
                return True
    return False


def collect_english_words(root_dir: Path) -> Dict[str, Tuple[str, int]]:
    """Build a comprehensive modern offline English frequency dictionary (~100k words) combining:
    1. `wordfreq` modern English corpus (Wikipedia, Books, News, Subtitles, Web) filtered by
       `/usr/share/dict/words` (base lemmas + regular inflections) + high-frequency modern words/contractions.
    2. Qwen2.5's local BPE whole-word vocabulary (`vocab.json`).
    3. Curated software engineering / AI / macOS vocabulary.
    Covers medical/academic/long multi-token words (`rheumatic`, `rheumatoid`, `cardiovascular`,
    `ubiquitous`, `don't`, `i'm`) while rejecting archaic 1934 Webster fossils (`codeclination`, `codecree`)."""
    # lower_word -> (canonical_word, freq)
    en_map: Dict[str, Tuple[str, int]] = {}

    def add_en(word: str, freq: int, force_case: bool = False) -> None:
        if not (2 <= len(word) <= 28):
            return
        if not ASCII_WORD_RE.match(word):
            return
        low = word.lower()
        prev = en_map.get(low)
        if prev is None:
            en_map[low] = (word, freq)
        else:
            prev_word, prev_freq = prev
            best_word = word if force_case else (word if freq > prev_freq else prev_word)
            en_map[low] = (best_word, max(prev_freq, freq))

    # Load macOS built-in English lemma set strictly as a word-validity filter (never dumped raw!)
    sys_dict: Set[str] = set()
    dict_path = Path("/usr/share/dict/words")
    if dict_path.exists():
        for line in dict_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            w = line.strip()
            if 2 <= len(w) <= 24 and w.isalpha():
                sys_dict.add(w.lower())

    # 0. Modern English frequency corpus via `wordfreq` (captures multi-token medical/academic/everyday words
    #    such as `rheumatic`, `rheumatoid`, `rheumatism`, `cardiovascular`, `pneumothorax`, `ubiquitous`
    #    that Qwen2.5 BPE splits into subwords, while rejecting 0-frequency 1934 Webster fossils).
    try:
        import wordfreq  # type: ignore

        wf_added = 0
        for w in wordfreq.iter_wordlist("en", wordlist="large"):
            if not (2 <= len(w) <= 24) or not w.isascii():
                continue
            is_contraction = (
                "'" in w
                and w[0].isalpha()
                and w[-1].isalpha()
                and all(c.isalpha() or c == "'" for c in w)
            )
            if not (w.isalpha() or is_contraction):
                continue
            low = w.lower()
            z = wordfreq.zipf_frequency(low, "en")
            if z < 1.1:
                continue
            if is_contraction:
                if z < 3.2:
                    continue
            else:
                in_dict = (low in sys_dict) or _is_english_inflection(low, sys_dict) if sys_dict else True
                if not in_dict and z < 3.3:
                    continue
            # Smooth exponential calibration mapping Zipf [1.1 .. 7.5] -> freq [250 .. 320_000]
            # so every +1.0 Zipf gives a clean linear boost in log10(freq) ranking.
            norm = (min(max(z, 1.1), 7.5) - 1.1) / 6.4
            freq = int(round(250.0 * (1280.0 ** norm)))
            add_en(low, freq)
            wf_added += 1
        print(f"[lexicon] wordfreq modern English corpus loaded: {wf_added:,} words.")
    except ImportError:
        print("[lexicon] wordfreq not installed; falling back to Qwen2.5 BPE + curated English vocabulary.")

    # 1. Extract high-frequency modern whole English words from local Qwen2.5 BPE vocab.json
    # Lower BPE token ID = higher real-world 2024 corpus frequency!
    vocab_candidates = [
        root_dir / "models" / "Qwen2.5-0.5B-4bit" / "vocab.json",
        root_dir / "models" / "Qwen2.5-1.5B-4bit" / "vocab.json",
    ]
    vocab_file = next((p for p in vocab_candidates if p.exists()), None)
    if vocab_file is not None:
        vocab = json.loads(vocab_file.read_text(encoding="utf-8"))
        for tok, tid in vocab.items():
            # Whole words in Qwen2.5 BPE start with 'Ġ' (space)
            if not tok.startswith("Ġ"):
                continue
            w = tok[1:]
            if not (2 <= len(w) <= 20) or not w.isalpha() or not w.isascii():
                continue
            low = w.lower()
            in_base = (low in sys_dict) if sys_dict else (tid < 45000)
            in_infl = (not in_base) and bool(sys_dict) and _is_english_inflection(low, sys_dict)
            is_common_camel = (
                tid < 35000
                and len(w) >= 4
                and any(c.isupper() for c in w[1:])
                and any(c.islower() for c in w)
            )
            if in_base or in_infl or is_common_camel:
                # Map BPE rank to frequency [20_000 .. 320_000]
                freq = max(20000, 320000 - int(tid) * 2)
                # Prefer lowercase as canonical form for ordinary capitalized sentence-start words (e.g. "ĠThe")
                canonical = low if (w[0].isupper() and w[1:].islower() and (in_base or in_infl)) else w
                add_en(canonical, freq)

    # 2. Overlay curated tech / AI / macOS / workflow vocabulary with canonical casing & high frequency
    for word, freq in CURATED_ENGLISH_WORDS:
        add_en(word, freq, force_case=True)

    return en_map


# Real everyday modern Mandarin polyphones (prevents archaic classical readings like 也->yi, 它->yi, 听->yi, 提->shi
# from polluting top candidates while keeping genuine polyphones like 长=chang/zhang, 行=xing/hang, 乐=le/yue ranked cleanly!)
MODERN_POLYPHONES: Dict[str, Tuple[str, ...]] = {
    "长": ("chang", "zhang"), "行": ("xing", "hang"), "重": ("zhong", "chong"),
    "乐": ("le", "yue"), "地": ("di", "de"), "得": ("de", "dei"),
    "还": ("hai", "huan"), "觉": ("jue", "jiao"), "调": ("tiao", "diao"),
    "朝": ("chao", "zhao"), "着": ("zhe", "zhao", "zhuo"), "都": ("dou", "du"),
    "和": ("he", "huo"), "会": ("hui", "kuai"), "藏": ("cang", "zang"),
    "降": ("jiang", "xiang"), "弹": ("dan", "tan"), "传": ("chuan", "zhuan"),
    "率": ("lv", "shuai"), "参": ("can", "shen"), "差": ("cha", "chai"),
    "单": ("dan", "shan"), "度": ("du", "duo"), "给": ("gei", "ji"),
    "解": ("jie", "xie"), "劲": ("jin", "jing"), "卡": ("ka", "qia"),
    "落": ("luo", "la", "lao"), "露": ("lu", "lou"), "绿": ("lv", "lu"),
    "没": ("mei", "mo"), "模": ("mo", "mu"), "奇": ("qi", "ji"),
    "强": ("qiang", "jiang"), "省": ("sheng", "xing"), "盛": ("sheng", "cheng"),
    "似": ("si", "shi"), "宿": ("su", "xiu"), "提": ("ti", "di"),
    "系": ("xi", "ji"), "削": ("xue", "xiao"), "校": ("xiao", "jiao"),
    "血": ("xue", "xie"), "咽": ("yan", "ye"), "择": ("ze", "zhai"),
    "折": ("zhe", "she"), "便": ("bian", "pian"), "薄": ("bao", "bo"),
    "泊": ("bo", "po"), "曾": ("ceng", "zeng"), "查": ("cha", "zha"),
    "称": ("cheng", "chen"), "乘": ("cheng", "sheng"), "仇": ("chou", "qiu"),
    "佛": ("fo", "fu"), "龟": ("gui", "jun", "qiu"), "贾": ("jia", "gu"),
    "角": ("jiao", "jue"), "秘": ("mi", "bi"), "娜": ("na", "nuo"),
    "胖": ("pang", "pan"), "区": ("qu", "ou"), "塞": ("sai", "se"),
    "刹": ("sha", "cha"), "厦": ("sha", "xia"), "石": ("shi", "dan"),
    "说": ("shuo", "shui"), "吓": ("xia", "he"), "叶": ("ye", "xie"),
    "殷": ("yin", "yan"), "爪": ("zhua", "zhao"), "的": ("de", "di"),
    "了": ("le", "liao"), "什": ("shen", "shi"), "匙": ("chi", "shi"),
    "钥": ("yao", "yue"), "大": ("da", "dai"), "恶": ("e", "wu"),
    "色": ("se", "shai"), "熟": ("shu", "shou"), "圈": ("quan", "juan"),
    "扎": ("zha", "za"), "粘": ("zhan", "nian"), "剥": ("bo", "bao"),
    "扁": ("bian", "pian"), "屏": ("ping", "bing"), "伯": ("bo", "bai"),
    "卜": ("bu", "bo"), "颤": ("chan", "zhan"), "澄": ("cheng", "deng"),
    "臭": ("chou", "xiu"), "畜": ("chu", "xu"), "伺": ("ci", "si"),
    "撮": ("cuo", "zuo"), "脯": ("fu", "pu"), "盖": ("gai", "ge"),
    "蛤": ("ge", "ha"), "颈": ("jing", "geng"), "巷": ("xiang", "hang"),
    "核": ("he", "hu"), "夹": ("jia", "ga"), "嚼": ("jiao", "jue"),
    "脚": ("jiao", "jue"), "壳": ("ke", "qiao"), "咳": ("ke", "hai"),
    "烙": ("lao", "luo"), "勒": ("le", "lei"), "俩": ("lia", "liang"),
    "陆": ("lu", "liu"), "脉": ("mai", "mo"), "埋": ("mai", "man"),
    "蔓": ("man", "wan"), "氓": ("mang", "meng"), "泌": ("mi", "bi"),
    "抹": ("mo", "ma"), "缪": ("miao", "miu", "mou"), "那": ("na", "nei"),
    "哪": ("na", "nei", "ne"), "呢": ("ne", "ni"), "弄": ("nong", "long"),
    "疟": ("nve", "yao"), "扒": ("ba", "pa"), "刨": ("pao", "bao"),
    "炮": ("pao", "bao"), "辟": ("pi", "bi"), "朴": ("pu", "piao", "po"),
    "瀑": ("pu", "bao"), "曝": ("pu", "bao"), "栖": ("qi", "xi"),
    "茄": ("qie", "jia"), "雀": ("que", "qiao"), "杉": ("shan", "sha"),
    "拓": ("tuo", "ta"), "褪": ("tui", "tun"), "尾": ("wei", "yi"),
    "蔚": ("wei", "yu"), "尉": ("wei", "yu"), "纤": ("xian", "qian"),
    "遗": ("yi", "wei"), "吁": ("xu", "yu"), "熨": ("yun", "yu"),
    "轧": ("ya", "zha"), "属": ("shu", "zhu"), "著": ("zhu", "zhe"),
    "幢": ("zhuang", "chuang"),
}


# Calibrated modern single-character baselines on jieba's authentic natural scale (100k..950k)
# so everyday colloquial leaders rank cleanly ahead of literary/historical characters while preserving
# multi-character word cohesion in Viterbi sentence decoding.
PRIMARY_CHAR_BOOST: Dict[str, int] = {
    "的": 950000, "了": 890000, "是": 820000, "我": 760000, "在": 730000,
    "不": 620000, "一": 560000, "有": 520000, "和": 500000, "人": 480000,
    "这": 460000, "你": 450000, "他": 440000, "个": 430000, "就": 390000,
    "也": 380000, "到": 360000, "说": 350000, "要": 340000, "上": 330000,
    "们": 325000, "为": 320000, "会": 315000, "都": 310000, "那": 305000,
    "来": 300000, "好": 295000, "大": 290000, "中": 285000, "地": 280000,
    "没": 275000, "可": 270000, "去": 265000, "很": 260000, "对": 255000,
    "能": 250000, "着": 248000, "看": 245000, "得": 242000, "把": 240000,
    "还": 238000, "想": 235000, "她": 232000, "家": 230000, "里": 228000,
    "下": 225000, "时": 222000, "年": 220000, "出": 218000, "过": 215000,
    "小": 212000, "多": 210000, "用": 208000, "给": 205000, "做": 202000,
    "几": 200000, "机": 195000, "天": 192000, "后": 190000, "让": 188000,
    "自": 186000, "以": 184000, "但": 182000, "从": 180000, "见": 178000,
    "更": 176000, "只": 174000, "经": 172000, "进": 170000, "加": 168000,
    "叫": 166000, "记": 164000, "将": 162000, "己": 160000, "水": 185000,
    "谁": 180000, "或": 175000, "活": 155000, "火": 150000, "带": 170000,
    "代": 165000, "第": 185000, "聊": 120000, "料": 115000, "长": 190000,
    "常": 180000, "张": 165000, "行": 185000, "最": 185000, "才": 182000,
    "再": 180000, "比": 178000, "被": 176000, "又": 174000, "太": 172000,
    "真": 170000, "新": 168000, "找": 166000, "写": 164000, "改": 162000,
    "点": 165000, "回": 165000, "打": 162000, "开": 168000, "走": 160000,
    "问": 162000, "话": 160000, "知": 160000, "高": 158000, "已": 158000,
    "两": 165000, "什": 165000, "别": 160000, "它": 155000, "起": 160000,
    "发": 160000, "当": 158000, "成": 158000, "事": 160000, "前": 158000,
    "些": 156000, "分": 156000, "手": 155000, "本": 155000, "定": 155000,
    "正": 155000, "全": 154000, "重": 154000, "讲": 145000,
}


def all_gb2312_chars() -> Set[str]:
    chars: Set[str] = set()
    for b1 in range(0xB0, 0xF8):
        for b2 in range(0xA1, 0xFF):
            try:
                ch = bytes([b1, b2]).decode("gb2312")
                if "\u4e00" <= ch <= "\u9fff":
                    chars.add(ch)
            except Exception:
                pass
    return chars


def _calibrate_rime_base_freq(raw_freq: int) -> int:
    """Calibrate rime-ice base.dict.yaml frequencies onto jieba's natural multi-char scale [10 .. 85_000].
    In rime-ice, common phrases sit ~8x higher than jieba (around 500k, with rare outliers up to 19M).
    Dividing by 8 and smoothly capping >500k outliers into [62.5k .. 85k] keeps all frequency thresholds
    (Viterbi corpusMass, personal-history boost, and MODERN_BOOST_WORDS >= 650k) in clean alignment."""
    if raw_freq <= 0:
        return 10
    if raw_freq <= 500_000:
        return max(10, raw_freq // 8)
    extra = int(22_500 * min(1.0, math.log10(raw_freq / 500_000.0) / 1.6))
    return 62_500 + extra


def _iter_rime_dict_entries(yaml_path: Path, default_freq: int) -> List[Tuple[str, List[str], int]]:
    """Parse a Rime `.dict.yaml` table (`word<TAB>pinyin[<TAB>freq]`) into clean 2..8 char CJK entries."""
    if not yaml_path.exists():
        return []
    parsed: List[Tuple[str, List[str], int]] = []
    in_body = False
    with yaml_path.open("r", encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.rstrip("\r\n")
            if not in_body:
                if line.strip() == "...":
                    in_body = True
                continue
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            word = parts[0].strip()
            if not (2 <= len(word) <= 8) or not CJK_RE.match(word):
                continue
            syls = parts[1].strip().split()
            if len(syls) != len(word):
                continue
            freq = default_freq
            if len(parts) >= 3 and parts[2].strip().isdigit():
                freq = int(parts[2].strip())
            parsed.append((word, syls, freq))
    return parsed


def build_lexicon(output_path: Path, max_words: int = 350000) -> None:
    t0 = time.time()
    root_dir = Path(__file__).resolve().parent.parent
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if output_path.exists():
        output_path.unlink()

    jieba_dict_path = Path(jieba.__file__).parent / "dict.txt"
    print(f"[lexicon] Reading jieba dictionary from {jieba_dict_path} ...")

    raw_words: List[Tuple[str, int]] = []
    single_char_freqs: Dict[str, int] = {}
    compound_char_freqs: Dict[str, int] = {}

    with jieba_dict_path.open("r", encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split()
            if len(parts) < 2:
                continue
            word = parts[0]
            try:
                freq = int(parts[1])
            except ValueError:
                continue
            if not (1 <= len(word) <= 8):
                continue
            if not CJK_RE.match(word):
                continue
            if len(word) == 1:
                single_char_freqs[word] = max(single_char_freqs.get(word, 0), freq)
            else:
                raw_words.append((word, freq))
                for ch in word:
                    compound_char_freqs[ch] = compound_char_freqs.get(ch, 0) + freq

    raw_words.sort(key=lambda x: x[1], reverse=True)
    raw_words = raw_words[:max_words]
    print(f"[lexicon] Kept {len(raw_words)} multi-char words + {len(single_char_freqs)} single chars from jieba.")

    entries: Dict[Tuple[str, str], int] = {}

    def add_entry(word: str, syls: List[str], freq: int) -> None:
        norm = [normalize_syllable(s) for s in syls]
        if len(norm) != len(word) or any(not s for s in norm):
            return
        py_key = "'".join(norm)
        k = (word, py_key)
        if freq > entries.get(k, -1):
            entries[k] = freq

    # 1. Index multi-character Chinese words FIRST so we measure REAL per-(char, syllable) compound frequencies!
    # This prevents rare secondary readings of ultra-high-freq chars (说->shui, 和->huo, 大->dai, 的->di, 了->liao)
    # from inheriting 55% of their primary reading's huge frequency and displacing common chars (水/谁/或/代/地/聊)!
    print("[lexicon] Indexing multi-character Chinese words & collecting true per-reading frequencies ...")
    reading_compound_freqs: Dict[Tuple[str, str], int] = {}
    for word, freq in raw_words:
        syls = lazy_pinyin(word, style=Style.NORMAL, errors="ignore")
        if len(syls) == len(word):
            add_entry(word, syls, freq)
            for ch, s in zip(word, syls):
                ns = normalize_syllable(s)
                if ns:
                    rk = (ch, ns)
                    reading_compound_freqs[rk] = reading_compound_freqs.get(rk, 0) + freq

    for word, py_key, freq in MODERN_BOOST_WORDS:
        syls = py_key.split("'")
        add_entry(word, syls, freq)

    # 1b. Merge open-source `rime-ice` (雾凇拼音) Chinese phrase, idiom & colloquial dictionaries
    rime_dir = root_dir / "data" / "rime_ice"
    if rime_dir.is_dir():
        base_items = _iter_rime_dict_entries(rime_dir / "base.dict.yaml", default_freq=500)
        for word, syls, raw_freq in base_items:
            add_entry(word, syls, _calibrate_rime_base_freq(raw_freq))

        ext_items = _iter_rime_dict_entries(rime_dir / "ext.dict.yaml", default_freq=100)
        for word, syls, raw_freq in ext_items:
            add_entry(word, syls, min(max(raw_freq // 4, 15), 30))

        other_items = _iter_rime_dict_entries(rime_dir / "others.dict.yaml", default_freq=800)
        for word, syls, raw_freq in other_items:
            add_entry(word, syls, min(max(raw_freq // 8, 60), 250))

        print(
            f"[lexicon] Merged rime-ice dictionaries from {rime_dir}: "
            f"base={len(base_items):,}, ext={len(ext_items):,}, others={len(other_items):,}."
        )
    else:
        print(f"[lexicon] Note: {rime_dir} not found; building without rime-ice extended dictionaries.")

    # 1c. Merge `pypinyin` built-in proofread phrase/idiom dictionary (~47k entries)
    pypinyin_added = 0
    for word, py_lists in pypinyin_phrases_mod.phrases_dict.items():
        if not (2 <= len(word) <= 8) or not CJK_RE.match(word):
            continue
        if len(py_lists) != len(word):
            continue
        # pypinyin phrases_dict stores toned pinyin strings like [['nǐ'], ['hǎo']] — strip tone diacritics via NFD
        flat = []
        for p in py_lists:
            if not p:
                flat = []
                break
            s = p[0]
            s = s.replace("ü", "v").replace("ǖ", "v").replace("ǘ", "v").replace("ǚ", "v").replace("ǜ", "v")
            s_clean = "".join(ch for ch in unicodedata.normalize("NFD", s) if unicodedata.category(ch) != "Mn")
            flat.append(s_clean)
        if len(flat) == len(word):
            before = len(entries)
            add_entry(word, flat, 25)
            if len(entries) > before:
                pypinyin_added += 1
    print(f"[lexicon] Merged {pypinyin_added:,} additional phrases/idioms from pypinyin.phrases_dict.")

    # 2. Index GB2312 + FULL CJK Unified Ideographs (U+4E00–U+9FFF) + Extension A (U+3400–U+4DBF)
    #    so rare/low-frequency characters remain typeable (previously ~9k Unified chars were missing).
    print("[lexicon] Indexing GB2312 + full CJK Unified + Extension A single characters ...")
    gb_set = all_gb2312_chars()
    cjk_unified = {chr(cp) for cp in range(0x4E00, 0x9FFF + 1)}
    cjk_ext_a = {chr(cp) for cp in range(0x3400, 0x4DBF + 1)}
    all_chars: Set[str] = (
        set(gb_set)
        | set(single_char_freqs.keys())
        | set(compound_char_freqs.keys())
        | cjk_unified
        | cjk_ext_a
    )
    print(
        f"[lexicon] Character universe: {len(all_chars):,} "
        f"(GB2312={len(gb_set):,}, Unified={len(cjk_unified):,}, ExtA={len(cjk_ext_a):,})"
    )

    for ch in all_chars:
        is_gb = ch in gb_set
        modern_alts = MODERN_POLYPHONES.get(ch, ())
        if modern_alts:
            primary = normalize_syllable(modern_alts[0])
        else:
            primary_list = lazy_pinyin(ch, style=Style.NORMAL, errors="ignore")
            primary = normalize_syllable(primary_list[0]) if primary_list else ""
        if not primary:
            continue

        raw_single = single_char_freqs.get(ch, 0)
        primary_compound = reading_compound_freqs.get((ch, primary), 0)
        # Fallback to total compound freq if primary reading wasn't seen in compounds
        eff_compound = primary_compound if primary_compound > 0 else compound_char_freqs.get(ch, 0)
        blended = raw_single + int(eff_compound * 0.18)

        if is_gb:
            base_freq = max(300, blended + 1500, PRIMARY_CHAR_BOOST.get(ch, 0))
        elif ch in single_char_freqs or ch in compound_char_freqs:
            # Jieba-known but non-GB: keep a modest modern frequency floor
            base_freq = max(20, min(800, blended if blended > 0 else 40))
        else:
            # Rare Unicode-only glyphs: tiny tail frequency so they never crowd page 1-3
            # but remain reachable by paging through the full homophone list.
            base_freq = 3

        add_entry(ch, [primary], base_freq)

        # High-frequency secondary readings that must stay on page 1 for everyday typing
        # (adverbial 地/de, structural 的/di is rare so stays low).
        SECONDARY_READING_BOOST: Dict[Tuple[str, str], int] = {
            ("地", "de"): 235000,  # 慢慢地 / 高兴地 — extremely common particle reading
            ("得", "dei"): 8000,   # 得dei (must) — less common than de but still modern
        }

        for alt in modern_alts:
            na = normalize_syllable(alt)
            if na and na != primary:
                alt_comp = reading_compound_freqs.get((ch, na), 0)
                if alt_comp > 0:
                    # True empirical frequency from compounds actually pronounced with `na`, capped below primary
                    alt_freq = min(int(base_freq * 0.45), max(400, int(alt_comp * 0.18) + 800))
                else:
                    # Secondary reading barely appears in modern compounds (e.g. 说->shui, 和->huo, 大->dai)
                    alt_freq = min(4000, max(350, int(base_freq * 0.015)))
                if (ch, na) in SECONDARY_READING_BOOST:
                    alt_freq = max(alt_freq, SECONDARY_READING_BOOST[(ch, na)])
                add_entry(ch, [na], alt_freq)

        # Keep remaining archaic/literary heteronyms at low tail frequency so they never crowd top pages
        all_reads = pypinyin_full(ch, style=Style.NORMAL, heteronym=True, errors="ignore")
        if all_reads and all_reads[0]:
            for r in all_reads[0]:
                nr = normalize_syllable(r)
                if nr and nr != primary and nr not in modern_alts:
                    add_entry(ch, [nr], max(2, min(80, int(base_freq * 0.0015))))

    print("[lexicon] Building offline English & tech vocabulary ...")
    en_map = collect_english_words(root_dir)
    # Keep up to 150,000 clean modern English words by frequency (covers ~100k everyday/academic/medical words)
    en_rows = sorted(
        ((word, low, freq) for low, (word, freq) in en_map.items()),
        key=lambda x: x[2],
        reverse=True,
    )[:150000]
    print(f"[lexicon] Kept {len(en_rows):,} offline English words.")

    print(f"[lexicon] Writing {len(entries):,} Chinese + {len(en_rows):,} English entries to {output_path} ...")
    conn = sqlite3.connect(str(output_path))
    cur = conn.cursor()
    cur.execute("PRAGMA journal_mode = OFF;")
    cur.execute("PRAGMA synchronous = OFF;")
    cur.execute("PRAGMA temp_store = MEMORY;")
    cur.execute(
        """
        CREATE TABLE entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            word TEXT NOT NULL,
            pinyin TEXT NOT NULL,
            initials TEXT NOT NULL,
            char_len INTEGER NOT NULL,
            freq INTEGER NOT NULL
        );
        """
    )
    cur.execute(
        """
        CREATE TABLE english_words (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            word TEXT NOT NULL,
            lower_word TEXT NOT NULL,
            freq INTEGER NOT NULL
        );
        """
    )

    rows = []
    for (word, py_key), freq in entries.items():
        syls = py_key.split("'")
        initials = "".join(s[0] for s in syls if s)
        rows.append((word, py_key, initials, len(word), freq))

    cur.executemany(
        "INSERT INTO entries (word, pinyin, initials, char_len, freq) VALUES (?, ?, ?, ?, ?);",
        rows,
    )
    cur.executemany(
        "INSERT INTO english_words (word, lower_word, freq) VALUES (?, ?, ?);",
        en_rows,
    )

    print("[lexicon] Creating B-tree indexes ...")
    cur.execute("CREATE INDEX idx_pinyin_freq ON entries(pinyin, freq DESC);")
    cur.execute("CREATE INDEX idx_initials_len_freq ON entries(initials, char_len, freq DESC);")
    cur.execute("CREATE INDEX idx_pinyin_len_freq ON entries(pinyin, char_len, freq DESC);")
    cur.execute("CREATE INDEX idx_en_lower_freq ON english_words(lower_word, freq DESC);")
    conn.commit()
    cur.execute("ANALYZE;")
    cur.execute("VACUUM;")
    conn.close()

    size_mb = output_path.stat().st_size / (1024 * 1024)
    print(f"[lexicon] Done! {len(rows):,} zh + {len(en_rows):,} en -> {output_path} ({size_mb:.2f} MB) in {time.time() - t0:.1f}s.")


if __name__ == "__main__":
    default_out = Path(__file__).resolve().parent.parent / "data" / "lexicon.sqlite"
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else default_out
    build_lexicon(out)
