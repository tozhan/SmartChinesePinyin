# SmartChinesePinyin（智拼输入法）

一款运行在 **Apple Silicon macOS** 上的**全程离线**原生系统级中文拼音输入法（`InputMethodKit`），结合极速本地词库引擎与本地 **MLX 大语言模型（LLM）**，能够同时依据你的**当前拼音输入**和**当前任务中已保留的历史输入上下文**，实时进行词义消歧、候选重排与下一步自动推荐，并提供参考搜狗输入法设计的半透明防遮挡原生浮窗与可拖拽状态条。

---

## 核心功能

- **全拼支持（Full Pinyin）**
  - 完整 ~412 个标准普通话音节表，支持 K-Best 动态规划多路歧义切分（如 `xian` 同时匹配 `先 / 西安`，`fangan` 同时匹配 `方案 / 反感`）。
  - 支持手动分隔符 `'`（如 `xi'an`）、简拼（如 `xhsp → 小鹤双拼`、`srf → 输入法`）、未打完音节前缀匹配、Viterbi 整句组词与逐词选字回退。
- **小鹤双拼支持（Xiaohe Shuangpin）**
  - 完整遵循官方小鹤双拼方案：翘舌声母 `u=sh`、`i=ch`、`v=zh`，26 键韵母消歧，标准零声母规则（`aa/ee/oo`、`ai/an/ao/ei/en/er/ou`、`ah=ang`、`eg=eng`），奇数键声母实时预览。
  - 可在候选窗编码栏实时显示小鹤双拼对应的全拼提示（如 `xn he ul pb → xiao'he'shuang'pin`），并在输入法内置偏好设置中提供**可视化小鹤双拼键位图**与编码查询器。
- **中英混输与英文单词本地 LLM 推理**
  - 内置 **45,000+ 离线英文与开发/AI/macOS 常用词库**，并在本地 MLX 模型中同步索引英文词表。
  - **免切换直接输入英文与自动补空格**：中文模式下直接输入大写字母（如 `Cache`、`Swift`、`GitHub`、`API`）、驼峰词（如 `macOS`、`iPhone`）、或常见小写英文词（如 `python`、`docker`、`debug`、`review`）均可直接候选补全并保留大小写；支持**中英文之间及连续两个英文单词之间自动插入半角空格**（如 `使用 Docker build 开发`、`支持 Qwen2.5 模型`，已有空格时不重复插入，保留 `2026年` 与标点前不加空格，且在顶栏菜单或偏好设置可一键开关）。
  - **上下文中英消歧与任务词提取**：本地 LLM 结合任务上下文自动区分中英文（如「内存和」+ `cache` 优先推 `Cache` 而非「擦车」），并自动记忆当前任务中出现过的长标识符（如先写过 `lldb-rpc-server`，后续输入 `lld` 即刻置顶补全为 `lldb-rpc-server`）。
- **100% 全程离线运行**
  - 离线内置 **135,562 条中文词库 + 45,000 条英文词库**（`data/lexicon.sqlite`，含多音字与现代常用词）及本地个人中英文词频库（`~/Library/Application Support/SmartPinyin/user_history.sqlite`）。
  - 本地 LLM 推理服务强制开启 `HF_HUB_OFFLINE=1` 与 `TRANSFORMERS_OFFLINE=1`，仅通过本机 Unix Domain Socket（`/tmp/smart_pinyin_llm.sock`）通信，不暴露网络端口、不产生任何外网请求。
- **任务上下文感知预测 + 聊天区上下文阅读 + 隐私脱敏保护**
  - **支持阅读窗口与聊天区上下文**：除读取光标前输入框文本及个人历史外，授权 macOS「辅助功能」后，输入法可在后台线程非阻塞地读取**当前窗口标题、输入框前文以及聊天区最近几条消息**（适配飞书、微信、Slack、Cursor、Chrome 等），作为对话背景送入本地 MLX 模型提升预测与回复准确度。
  - **多层敏感信息防护（绝不采集密码与密钥）**：
    - 自动跳过 macOS 安全输入模式（`IsSecureEventInputEnabled`）、`AXSecureTextField` 密码框及敏感字段标签，硬性排除 1Password / 钥匙串 / Bitwarden / 系统设置等应用；
    - 内置正则脱敏过滤器（`SensitiveTextRedactor`），自动清除私钥、API Key、GitHub Token、JWT、Bearer Token、密码/口令键值对、短信验证码、银行卡号与身份证号；
    - 窗口与聊天背景仅临时驻留本机内存用于推理，**绝不写入 SQLite 磁盘、绝不联网**。
  - **同音词上下文消歧**：基于按任务复用的 KV Cache，根据当前对话与任务历史对候选进行精准重排（例如同样输入 `shijian` 或小鹤 `uijm`，会议排期场景首选「时间」，工程文档场景首选「实践」）。
  - **自动推荐与连续续写**：仅在你主动选词上屏后自动推荐下一个词与短语；输入标点符号、空格、换行或特殊字符、以及点击/移动光标或切换窗口时自动收起且不再继续推荐；按 `Tab` 或数字键即可采纳，按 `Esc` 立即隐藏。
  - **第 1 键前置「AI推荐」**：有任务上下文时，刚敲下 1 个声母或前缀（如全拼 `sh` 或小鹤 `u`），即可提前置顶匹配的完整词组并标记 `AI推荐`。
- **搜狗风格原生 macOS 界面与防遮挡设计**
  - 非抢焦点悬浮候选窗（`NSPanel`），支持一键开关 **macOS 原生毛玻璃效果**（关闭为纯色 100% 不透明，开启后可按 `45%–95%` 调节毛玻璃不透明率）。
  - **三种防遮挡定位模式**（`Ctrl + Shift + P`、顶栏菜单或悬浮状态条一键切换）：
    - **智能跟随光标**：保持安全行距，在聊天框等窗口下半区自动置于上方，并缓存有效光标坐标避免误跳到鼠标处；
    - **自动避让用户窗口**：读取前台窗口边界并停靠在窗口外缘，窗口全屏时自动退避至屏幕底部居中；
    - **固定在屏幕底部居中**：彻底不遮挡正文区域。
  - **超紧凑单行「AI 自动推荐」胶囊**（约 32px 高），空闲 4 秒自动淡出隐藏（鼠标移上自动暂停计时），阅读页面不遮挡视线。
  - 内置三套皮肤（**搜狗经典蓝 / 搜狗暖橙 / 极简暗夜**）、横排/竖排切换、可自由拖拽/折叠/一键隐藏的悬浮状态条，以及通过顶栏菜单直接打开的**原生偏好设置与双拼键位图窗口**。

---

## 技术架构

```text
┌──────────────────────────────────────────────────────────────────────┐
│             SmartPinyin.app (macOS InputMethodKit 系统输入法)          │
│                               ▼                                      │
│        SmartPinyinUI (搜狗风格毛玻璃浮窗 / 状态条 / 偏好设置 / 键位图)    │
│                               ▼                                      │
│           SmartPinyinCore (全拼 / 小鹤双拼 / 任务上下文 / 状态机)        │
│               ├── Layer 1: 本地 SQLite 离线词库 & Viterbi 整句 (<5ms)  │
│               └── Layer 2: POSIX Unix Socket (/tmp/smart_pinyin_llm.sock)
│                               ▼                                      │
│        llm_engine (Python + Apple MLX Metal, HF_HUB_OFFLINE=1)       │
│         ├── Token-to-Pinyin 倒排索引 (22,443 个简体中文 Token)         │
│         └── Per-Task KV Cache · 拼音约束解码 · 多步自动推荐 (~15-45ms)  │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 环境要求

- **硬件**：Apple Silicon Mac（M1 / M2 / M3 / M4 系列，用于 MLX Metal 本地 GPU 加速）
- **系统**：macOS 14.0 及以上
- **构建工具**：Xcode（Swift 5.10+）、Python 3.11+、`uv`

---

## 快速开始

### 1. 首次环境初始化（仅首次需要联网拉取依赖与模型权重）

```bash
./scripts/setup_env.sh
```

完成后，`data/lexicon.sqlite` 与 `models/Qwen2.5-0.5B-4bit/` 均已保存在本地，之后运行时全程无需联网。

### 2. 编译打包并安装为 macOS 系统级输入法

```bash
./scripts/build_apps.sh
./scripts/install_imkit.sh
```

安装脚本会自动完成：
1. 将 `dist/SmartPinyin.app` 安装到 `~/Library/Input Methods/SmartPinyin.app` 并注册到 macOS 输入源服务；
2. 重启输入法进程与顶部菜单栏服务，立即加载最新版本；
3. 安装本机 `LaunchAgent`（`~/Library/LaunchAgents/com.smartpinyin.llmd.plist`），随登录自动后台启动离线 MLX 推理服务。

### 3. 在 macOS 中启用

1. 打开 **系统设置 → 键盘 → 文字输入 / 输入法 → 编辑…**；
2. 点击左下角 **`+` → 简体中文 → `SmartChinesePinyin`** 并添加；
3. 切换到 `SmartChinesePinyin` 后即可在微信、浏览器、Cursor、备忘录等任意应用中直接使用；点击顶部菜单栏图标 → **「偏好设置与小鹤双拼键位图…」** 可随时调整透明度、主题、防遮挡位置与查询双拼键位。

---

## 常用快捷键

| 按键 / 组合键 | 功能说明 |
| :--- | :--- |
| `Shift`（单击） | 切换 **中文 / 英文** 输入模式（组合态时直接上屏当前编码） |
| `Ctrl + Shift + S` | 快速切换 **全拼 / 小鹤双拼** |
| `Ctrl + Shift + P` | 循环切换候选窗定位模式（**智能跟随 / 窗口外避让 / 底部停靠**） |
| `Ctrl + Shift + H` | 显示 / 隐藏桌面悬浮状态栏（亦可点状态栏右侧 `×` 隐藏，或按住任意处拖拽移动） |
| `Ctrl + Shift + K` | 清空当前任务保留的上下文记忆 |
| `左 ⌘`（可自定义） | 单独轻按并松开即可采纳当前高亮的 **AI 自动推荐 / 续写**（不影响 `⌘C/⌘V/⌘点击` 等组合操作，空格与 `Tab` 键完全自由；可在顶栏菜单或偏好设置切换为 `右 ⌘`、`左 ⌃`、`Tab`、`右 ⌥` 或任意录制按键） |
| `空格` / `1`–`9` | 选词上屏（支持鼠标直接点击候选词） |
| `Enter` | 组合态下直接上屏原始英文编码 |
| `←` / `→` | 在候选词或推荐项之间移动高亮 |
| `-` / `=` 或 `↑` / `↓` | 候选词上一页 / 下一页 |
| `Esc` | 取消当前拼音输入或关闭自动推荐浮窗（同上下文内不再反复弹出） |
| `'`（全拼模式） | 手动插入音节分隔符（如 `xi'an`） |

---

## 小鹤双拼快速参考

每个汉字固定 2 键：**声母键 + 韵母键**（亦可在顶栏菜单 →「偏好设置与小鹤双拼键位图」中可视化查询）：

- **翘舌声母**：`u = sh`、`i = ch`、`v = zh`
- **零声母规则**：
  - 单字母双写：`a → aa`、`e → ee`、`o → oo`
  - 双字母不变：`ai`、`an`、`ao`、`ei`、`en`、`er`、`ou`
  - 三字母首+韵：`ang → ah`、`eng → eg`
- **常用示例**：
  - `小鹤双拼` → `xnheulpb`（`xiao'he'shuang'pin`）
  - `中文输入法` → `vswfuurufa`（`zhong'wen'shu'ru'fa`）
  - `时间 / 实践` → `uijm`（`shi'jian`）
  - `你好世界` → `nihcuijp`（`ni'hao'shi'jie`）

---

## 更换本地离线 LLM 模型

默认使用 `mlx-community/Qwen2.5-0.5B-4bit`（内存占用小、推理约 15–45ms）。如需更高语义理解精度（如 `Qwen2.5-1.5B-4bit`），只需在首次准备时指定 `MODEL_REPO` 下载到本地，运行时同样全程离线：

```bash
MODEL_REPO=mlx-community/Qwen2.5-1.5B-4bit ./scripts/setup_env.sh
./scripts/start_llm_daemon.sh --model ./models/Qwen2.5-1.5B-4bit
```

---

## 开发与测试

- **运行 Swift 单元测试**：
  ```bash
  swift test --disable-sandbox
  ```
- **运行 Python MLX 离线预测测试**：
  ```bash
  llm_engine/.venv/bin/pytest -s -v llm_engine/tests/test_predictor.py
  ```
- **运行 Swift ↔ Unix Socket ↔ 本地 MLX 全链路端到端测试**：
  ```bash
  ./scripts/start_llm_daemon.sh --bg
  SMART_PINYIN_E2E_SOCKET=/tmp/smart_pinyin_llm.sock swift test --disable-sandbox
  ```
- **查看本地推理服务日志**：
  ```bash
  tail -f /tmp/smart_pinyin_llm.log
  ```

---

## 项目目录结构

```text
smart_input_method/
├── Package.swift                 # Swift Package 定义（SmartPinyinCore / SmartPinyinUI / SmartPinyinIM）
├── Sources/
│   ├── SmartPinyinCore/          # 纯 Swift 核心引擎（全拼/小鹤/SQLite词库/任务上下文/Socket客户端）
│   ├── SmartPinyinUI/            # 搜狗风格毛玻璃浮窗、悬浮状态条、内置偏好设置与小鹤双拼键位图
│   └── SmartPinyinIM/            # macOS InputMethodKit 系统输入法入口与控制器
├── Tests/SmartPinyinCoreTests/   # Swift 单元测试与全链路 IPC 集成测试
├── llm_engine/                   # 本地离线 Apple Silicon MLX 推理服务
│   ├── server.py                 # Unix Domain Socket NDJSON 异步守护进程
│   ├── predictor.py              # Per-Task KV Cache、拼音约束解码、上下文重排与自动推荐
│   ├── pinyin_index.py           # 离线 Qwen 词表 → 拼音倒排索引构建与缓存
│   └── tests/test_predictor.py   # MLX 预测引擎测试
├── Resources/                    # IMKit Info.plist 模板
├── scripts/                      # 环境初始化、词库构建、图标生成、打包签名与系统安装脚本
├── data/                         # 生成的离线词库（lexicon.sqlite）与词表拼音索引缓存
├── models/                       # 本地离线 MLX 模型权重目录
└── dist/                         # 构建完成的 SmartPinyin.app
```
