# SmartChinesePinyin（智拼输入法）

一款运行在 **macOS（Apple Silicon 原生加速）** 上的 **100% 全程离线**原生系统级智能中英文输入法（`InputMethodKit`）。它将 **113 万本地离线词库（约 103 万中文 + 10 万英文）** 与本机 **Apple MLX 大语言模型（`Qwen3-1.7B-Base-4bit` / `Qwen2.5-0.5B-4bit`）** 深度融合，支持全拼、官方小鹤双拼、中英混输与独立英文预测模式，提供 3×3 现代九宫格浮窗、高概率 AI 候选前置、实时前文上下文透视与上屏后零拼音 AI 续写。

> 完整的新手引导、功能详解与常见问题排查，请阅读 **[使用教程与功能手册（docs/USER_GUIDE.md）](docs/USER_GUIDE.md)**。

---

## 一键安装与卸载

### 源码一键安装（Apple Silicon macOS 14.0+）

```bash
# 零前置依赖一键安装：缺失 Xcode CLT / uv / Python 3.13 / MLX 依赖 / 雾凇词典 / 本地模型时全部自动下载安装
./install.sh
```

按需指定本地模型或构建独立 `.dmg` 离线安装包：

```bash
./install.sh --model qwen3-1.7b     # 自动下载/量化 Qwen3-1.7B-Base-4bit 高精度模型
./install.sh --model qwen2.5-0.5b   # 自动下载 Qwen2.5-0.5B-4bit 轻量极速模型
./install.sh --model both           # 同时自动安装双模型（支持偏好设置一键热切换）
./install.sh --check-only           # 仅检测当前机器缺少哪些依赖（不执行下载）
./install.sh --release-dmg          # 额外生成可分发给其他 Mac 的独立离线 .pkg / .dmg
```

### 一键卸载

```bash
./uninstall.sh                      # 交互卸载（可选择保留或清除个人词库与统计）
```

### 在 macOS 中启用（仅首次需要）

1. 打开 **系统设置 → 键盘 → 文字输入 / 输入法 → 编辑…**，点击 **`+` → 简体中文 → `SmartChinesePinyin`** 添加。
2. （推荐）打开 **系统设置 → 隐私与安全性 → 辅助功能**，勾选 **`SmartPinyin`**，开启窗口前文上下文读取与防穿透体验。

---

## 核心特性

- **113 万离线超大词库（Rime Ice + Jieba + wordfreq）**
  - 内置约 **103 万中文词组/成语/口语词** 与 **10 万英文常用词及开发术语**（`data/lexicon.sqlite`），首帧本地查词 `< 5ms`。
  - 支持全拼（K-Best 歧义切分、简拼、手动分隔符 `'`、整句与首页子词组并存）及官方小鹤双拼（含实时全拼提示与内置可视化键位图）。
- **双本地离线大模型 + 一键在线热切换**
  - 默认运行 **`Qwen3-1.7B-Base-4bit`**（~923 MB Metal 显存），同时支持轻量版 **`Qwen2.5-0.5B-4bit`**（~268 MB 显存），可在偏好设置中一键热切换，零重启且 100% 释放旧模型显存。
  - **高概率 AI 候选分级前置**：按模型真实上下文归一化概率（`llm_logp`）将高置信度 AI 词前置到 `#1–#3`，配合分层防闪动稳定守护，避免“看准按空格却跳字”。
  - **实时前文透视**：候选框直接显示 **`前文 N字`**，偏好设置内支持预览实际送入 LLM 的脱敏前文；上屏后支持零拼音 AI 续写条（默认 `左 ⌘` 采纳）。
- **单一融合输入源 + 中英双模式差异化体验**
  - 统一为单个 macOS 输入法 `SmartChinesePinyin`，顶部菜单栏实时显示 **`中`** / **`En`** 状态图标；**双击 `⌘ ⌘`** 或点击菜单栏图标即时切换中英文。
  - **中文模式**：全拼/小鹤双拼、支持行内英文输入与 `AI·EN` 推断、数字后输入 `.` 自动转为英文小数点（如 `2.3`）、中英边界自动空格。
  - **英文模式**：专属翡翠绿主题、纯净英文候选、精确词首位保护与最短优先、专有名词（如 `Friday`、`Beijing`、`macOS`）默认规范大写，空格/`Tab` 上屏自动补空格并串联连续 AI 下一词预测。
- **现代 3×3 九宫格界面与顺手交互**
  - 默认 3 行 × 3 列九宫格卡片（支持 `↑↓←→` 二维选词，也可切换横排/竖排与多套皮肤、毛玻璃透明度及 3 种防遮挡定位）。
  - 拼写态下 `空格` 与 `Tab` 均直接上屏选中项；未按空格/回车直接切换焦点（鼠标点别处、`⌘Tab`、切桌面等）自动将当前高亮词提交回原焦点位置，不丢字。
  - 个人词库支持 8 秒退格自动撤回误学、右键候选词直接删除，以及内置打字统计报表。
- **100% 全程离线与多层隐私保护**
  - 强制 `HF_HUB_OFFLINE=1` / `TRANSFORMERS_OFFLINE=1`，仅通过本机 Unix Domain Socket（`/tmp/smart_pinyin_llm.sock`）通信，零外网请求。
  - 自动跳过安全输入态、密码框与密码管理器；正则脱敏自动过滤 URL、API Key、Token、密码键值对、银行卡号与身份证号；窗口前文仅驻留内存、绝不落盘。

---

## 技术架构

```text
┌──────────────────────────────────────────────────────────────────────┐
│             SmartPinyin.app (macOS InputMethodKit 系统输入法)          │
│                               ▼                                      │
│       SmartPinyinUI (3×3 九宫格浮窗 / 菜单栏中英图标 / 偏好设置 / 统计)   │
│                               ▼                                      │
│           SmartPinyinCore (全拼 / 小鹤双拼 / 任务上下文 / 状态机)        │
│               ├── Layer 1: 113 万离线 SQLite 词库 & Viterbi 整句 (<5ms) │
│               └── Layer 2: POSIX Unix Socket (/tmp/smart_pinyin_llm.sock)
│                               ▼                                      │
│        llm_engine (Python + Apple MLX Metal, HF_HUB_OFFLINE=1)       │
│         ├── Qwen3-1.7B-Base-4bit / Qwen2.5-0.5B-4bit 热切换引擎        │
│         └── Per-Task KV Cache · 概率分级前置 · 双语约束解码与续写        │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 常用快捷键速查

| 按键 / 组合键 | 功能说明 |
| :--- | :--- |
| `⌘ ⌘`（双击 Command） | 切换 **中文 / 英文** 输入模式（或点击顶部菜单栏 `中 / En` 图标） |
| `Ctrl + Shift + S` | 快速切换 **全拼 / 小鹤双拼** |
| `Ctrl + Shift + P` | 循环切换候选窗定位模式（**智能跟随 / 窗口外避让 / 底部停靠**） |
| `Ctrl + Shift + H` | 显示 / 隐藏桌面悬浮状态栏（亦可点状态栏右侧 `×` 隐藏，或按住任意处拖拽移动） |
| `Ctrl + Shift + K` | 清空当前任务保留的上下文记忆 |
| `空格` / `Tab` / `1`–`9` | 选词上屏（英文模式下 `空格` / `Tab` 自动追加空格并触发连续 AI 下一词推荐） |
| `左 ⌘`（可自定义） | 单独轻按并松开即可采纳 **AI 自动续写条** 首位（不影响 `⌘C/⌘V` 等组合快捷键） |
| `Enter` | 组合态下直接上屏原始英文编码 |
| `↑` / `↓` / `←` / `→` | 在 3×3 网格候选词中二维移动高亮（边界自动跨页） |
| `-` / `[` 与 `=` / `]` | 候选词上一页 / 下一页 |
| `Esc` | 取消当前拼音输入或关闭自动推荐浮窗（同上下文内不再反复弹出） |
| `'`（全拼模式） | 手动插入音节分隔符（如 `xi'an`） |
| 候选词上 `右键点击` | 从个人词库直接删除/忘掉该词条 |

---

## 打包分发与开发测试

- **构建独立离线 `.pkg` / `.dmg` 安装包（零依赖分享给其他 Mac）**：
  ```bash
  ./scripts/package_release.sh --arch arm64 --model qwen3-1.7b   # Apple Silicon（可选 qwen2.5-0.5b / both）
  ./scripts/package_release.sh --arch x86_64                     # Intel Mac（llama.cpp + GGUF）
  ```
- **运行 Swift 单元测试**：
  ```bash
  swift test --disable-sandbox
  ```
- **运行 Python MLX 离线预测测试**：
  ```bash
  llm_engine/.venv/bin/pytest -s -v llm_engine/tests/test_predictor.py
  ```
- **查看本地推理服务日志**：
  ```bash
  tail -f /tmp/smart_pinyin_llm.log
  ```

---

## 项目目录结构

```text
smart_input_method/
├── install.sh                    # 一键安装向导（环境检查、词库/模型准备、编译注册与健康校验）
├── uninstall.sh                  # 一键干净卸载工具
├── README.md                     # 项目总览与快速开始
├── docs/
│   └── USER_GUIDE.md             # 面向用户的完整使用教程、功能手册与 FAQ
├── Package.swift                 # Swift Package 定义（SmartPinyinCore / SmartPinyinUI / SmartPinyinIM）
├── Sources/
│   ├── SmartPinyinCore/          # 纯 Swift 核心引擎（全拼/小鹤/SQLite词库/任务上下文/Socket客户端）
│   ├── SmartPinyinUI/            # 3×3 九宫格浮窗、悬浮状态条、偏好设置、打字统计与双拼键位图
│   └── SmartPinyinIM/            # macOS InputMethodKit 系统输入法入口与事件拦截控制器
├── Tests/SmartPinyinCoreTests/   # Swift 单元测试与全链路 IPC 集成测试
├── llm_engine/                   # 本地离线 Apple Silicon MLX / Intel llama.cpp 推理服务
│   ├── server.py                 # Unix Domain Socket NDJSON 异步守护进程（含模型热切换）
│   ├── predictor.py              # Per-Task KV Cache、概率分级前置、双语约束解码与自动续写
│   └── pinyin_index.py           # 离线 Qwen 词表 → 拼音/英文倒排索引构建与缓存
├── Resources/                    # IMKit Info.plist 与签名权限配置
├── scripts/                      # 词库构建、图标生成、编译安装与 .pkg/.dmg 离线发行打包脚本
├── data/                         # 离线词库（lexicon.sqlite）与词表拼音索引缓存
└── models/                       # 本地离线 MLX / GGUF 模型权重目录
```
