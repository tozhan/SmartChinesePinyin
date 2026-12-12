import XCTest
@testable import SmartPinyinCore

final class SmartPinyinCoreTests: XCTestCase {

    // MARK: - 1. Xiaohe Shuangpin Spec Verification

    func testXiaoheRoundtripAllStandardSyllables() {
        // Every standard Mandarin syllable (except rare dialect `lo` which maps to common `luo`)
        // must encode to a 2-letter Xiaohe code and decode right back to the exact same syllable!
        var checked = 0
        for syl in PinyinTable.validSyllables where syl != "lo" {
            guard let code = XiaoheDecoder.encodeSyllable(syl) else {
                XCTFail("Failed to encode valid syllable '\(syl)' to Xiaohe code")
                continue
            }
            XCTAssertEqual(code.count, 2, "Xiaohe code for '\(syl)' must be 2 chars, got '\(code)'")
            let decoded = XiaoheDecoder.decodePair(code)
            XCTAssertEqual(
                decoded,
                syl,
                "Roundtrip mismatch for syllable '\(syl)' -> code '\(code)' -> decoded '\(decoded ?? "nil")'"
            )
            checked += 1
        }
        XCTAssertGreaterThan(checked, 400, "Expected > 400 valid Mandarin syllables verified")
    }

    func testXiaoheKnownPhrasesAndZeroInitials() {
        let cases: [(xiaohe: String, expectedSyllables: [String])] = [
            ("xnheulpb", ["xiao", "he", "shuang", "pin"]),
            ("nihcuijp", ["ni", "hao", "shi", "jie"]),
            ("uurufa", ["shu", "ru", "fa"]),
            ("vswfuurufa", ["zhong", "wen", "shu", "ru", "fa"]),
            ("ihan", ["chang", "an"]),
            ("anjk", ["an", "jing"]),
            ("nvrf", ["nv", "ren"]),
            ("lvse", ["lv", "se"]),
            ("uglt", ["sheng", "lve"]),
            ("uijm", ["shi", "jian"]),
            ("aaeeooaheg", ["a", "e", "o", "ang", "eng"]),
            ("aianaieienouer", ["ai", "an", "ai", "ei", "en", "ou", "er"]),
            ("yjyhycyiybykyoysyzyrytyy", ["yan", "yang", "yao", "yi", "yin", "ying", "yo", "yong", "you", "yuan", "yue", "yun"]),
            ("wawdwjwhwwwfwgwowu", ["wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu"]),
        ]

        for (code, expected) in cases {
            let res = XiaoheDecoder.decode(code)
            XCTAssertEqual(res.syllables, expected, "Xiaohe decode mismatch for '\(code)'")
            XCTAssertFalse(res.hasTrailingPartial, "Expected all complete tokens for '\(code)'")
        }
    }

    func testXiaoheOddLengthTrailingPartial() {
        let res = XiaoheDecoder.decode("nih")
        XCTAssertEqual(res.syllables, ["ni", "h"])
        XCTAssertTrue(res.hasTrailingPartial)
        XCTAssertEqual(res.trailingPartial, "h")

        let resDigraph = XiaoheDecoder.decode("ni" + "u")
        XCTAssertEqual(resDigraph.syllables, ["ni", "sh"])
        XCTAssertTrue(resDigraph.hasTrailingPartial)
    }

    // MARK: - 2. Full Pinyin Segmentation

    func testFullPinyinAmbiguousSegmentation() {
        let xianPaths = FullPinyinParser.segment("xian", maxPaths: 4).map(\.displayString)
        XCTAssertTrue(xianPaths.contains("xian"), "Expected 'xian' in \(xianPaths)")
        XCTAssertTrue(xianPaths.contains("xi'an"), "Expected 'xi'an' in \(xianPaths)")

        let fanganPaths = FullPinyinParser.segment("fangan", maxPaths: 4).map(\.displayString)
        XCTAssertTrue(fanganPaths.contains("fang'an"), "Expected 'fang'an' in \(fanganPaths)")
        XCTAssertTrue(fanganPaths.contains("fan'gan"), "Expected 'fan'gan' in \(fanganPaths)")

        let explicit = FullPinyinParser.bestSegmentation("xi'an")
        XCTAssertEqual(explicit?.syllables, ["xi", "an"])
    }

    func testFullPinyinSentenceAndPartialPrefix() {
        let sent = FullPinyinParser.bestSegmentation("jintiantianqihenhao")
        XCTAssertEqual(sent?.syllables, ["jin", "tian", "tian", "qi", "hen", "hao"])
        XCTAssertEqual(sent?.isAllComplete, true)

        let partial = FullPinyinParser.bestSegmentation("shuruf")
        XCTAssertEqual(partial?.syllables, ["shu", "ru", "f"])
        XCTAssertEqual(partial?.spans.last?.isComplete, false)

        let abbrev = FullPinyinParser.bestSegmentation("xhsp")
        XCTAssertEqual(abbrev?.syllables, ["x", "h", "s", "p"])
    }

    // MARK: - 3. Offline SQLite Lexicon & Viterbi Sentence Builder

    func testOfflineLexiconLookupAndSentenceBuilder() {
        let store = LexiconStore(userDBPath: nil)
        XCTAssertTrue(store.isLoaded, "Expected data/lexicon.sqlite to be built and loadable")
        XCTAssertGreaterThan(store.entryCount, 100_000)

        // Exact lookup
        let xhsp = store.lookupExact(syllables: ["xiao", "he", "shuang", "pin"])
        XCTAssertEqual(xhsp.first?.word, "小鹤双拼")

        // Polyphone check (长 = chang & zhang)
        let changWords = store.lookupExact(syllables: ["chang"], limit: 30).map(\.word)
        let zhangWords = store.lookupExact(syllables: ["zhang"], limit: 30).map(\.word)
        XCTAssertTrue(changWords.contains("长"))
        XCTAssertTrue(zhangWords.contains("长"))

        // Abbreviated initials (简拼)
        let segsAbbrev = FullPinyinParser.segment("xhsp", maxPaths: 2)
        let abbrevCands = store.generateCandidates(segmentations: segsAbbrev, rawInputLength: 4)
        XCTAssertTrue(abbrevCands.prefix(5).map(\.text).contains("小鹤双拼"), "Got \(abbrevCands.prefix(5).map(\.text))")

        // Full sentence Viterbi assembly
        let segsSent = FullPinyinParser.segment("jintiantianqihenhao", maxPaths: 2)
        let sentCands = store.generateCandidates(segmentations: segsSent, rawInputLength: 19)
        XCTAssertEqual(sentCands.first?.text, "今天天气很好")
    }

    // MARK: - 4. Task Context Memory

    func testTaskContextIsolationAndEditing() {
        let ctx = TaskContextStore(maxContextChars: 32)
        ctx.activateTask(id: "app_notes", title: "Notes")
        ctx.appendCommitted("今天开会讨论输入法")
        XCTAssertEqual(ctx.currentContextText(), "今天开会讨论输入法")

        ctx.handleBackspace(count: 3)
        XCTAssertEqual(ctx.currentContextText(), "今天开会讨论")

        // Switch to another task — isolated context!
        ctx.activateTask(id: "app_chat", title: "Chat")
        XCTAssertEqual(ctx.currentContextText(), "")
        ctx.appendCommitted("晚上吃什么")

        // Switch back — original task context still retained!
        ctx.activateTask(id: "app_notes")
        XCTAssertEqual(ctx.currentContextText(), "今天开会讨论")

        ctx.clearActiveTask()
        XCTAssertEqual(ctx.currentContextText(), "")
    }

    // MARK: - 5. End-to-End InputEngine Flow (Full Pinyin & Xiaohe Shuangpin)

    func testInputEngineFullPinyinAndXiaoheFlows() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false // deterministic Layer 1 test
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        // Type "nihao" in Full Pinyin and commit with Space
        for ch in "nihao" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "你好")
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "你好")

        // Chinese punctuation
        XCTAssertEqual(engine.handle(.character(",")), .commit("，"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "你好，")

        // Switch to Xiaohe Shuangpin and type "xnheulpb" -> 小鹤双拼!
        engine.setScheme(.xiaohe)
        for ch in "xnheulpb" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.preeditDisplay, "xn he ul pb")
        XCTAssertEqual(engine.currentSnapshot.secondaryHint, "xiao'he'shuang'pin")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "小鹤双拼")
        XCTAssertEqual(engine.handle(.character("1")), .commit("小鹤双拼"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "你好，小鹤双拼")

        // Shift tap toggles English mode — typing English right after Chinese auto-inserts a clean space!
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertFalse(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.handle(.character("a")), .commit(" a"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "你好，小鹤双拼 a")
    }

    func testPartialSelectionAndBackspaceRollback() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        for ch in "jintiantianqi" {
            _ = engine.handle(.character(String(ch)))
        }
        // Find prefix candidate "今天"
        guard let idx = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "今天" }) else {
            XCTFail("Expected prefix candidate '今天' in \(engine.currentSnapshot.candidates.map(\.text))")
            return
        }
        // Select "今天" via page jump + commit
        let page = idx / engine.settings.pageSize
        for _ in 0..<page { engine.nextPage() }
        let offset = idx % engine.settings.pageSize
        let action = engine.selectCandidateOnCurrentPage(pageOffset: offset)
        XCTAssertEqual(action, .handled, "Partial selection should continue composing remaining 'tianqi'")
        XCTAssertEqual(engine.currentSnapshot.committedPrefix, "今天")
        XCTAssertEqual(engine.currentSnapshot.rawInput, "tianqi")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "天气")

        // Commit remainder -> full phrase "今天天气" committed atomically!
        XCTAssertEqual(engine.handle(.space), .commit("今天天气"))
    }

    func testMixedChineseAndEnglishInputInChineseMode() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.scheme = .xiaohe

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        // 1. Uppercase starts English composition directly in Chinese mode (`Ca` -> `Cache`!)
        for ch in "Cac" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "Cache")
        XCTAssertEqual(engine.handle(.space), .commit("Cache"))

        // 2. Lowercase non-pinyin English word works seamlessly even in Xiaohe Shuangpin (`python` -> ` Python` after `Cache`!)
        for ch in "python" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        let topPython = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(topPython.lowercased(), "python")
        XCTAssertEqual(engine.handle(.space), .commit(" " + topPython))

        // 3. CamelCase started with lowercase (`mac` + `O` -> ` macOS` after `Python`!)
        for ch in "macO" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "macOS")
        XCTAssertEqual(engine.handle(.space), .commit(" macOS"))

        // 4. Task-context English identifier extraction (`lldb-rpc-server` -> typing `lld`)
        engine.syncSurroundingPrefix("我发现 lldb-rpc-server 内存很高，排查")
        for ch in "lld" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "lldb-rpc-server")
        XCTAssertEqual(engine.handle(.space), .commit(" lldb-rpc-server"))

        // 5. Task-context English acronym (`DES`) MUST NEVER hijack common Chinese syllable `de` -> `的`,
        //    while typing `De` (uppercase) or `des` (non-Chinese) still surfaces `DES` #1!
        engine.syncSurroundingPrefix("我们使用 DES 算法来加密这个重要")
        for ch in "de" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "的", "DES in context must NOT hijack `de` -> `的`")
        XCTAssertEqual(engine.handle(.space), .commit("的"))

        // Typing uppercase `De` explicitly selects `DES` #1!
        for ch in "De" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "DES")
        XCTAssertEqual(engine.handle(.escape), .handled)

        // Typing full `des` (not a clean Chinese word) selects `DES` #1!
        for ch in "des" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "DES")
        XCTAssertEqual(engine.handle(.escape), .handled)
    }

    func testAutoSpacingBetweenChineseAndEnglish() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.autoSpaceBetweenZhAndEn = true
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        // 1. Chinese -> English -> English -> Chinese -> Punctuation ("使用 Docker build 开发。")
        for ch in "shiyong" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("使用"))

        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Docker"))

        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" build"))

        for ch in "kaifa" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" 开发"))

        XCTAssertEqual(engine.handle(.character(".")), .commit("。"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "使用 Docker build 开发。")

        // 1b. Existing space between two English words MUST NOT insert a second space!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("Docker ")
        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("build"))

        // 2. English alphanumeric token (Qwen2.5) -> Chinese gets space, while bare digits (2026年) do NOT!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("支持 Qwen2.5")
        for ch in "moxing" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" 模型"))

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("2026")
        for ch in "nian" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("年"))

        // 3. Switching to English mode (Shift) right after Chinese auto-spaces only the 1st English letter
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("测试")
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertEqual(engine.handle(.character("A")), .commit(" A"))
        XCTAssertEqual(engine.handle(.character("P")), .passThrough)
        XCTAssertEqual(engine.handle(.character("I")), .passThrough)
        XCTAssertEqual(engine.contextStore.currentContextText(), "测试 API")

        // 4. Enter commits raw English with auto-space after Chinese
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // back to Chinese
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("运行")
        for ch in "mytool" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit(" mytool"))

        // 5. Start of a NEW line (after Enter, click/cursor move, or multiline sync ending in `\n`)
        //    MUST NEVER insert a leading space before English words (in either Chinese or English mode)!
        XCTAssertEqual(engine.handle(.enter), .passThrough) // newline after " mytool"
        for ch in "Code" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Code"), "English at start of new line must NOT have a leading space")

        // 5b. Clicking a new line / pressing Cmd+Left / Home resets auto-space boundary while keeping AI context!
        let ctxBeforeReset = engine.contextStore.currentContextText()
        engine.resetImmediateAutoSpaceBoundary()
        XCTAssertEqual(engine.contextStore.currentContextText(), ctxBeforeReset, "AI context must stay intact across line/cursor resets")
        for ch in "Swift" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Swift"), "English after cursor move / click to line start must NOT have a leading space")

        // 5c. English mode (via Shift) at start of new line after Chinese MUST NOT insert a leading space!
        engine.syncSurroundingPrefix("上一行中文\n")
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // enter English mode
        XCTAssertEqual(engine.handle(.character("h")), .passThrough, "English mode at start of new line must pass through without leading space")
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // back to Chinese mode

        // 5d. Arrow movement away from Chinese word resets auto-space boundary -> no stray leading space!
        engine.syncSurroundingPrefix("你好")
        XCTAssertEqual(engine.handle(.arrowUp), .passThrough)
        for ch in "Hello" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Hello"))

        // 5e. Backspacing back to start of line clears auto-space boundary -> no stray leading space!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("测")
        XCTAssertEqual(engine.handle(.backspace), .passThrough)
        for ch in "Test" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Test"))

        // 5f. Mid-word English continuations MUST NEVER insert a space inside a single English word:
        //     - 1-char prefix `T` + `est` / `ext` -> `Test` / `Text` (both Space & Enter, and after Chinese)
        //     - 2-char prefix `Te` + `st` -> `Test`
        //     - Backspacing into an existing English word (`Testing` -> Backspace x3 -> `Test` + `ed` -> `Tested`)
        //     - Synced cursor right after English letters (`syncSurroundingPrefix("T")` / `"Test"` + suffix)
        //     - Raw Enter suffix after a whole word (`Docker` + `s` via Enter -> `Dockers`)
        engine.clearCurrentTaskContext()
        _ = engine.handle(.character("T"))
        XCTAssertEqual(engine.handle(.space), .commit("T"))
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("est"), "T + est (Enter) must not insert space")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Test")

        engine.clearCurrentTaskContext()
        _ = engine.handle(.character("T"))
        XCTAssertEqual(engine.handle(.space), .commit("T"))
        for ch in "ext" { _ = engine.handle(.character(String(ch))) }
        let extSpaceCommit = engine.handle(.space)
        if case .commit(let committed) = extSpaceCommit {
            XCTAssertFalse(committed.hasPrefix(" "), "T + ext (Space) must not insert a leading space, got: \(committed)")
        } else {
            XCTFail("Expected commit on Space, got \(extSpaceCommit)")
        }

        engine.clearCurrentTaskContext()
        for ch in "Te" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("Te"))
        for ch in "st" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("st"), "Te + st must not insert space")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Test")

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("使用")
        _ = engine.handle(.character("T"))
        XCTAssertEqual(engine.handle(.space), .commit(" T"))
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("est"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "使用 Test")

        engine.clearCurrentTaskContext()
        for ch in "Testing" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Testing"))
        _ = engine.handle(.backspace)
        _ = engine.handle(.backspace)
        _ = engine.handle(.backspace)
        for ch in "ed" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("ed"), "Backspacing into English word then typing suffix must not insert space")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Tested")

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("T")
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("est"))

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("Test")
        for ch in "ing" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("ing"))

        engine.clearCurrentTaskContext()
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Docker"))
        _ = engine.handle(.character("s"))
        XCTAssertEqual(engine.handle(.enter), .commit("s"), "Raw Enter suffix after English word must not insert space")

        // 5g. Smart two-word boundary detection across separate candidate boxes (even with pre-keystroke host sync!):
        //     - TitleCase + TitleCase (`Test` + `Case` -> `Test Case`, `API` + `Server` -> `API Server`)
        //     - Dictionary two words (`Docker` + host sync + `build` -> `Docker build`)
        //     - Compound word in ONE box (`codebase`) stays joined; in TWO separate boxes (`code` + `base`) gets space!
        //     - 2-letter acronyms/words (`AI` + `Model` -> `AI Model`, `in` + `memory` -> `in memory`),
        //       while 2-letter prefix forming a single dict word (`in` + `put` -> `input`, `Te` + `st` -> `Test`) stays joined!
        //     - Enter commits NEVER insert English-to-English space (`Test`↵ + `Case`↵ -> `TestCase`, `Docker`↵ + `build`↵ -> `Dockerbuild`)
        engine.clearCurrentTaskContext()
        for ch in "Test" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Test"))
        engine.syncSurroundingPrefix("Test") // simulates SmartPinyinController pre-keystroke host sync
        for ch in "Case" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Case"), "Two separate TitleCase words must auto-space even after host sync")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Test Case")

        engine.clearCurrentTaskContext()
        for ch in "API" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("API"))
        engine.syncSurroundingPrefix("API")
        for ch in "Server" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Server"))

        engine.clearCurrentTaskContext()
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Docker"))
        engine.syncSurroundingPrefix("Docker")
        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" build"), "Two dictionary words must auto-space even after host sync")

        // Compound word: 1 box -> joined (`Keyboard`), 2 boxes -> spaced (`Key board`)
        engine.clearCurrentTaskContext()
        for ch in "Keyboard" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Keyboard"))

        engine.clearCurrentTaskContext()
        for ch in "Key" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Key"))
        for ch in "board" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" board"), "Two separate candidate boxes for compound parts must auto-space")

        // 2-letter word / acronym boundaries
        engine.clearCurrentTaskContext()
        for ch in "AI" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("AI"))
        for ch in "Model" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Model"))

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("in")
        for ch in "memory" { _ = engine.handle(.character(String(ch))) }
        let memCommit = engine.handle(.space)
        if case .commit(let committed) = memCommit {
            XCTAssertEqual(committed.lowercased(), " memory", "'in' + 'memory' should auto-space")
        } else {
            XCTFail("Expected commit for memory, got \(memCommit)")
        }

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("re")
        for ch in "act" { _ = engine.handle(.character(String(ch))) }
        let actCommit = engine.handle(.space)
        if case .commit(let committed) = actCommit {
            XCTAssertFalse(committed.hasPrefix(" "), "2-letter 're' + 'act' (=react) must not insert space, got: \(committed)")
        } else {
            XCTFail("Expected commit for act, got \(actCommit)")
        }

        // Enter commit NEVER inserts English-to-English space
        engine.clearCurrentTaskContext()
        for ch in "Test" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("Test"))
        for ch in "Case" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("Case"), "Enter commit must not insert English-to-English space")
        XCTAssertEqual(engine.contextStore.currentContextText(), "TestCase")

        // 5. Existing space before cursor MUST NEVER produce a double space (even after surrounding-prefix redaction!)
        let redactedPrefixZh = SensitiveTextRedactor.redactPreservingBoundary("使用 ")
        XCTAssertEqual(redactedPrefixZh, "使用 ")
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix(redactedPrefixZh)
        for ch in "Swift" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Swift"), "Existing space after Chinese must NOT insert a second space")

        let redactedPrefixEn = SensitiveTextRedactor.redactPreservingBoundary("Swift ")
        XCTAssertEqual(redactedPrefixEn, "Swift ")
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix(redactedPrefixEn)
        for ch in "kaifa" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("开发"), "Existing space after English must NOT insert a second space")

        // Verify redactPreservingBoundary still scrubs secrets while keeping trailing space
        let scrubbedWithSpace = SensitiveTextRedactor.redactPreservingBoundary("测试密码：MySecret99 ")
        XCTAssertFalse(scrubbedWithSpace.contains("MySecret99"))
        XCTAssertTrue(scrubbedWithSpace.hasSuffix(" "))

        // 6. Turning setting OFF disables auto-spacing completely
        engine.settings.autoSpaceBetweenZhAndEn = false
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("使用")
        for ch in "Swift" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Swift"))
    }

    func testRapidTypingBurstLatencyAndSingleEmitPerKeystroke() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        var emitCount = 0
        engine.onStateChanged = { _ in emitCount += 1 }

        // Measure 38 consecutive fast keystrokes across Full Pinyin + single-letter 's' + Xiaohe
        let burstFull = "sjintiantianqihenhao"
        let burstXiaohe = "svswfuurufaxnheulpb"

        let t0 = CFAbsoluteTimeGetCurrent()
        for ch in burstFull {
            _ = engine.handle(.character(String(ch)))
        }
        engine.cancelComposition()
        engine.setScheme(.xiaohe)
        emitCount = 0
        for ch in burstXiaohe {
            _ = engine.handle(.character(String(ch)))
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let totalKeys = burstFull.count + burstXiaohe.count
        let avgMs = elapsedMs / Double(totalKeys)
        print(String(format: "[perf] %d rapid keystrokes in %.2f ms (avg %.3f ms/keystroke)", totalKeys, elapsedMs, avgMs))

        // Exactly ONE UI state emit per keystroke (no double-render thrashing!)
        XCTAssertEqual(emitCount, burstXiaohe.count)
        // Average keystroke processing must stay well under 3ms
        XCTAssertLessThan(avgMs, 3.0)
    }

    func testUserHistorySQLiteCapacityPruningAndCompaction() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("smartpinyin_db_cap_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbPath = tmpDir.appendingPathComponent("user_history.sqlite").path
        let store = LexiconStore(
            lexiconPath: nil,
            userDBPath: dbPath,
            maxUserWordEntries: 50,
            maxUserDBSizeBytes: 512 * 1024,
            pruneCheckInterval: 10
        )

        // Record 10 favorite high-frequency words (count = 5)
        for i in 0..<10 {
            let word = "FavWord\(i)"
            for _ in 0..<5 {
                store.recordUsage(word: word, pinyin: word.lowercased())
            }
        }
        // Record 120 one-off words (count = 1) — should trigger LFU+LRU pruning automatically!
        for i in 0..<120 {
            let word = "OneOff\(i)"
            store.recordUsage(word: word, pinyin: word.lowercased())
        }

        let stats = store.compactUserDB()
        XCTAssertLessThanOrEqual(stats.rowCount, 50, "Expected automatic pruning to enforce maxUserWordEntries=50")
        XCTAssertLessThan(stats.totalDiskBytes, 512 * 1024, "Expected total DB+WAL size under hard cap")
        XCTAssertEqual(stats.walFileBytes, 0, "Expected WAL truncated cleanly after compaction")

        // Verify high-frequency favorites survived eviction!
        let fav0 = store.lookupEnglish(prefix: "favword0", limit: 5).map(\.word)
        XCTAssertTrue(fav0.contains("FavWord0"), "High-frequency favorite word must survive LFU+LRU pruning")
    }

    func testCandidateCompletenessAndCleanSingleCharRanking() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        // 1. High-homophone syllable `yi`: must enumerate > 150 chars (not cut off at 24!)
        //    and keep common chars like 医/艺/椅/蚁/疑/遗 without archaic junk (也/它/听) in top 20!
        for ch in "yi" { _ = engine.handle(.character(String(ch))) }
        let yiTexts = engine.currentSnapshot.candidates.map(\.text)
        XCTAssertGreaterThan(yiTexts.count, 150, "Expected complete homophone list for 'yi', got \(yiTexts.count)")
        for expected in ["一", "以", "已", "意", "义", "医", "艺", "疑", "遗", "椅", "蚁", "仪", "宜", "亿"] {
            XCTAssertTrue(yiTexts.contains(expected), "Missing common char '\(expected)' for 'yi'")
        }
        let yiTop20 = Set(yiTexts.prefix(20))
        for archaicJunk in ["也", "它", "听", "射", "印"] {
            XCTAssertFalse(yiTop20.contains(archaicJunk), "Archaic reading '\(archaicJunk)' polluted top 20 of 'yi': \(yiTexts.prefix(20))")
        }

        // 2. High-homophone syllable `shi` in Xiaohe Shuangpin (`ui`)
        engine.cancelComposition()
        engine.setScheme(.xiaohe)
        for ch in "ui" { _ = engine.handle(.character(String(ch))) }
        let shiTexts = engine.currentSnapshot.candidates.map(\.text)
        XCTAssertGreaterThan(shiTexts.count, 90, "Expected complete homophone list for Xiaohe 'ui' (shi), got \(shiTexts.count)")
        for expected in ["是", "时", "事", "市", "实", "视", "试", "识", "释", "饰", "誓", "逝"] {
            XCTAssertTrue(shiTexts.contains(expected), "Missing common char '\(expected)' for 'shi'")
        }
        XCTAssertFalse(Set(shiTexts.prefix(20)).contains("提"), "Archaic '提' should not pollute top 20 of 'shi'")

        // 3. Compound-heavy single characters (e.g. 咖/啡/玻/璃/蝴/蜘/尴/尬) must appear cleanly!
        let checks: [(String, String)] = [("ka", "咖"), ("fw", "啡"), ("bo", "玻"), ("li", "璃"), ("hu", "蝴"), ("vi", "蜘"), ("gj", "尴"), ("ga", "尬")]
        for (xiaoheCode, ch) in checks {
            engine.cancelComposition()
            for k in xiaoheCode { _ = engine.handle(.character(String(k))) }
            let cands = engine.currentSnapshot.candidates.map(\.text)
            XCTAssertTrue(cands.prefix(90).contains(ch), "Expected '\(ch)' in top 90 for Xiaohe '\(xiaoheCode)', got \(cands.prefix(15))")
        }
    }

    func testSensitiveTextRedactorAndPasswordProtection() {
        // 1. Blocked security/password manager apps
        XCTAssertTrue(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.apple.keychainaccess"))
        XCTAssertTrue(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.apple.Passwords"))
        XCTAssertTrue(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.1password.1password"))
        XCTAssertTrue(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.bitwarden.desktop"))
        XCTAssertFalse(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.electron.lark"))
        XCTAssertFalse(SensitiveTextRedactor.isBlockedApplication(bundleId: "com.tencent.xinWeChat"))

        // 2. Secure / password AX elements rejected
        XCTAssertTrue(SensitiveTextRedactor.isSensitiveElement(
            role: "AXTextField", subrole: "AXSecureTextField", title: nil, description: nil, placeholder: nil
        ))
        XCTAssertTrue(SensitiveTextRedactor.isSensitiveElement(
            role: "AXTextField", subrole: nil, title: nil, description: "请输入支付密码", placeholder: nil
        ))
        XCTAssertTrue(SensitiveTextRedactor.isSensitiveElement(
            role: "AXTextField", subrole: nil, title: nil, description: nil, placeholder: "Enter verification code"
        ))
        XCTAssertFalse(SensitiveTextRedactor.isSensitiveElement(
            role: "AXTextArea", subrole: nil, title: "输入消息", description: "发给 产品讨论群", placeholder: nil
        ))

        // 3. Private keys completely dropped
        XCTAssertNil(SensitiveTextRedactor.redact("-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA"))

        // 4. API keys, tokens, passwords, OTPs, IDs, bank cards scrubbed while keeping benign surrounding chat!
        let mixed = "测试环境密码：MyS3cret!23，token=ghp_1234567890abcdefghij123456，sk-proj-abcdefghijklmnop123456，验证码是 839201，登录验证码：456789，卡号 6222021234567890123，明天下午开会"
        let scrubbed = SensitiveTextRedactor.redact(mixed) ?? ""
        XCTAssertFalse(scrubbed.contains("MyS3cret"), "Password must be redacted: \(scrubbed)")
        XCTAssertFalse(scrubbed.contains("ghp_"), "GitHub token must be redacted: \(scrubbed)")
        XCTAssertFalse(scrubbed.contains("sk-proj-"), "OpenAI key must be redacted: \(scrubbed)")
        XCTAssertFalse(scrubbed.contains("839201"), "OTP code must be redacted: \(scrubbed)")
        XCTAssertFalse(scrubbed.contains("456789"), "No-space OTP code must be redacted: \(scrubbed)")
        XCTAssertFalse(scrubbed.contains("6222021234567890123"), "Bank card must be redacted: \(scrubbed)")
        XCTAssertTrue(scrubbed.contains("明天下午开会"), "Normal chat text should survive: \(scrubbed)")

        // 5. Normal Chinese + English chat passes through untouched
        let normal = "今天下午三点评审一下本地输入法的新版本发布排期，帮我 review 一下 PR"
        XCTAssertEqual(SensitiveTextRedactor.redact(normal), normal)
    }

    func testChatBackgroundContextAndSecureFieldLockdown() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )

        engine.activateTask(id: "com.electron.lark", title: "Lark")
        let chatSnap = WindowContextSnapshot(
            bundleId: "com.electron.lark",
            isSecureInput: false,
            focusedInputPrefix: "好的，我马上",
            chatBackgroundContext: "[产品需求群] 今天下午三点评审发布排期 | 小鹤双拼测完了吗？",
            windowTitle: "产品需求群"
        )
        engine.applyWindowContext(chatSnap, hasIMKitSurroundingText: false)
        XCTAssertFalse(engine.isInSecureField)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Applying window context must stay silent without popping up")
        let combined = engine.contextStore.combinedLLMContext()
        XCTAssertTrue(combined.contains("小鹤双拼测完了吗"))
        XCTAssertTrue(combined.hasSuffix("好的，我马上"))

        // Switching to a password field immediately wipes background & blocks context retention
        engine.applyWindowContext(.secureBlocked(bundleId: "com.electron.lark"), hasIMKitSurroundingText: false)
        XCTAssertTrue(engine.isInSecureField)
        XCTAssertEqual(engine.contextStore.currentWindowBackground(), "")
        let beforeSecure = engine.contextStore.currentContextText()
        // Typing in English mode inside a secure field must NOT retain anything in contextStore!
        engine.setChineseMode(false)
        _ = engine.handle(.character("s"))
        _ = engine.handle(.character("e"))
        _ = engine.handle(.character("c"))
        XCTAssertEqual(engine.contextStore.currentContextText(), beforeSecure)
    }

    // MARK: - 5.5 Backward-Compatible Settings Decoding

    func testBackwardCompatibleSettingsDecoding() throws {
        // Legacy JSON saved before anti-occlusion fields existed must decode cleanly with new defaults
        let legacyJSON = """
        {"scheme":"xiaohe","theme":"minimal_dark","pageSize":7,"enableLLMPrediction":true}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SmartPinyinSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.scheme, .xiaohe)
        XCTAssertEqual(decoded.theme, .minimalDark)
        XCTAssertEqual(decoded.pageSize, 7)
        XCTAssertEqual(decoded.candidatePositionMode, .smartFollowCaret)
        XCTAssertEqual(decoded.candidateOpacity, 0.76, accuracy: 0.001)
        XCTAssertTrue(decoded.useFrostedGlass)
        XCTAssertTrue(decoded.compactCandidateBar)
        XCTAssertEqual(decoded.autoHideRecommendSeconds, 4.0, accuracy: 0.001)
        XCTAssertEqual(CandidatePositionMode.smartFollowCaret.next(), .avoidActiveWindow)
        XCTAssertEqual(CandidatePositionMode.avoidActiveWindow.next(), .bottomDocked)
        XCTAssertEqual(CandidatePositionMode.bottomDocked.next(), .smartFollowCaret)
    }

    // MARK: - 6. Live End-to-End IPC Test (Swift InputEngine <-> Offline MLX LLM Daemon)

    func testEndToEndLiveUnixSocketLLMIntegration() async throws {
        guard let sockPath = ProcessInfo.processInfo.environment["SMART_PINYIN_E2E_SOCKET"],
              !sockPath.isEmpty else {
            throw XCTSkip("Set SMART_PINYIN_E2E_SOCKET to run live Swift <-> MLX daemon E2E test")
        }

        let client = LLMClient(socketPath: sockPath)
        let pong = await client.ping(timeoutSec: 2.0)
        XCTAssertNotNil(pong, "Expected live MLX daemon at \(sockPath)")
        XCTAssertEqual(pong?.ok, true)
        XCTAssertEqual(pong?.offline, true)
        XCTAssertGreaterThan(pong?.vocabIndexed ?? 0, 15_000)

        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = true
        settings.enableNextInputPrediction = true
        settings.llmSocketPath = sockPath

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            llmClient: client,
            settings: settings,
            persistSettings: false
        )

        // Scenario 0: Focusing/switching to a task or moving cursor MUST stay silent (no unwanted popup)!
        engine.activateTask(
            id: "e2e_autorec",
            title: "AutoRec",
            initialContext: "今天下午三点我们开个产品评审会，主要确认下个版本的发布排期和开始"
        )
        engine.syncSurroundingPrefix("今天下午三点我们开个产品评审会，主要确认下个版本的发布排期和开始")
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Focus or cursor placement must never pop up recommendations")

        // Typing & committing a word actively DOES trigger auto-recommendation!
        engine.setScheme(.fullPinyin)
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "时间")
        XCTAssertEqual(engine.handle(.space), .commit("时间"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertFalse(engine.currentSnapshot.autoRecommendations.isEmpty)
        let firstRec = engine.currentSnapshot.autoRecommendations[0].text
        // Default accept key is `.leftCommand` (`左⌘`): `.acceptRecommend` commits the highlighted AI continuation!
        XCTAssertEqual(engine.settings.recommendAcceptKey, .leftCommand)
        XCTAssertEqual(engine.settings.effectiveAcceptKeyCode, 0x37)
        XCTAssertEqual(engine.settings.effectiveAcceptKeyBadge, "左⌘")
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit(firstRec))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertFalse(engine.currentSnapshot.autoRecommendations.isEmpty)

        // Scenario A: Task 1 (schedule context) + Full Pinyin `shijian` -> expects `时间` #1
        engine.activateTask(id: "e2e_schedule", title: "Schedule", initialContext: "明天会议的具体安排和开始")
        engine.setScheme(.fullPinyin)
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(engine.currentSnapshot.llmStatus.connected)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "时间")

        // Scenario B: Task 2 (engineering context) + SAME Full Pinyin `shijian` -> expects `实践` #1!
        engine.activateTask(id: "e2e_engineering", title: "Engineering", initialContext: "理论必须结合工程落地与最佳")
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "实践")

        // Scenario C: Task 3 (IME context) + Xiaohe Shuangpin `ulpb` (`shuang'pin`) -> expects `双拼` #1!
        engine.activateTask(id: "e2e_xiaohe", title: "IME Dev", initialContext: "我正在用本地大模型开发一个中文拼音输入法，支持小鹤")
        engine.setScheme(.xiaohe)
        for ch in "ulpb" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.preeditDisplay, "ul pb")
        XCTAssertEqual(engine.currentSnapshot.secondaryHint, "shuang'pin")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "双拼")

        // Commit `双拼`, then test automatic Zero-Pinyin Next-Input Prediction + Tab accept!
        XCTAssertEqual(engine.handle(.space), .commit("双拼"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertFalse(engine.currentSnapshot.candidates.isEmpty, "Expected next-input predictions after commit")
        engine.settings.recommendAcceptKey = .tab
        let topPredicted = engine.currentSnapshot.candidates[0].text
        XCTAssertEqual(engine.handle(.tab), .commit(topPredicted))

        // Scenario D: Pressing ESC cancels in-flight & visible recommendations AND suppresses re-popup!
        // Immediately after Tab commit, an async next-prediction is in-flight; press ESC right away!
        let escAction = engine.handle(.escape)
        XCTAssertEqual(escAction, .handled)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        // Wait past LLM inference latency — panel MUST stay hidden!
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "ESC must prevent in-flight LLM response from re-popping panel")

        // Repeated focus/sync/settings updates on the SAME context MUST NOT re-pop panel!
        let sameCtx = engine.contextStore.currentContextText()
        engine.syncSurroundingPrefix(sameCtx, triggerAutoRecommend: true)
        engine.activateTask(id: "e2e_xiaohe", title: "IME Dev")
        engine.settings.candidateOpacity = 0.70
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Same-context focus/sync/settings must stay hidden after ESC")

        // Typing a new character resumes normal composing immediately
        XCTAssertEqual(engine.handle(.character("n")), .handled)
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.handle(.escape), .handled)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // Scenario E: Mixed Chinese + English LLM prediction (`cache` in memory optimization context!)
        engine.activateTask(id: "e2e_bilingual", title: "Bilingual", initialContext: "请帮我优化一下系统的内存和")
        engine.setScheme(.fullPinyin)
        for ch in "cache" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text.lowercased(), "cache")

        // Scenario F: Chat-area background context improves prediction even when the input box itself is empty!
        engine.activateTask(id: "e2e_chat_bg", title: "Lark")
        engine.applyWindowContext(
            WindowContextSnapshot(
                bundleId: "e2e_chat_bg",
                isSecureInput: false,
                focusedInputPrefix: nil,
                chatBackgroundContext: "[工程实践群] 这套方案一定要结合理论和实际工程落地，整理一份最佳",
                windowTitle: "工程实践群"
            ),
            hasIMKitSurroundingText: false
        )
        engine.setScheme(.fullPinyin)
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "实践")

        // Scenario G: Punctuation, Space, Enter, and special characters immediately hide panel and NEVER trigger recommendations!
        // 1) Committing with Chinese punctuation `,` (`，`) must stay hidden
        XCTAssertEqual(engine.handle(.character(",")), .commit("实践，"))
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Punctuation commit must hide candidate bar without recommending")

        // 2) Typing a word -> Space commits -> nextPredict pops up -> typing `.` (`。`), Space, or Enter immediately hides and stays hidden!
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertEqual(engine.handle(.character(".")), .commit("。"))
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Standalone punctuation must dismiss and not re-recommend")

        // 3) Enter immediately after committing cancels any in-flight recommendation too
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        XCTAssertEqual(engine.handle(.enter), .passThrough)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Enter must cancel in-flight recommendations")

        // 4) Space immediately after committing cancels any in-flight recommendation too
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        XCTAssertEqual(engine.handle(.space), .passThrough)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Space must cancel in-flight recommendations")

        // Scenario H: Custom accept key (Right Command `右⌘`) accepts via `.acceptRecommend` while freeing up `Tab`!
        engine.settings.recommendAcceptKey = .rightCommand
        XCTAssertEqual(engine.settings.effectiveAcceptKeyCode, 0x36)
        XCTAssertTrue(engine.settings.effectiveAcceptKeyIsModifier)
        XCTAssertEqual(engine.settings.effectiveAcceptKeyBadge, "右⌘")

        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        let expectedFirst = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(engine.handle(.space), .commit(expectedFirst))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        let recForRightCmd = engine.currentSnapshot.autoRecommendations[0].text
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit(recForRightCmd))

        // After committing, wait for next recommendation and verify Tab now passes through instead of hijacking!
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertEqual(engine.handle(.tab), .passThrough, "Tab must pass through when accept key is set to Right Command")
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // Scenario I: Panel auto-hide callback (`markPanelAutoHidden`) syncs engine state to `.hidden`
        // so typing digits (`1`..`5`) never commits an invisible recommendation!
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        engine.markPanelAutoHidden()
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertEqual(engine.handle(.character("1")), .passThrough, "After panel auto-hides, digit 1 must pass through instead of committing invisible text")

        // Scenario J: Cursor leaving original position (arrowLeft / arrowRight in `.nextPredict`,
        // and system click-away `commitCurrentCompositionWithoutNextPredict()`) dismisses panel & never re-pops!
        engine.settings.recommendAcceptKey = .leftCommand
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertEqual(engine.handle(.arrowLeft), .passThrough, "Left arrow in nextPredict must move cursor and dismiss bar")
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertEqual(engine.handle(.arrowRight), .passThrough, "Right arrow in nextPredict (when acceptKey != rightArrow) must move cursor and dismiss bar")
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // Click-away forced commit during composition must commit cleanly WITHOUT spawning a delayed AI popup!
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.commitCurrentCompositionWithoutNextPredict(), .commit("你好"))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Click-away commitComposition must NOT pop up AI recommendations at old cursor")
    }

    func testPolyphoneAndCalibratedUserBoostFrequency() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let tmpUserDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_freq_test_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tmpUserDB) }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: tmpUserDB)

        // 1. Secondary readings of ultra-frequent polyphones must NEVER displace primary everyday characters
        let shuiTop = store.lookupExact(syllables: ["shui"], limit: 5).map(\.word)
        XCTAssertTrue(shuiTop.prefix(2).contains("水") && shuiTop.prefix(2).contains("谁"), "shui top2 should be 水/谁, got \(shuiTop)")
        XCTAssertFalse(shuiTop.prefix(3).contains("说"), "说(shui) must not crowd top 3 of shui: \(shuiTop)")

        let huoTop = store.lookupExact(syllables: ["huo"], limit: 5).map(\.word)
        XCTAssertTrue(huoTop.prefix(3).contains("或") && huoTop.prefix(3).contains("活"), "huo top3 should contain 或/活, got \(huoTop)")
        XCTAssertFalse(huoTop.prefix(3).contains("和"), "和(huo) must not crowd top 3 of huo: \(huoTop)")

        let daiTop = store.lookupExact(syllables: ["dai"], limit: 5).map(\.word)
        XCTAssertTrue(daiTop.prefix(2).contains("带") && daiTop.prefix(2).contains("代"), "dai top2 should be 带/代, got \(daiTop)")
        XCTAssertFalse(daiTop.prefix(3).contains("大"), "大(dai) must not crowd top 3 of dai: \(daiTop)")

        let diTop = store.lookupExact(syllables: ["di"], limit: 5).map(\.word)
        XCTAssertTrue(diTop.prefix(2).contains("地") && diTop.prefix(2).contains("第"), "di top2 should be 地/第, got \(diTop)")
        XCTAssertFalse(diTop.prefix(3).contains("的"), "的(di) must not crowd top 3 of di: \(diTop)")

        let liaoTop = store.lookupExact(syllables: ["liao"], limit: 5).map(\.word)
        XCTAssertTrue(liaoTop.prefix(2).contains("聊") && liaoTop.prefix(2).contains("料"), "liao top2 should be 聊/料, got \(liaoTop)")

        let changTop = store.lookupExact(syllables: ["chang"], limit: 5).map(\.word)
        XCTAssertTrue(changTop.prefix(2).contains("长") && changTop.prefix(2).contains("常"), "chang top2 should be 长/常, got \(changTop)")

        // 2. One-off commit of `江` (`count == 1`) must NOT outrank everyday `就/家/几/机` on single-letter `j`
        //    and must NOT earn the `常用` (`isUserWord`) badge until committed >= 3 times!
        store.recordUsage(word: "江", pinyin: "jiang")
        let jSpan = [PinyinSpan(syllable: "j", isComplete: false, start: 0, length: 1)]
        let jResults = store.lookupFlexible(spans: jSpan, limit: 10)
        XCTAssertEqual(jResults.first?.word, "就", "就 should stay #1 on single-letter j after 1-off commit of 江, got \(jResults.map(\.word))")
        let jiangOneOff = jResults.first(where: { $0.word == "江" })
        XCTAssertNil(jiangOneOff, "1-off 江 should not jump into top 10 of single-letter j: \(jResults.map(\.word))")

        let jiangEntries1 = store.lookupExact(syllables: ["jiang"], limit: 5)
        XCTAssertFalse(jiangEntries1.first(where: { $0.word == "江" })?.isUserWord ?? true, "count == 1 must not be tagged 常用")

        // After committing 3+ times, `江` earns the `常用` badge and rises on `jiang`
        store.recordUsage(word: "江", pinyin: "jiang")
        store.recordUsage(word: "江", pinyin: "jiang")
        let jiangEntries3 = store.lookupExact(syllables: ["jiang"], limit: 5)
        XCTAssertTrue(jiangEntries3.first(where: { $0.word == "江" })?.isUserWord ?? false, "count >= 3 should be tagged 常用")

        // 3. Offline English lexicon must prioritize modern words (`code`, `codes`, `coder`, `codebase`, `codec`)
        //    and NEVER contain 1934 archaic fossils like `codeclination`, `codecree`, `codelight`!
        let enCode = store.lookupEnglish(prefix: "code", limit: 10).map { $0.word.lowercased() }
        XCTAssertEqual(enCode.first, "code")
        XCTAssertTrue(enCode.contains("codes") && enCode.contains("coder") && enCode.contains("codebase"),
                      "Expected modern code* completions, got \(enCode)")
        for archaic in ["codeclination", "codecree", "codelight", "coderive"] {
            XCTAssertFalse(enCode.contains(archaic), "Archaic fossil \(archaic) must not appear in english_words: \(enCode)")
        }
    }

    // MARK: - 6. Delayed Survival-Confirmed Learning, Backspace Rollback, Calibration & Right-Click Delete

    func testDelayedLearningAndBackspaceRollback() {
        let tmpUserDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_rollback_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tmpUserDB) }

        let store = LexiconStore(lexiconPath: nil, userDBPath: tmpUserDB)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        var fakeClock: TimeInterval = 100.0
        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.learningConfirmDelaySeconds = 4.0
        engine.rollbackWindowSeconds = 8.0
        engine.nowProvider = { fakeClock }
        engine.activateTask(id: "rollback_test")

        // 1. Typing & committing a word does NOT write immediately to user_words (stays pending)
        for ch in "shurufa" { _ = engine.handle(.character(String(ch))) }
        let commit1 = engine.handle(.space)
        XCTAssertEqual(commit1, .commit("输入法"))
        XCTAssertEqual(engine.pendingLearningCount, 1)
        XCTAssertEqual(store.userDBStats().rowCount, 0, "Must wait for survival confirmation before writing to user_words")

        // 2. Immediately deleting all 3 chars via Backspace within 8s cancels learning completely (0 pollution!)
        fakeClock += 1.0
        XCTAssertEqual(engine.handle(.backspace), .passThrough)
        XCTAssertEqual(engine.handle(.backspace), .passThrough)
        XCTAssertEqual(engine.handle(.backspace), .passThrough)
        XCTAssertEqual(engine.pendingLearningCount, 0)
        engine.flushPendingLearningsIfSurvived()
        XCTAssertEqual(store.userDBStats().rowCount, 0, "Backspaced typo must NEVER be written to user_words")

        // 3. Backspace rollback restores the word to its default non-prioritized state WITHOUT extra punishment:
        //    A naturally #1 default lexicon word ("你好") keeps its default rank #1 (never banished to tail!).
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        let topNihao = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(topNihao, "你好")
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        fakeClock += 0.5
        _ = engine.handle(.backspace)
        _ = engine.handle(.backspace)
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(
            engine.currentSnapshot.candidates.first?.text,
            "你好",
            "Backspacing a default #1 word must restore default rank without extra punishment: \(engine.currentSnapshot.candidates.prefix(5).map(\.text))"
        )
        _ = engine.handle(.escape)

        // 4. Surviving commit followed by punctuation immediately confirms into user_words!
        fakeClock += 10.0
        for ch in "shurufa" { _ = engine.handle(.character(String(ch))) }
        // Select "输入法" (even if previously suppressed, explicit survival confirms it!)
        let idxSrf = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "输入法" }) ?? 0
        XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: idxSrf), .commit("输入法"))
        XCTAssertEqual(store.userDBStats().rowCount, 0, "Still pending before confirmation signal")
        // Follow with Chinese comma -> confirms survival immediately!
        XCTAssertEqual(engine.handle(.character(",")), .commit("，"))
        XCTAssertEqual(engine.pendingLearningCount, 0)
        XCTAssertEqual(store.userDBStats().rowCount, 1, "Survived commit followed by punctuation must persist to user_words")

        // 5. Partial mid-composition selection undone via Backspace must NEVER pollute user_words!
        for ch in "jintiantianqi" { _ = engine.handle(.character(String(ch))) }
        if let partialIdx = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "今天" && $0.consumedInputLength < 13 }) {
            let pageOffset = partialIdx % engine.currentSnapshot.pageSize
            if partialIdx < engine.currentSnapshot.pageSize {
                _ = engine.selectCandidateOnCurrentPage(pageOffset: pageOffset)
                // Undo back into rawInput and cancel
                _ = engine.handle(.backspace)
                _ = engine.handle(.escape)
                engine.flushPendingLearningsIfSurvived()
                let hasJintian = store.listUserWords(search: "今天").contains(where: { $0.word == "今天" })
                XCTAssertFalse(hasJintian, "Mid-composition partial selection undone via Backspace must NOT write to user_words")
            }
        }

        // 6. Existing historical typo in user_words (count=2) gets automatically demoted/purged when committed & deleted!
        store.recordUsage(word: "输人", pinyin: "shu'ren")
        store.recordUsage(word: "输人", pinyin: "shu'ren")
        XCTAssertEqual(store.listUserWords(search: "输人").first?.count, 2)
        // Simulate committing "输人" and deleting it via Cmd+Z + host sync confirming it disappeared
        for ch in "shuren" { _ = engine.handle(.character(String(ch))) }
        if let idxTypo = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "输人" }),
           idxTypo < engine.currentSnapshot.pageSize {
            XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: idxTypo), .commit("输人"))
            fakeClock += 0.8
            engine.noteHostDestructiveEdit(.undo)
            engine.syncSurroundingPrefix("输入法，") // "输人" is gone after Cmd+Z!
            XCTAssertTrue(store.listUserWords(search: "输人").isEmpty, "2-count typo rejected once (2 - 2 = 0) must be purged from user_words")
        }

        // 7. A novel user-boosted phrase (count=5) loses its user priority immediately on backspace rollback
        //    so the natural default lexicon word ("你好") reclaims #1 cleanly.
        for _ in 0..<5 { store.recordUsage(word: "你号", pinyin: "ni'hao") }
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        if let idx = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "你号" }),
           idx < engine.currentSnapshot.pageSize {
            XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: idx), .commit("你号"))
            fakeClock += 0.5
            _ = engine.handle(.backspace)
            _ = engine.handle(.backspace)
            for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
            XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "你好")
            XCTAssertFalse(engine.currentSnapshot.candidates.contains(where: { $0.text == "你号" }), "Novel user-only word should lose priority during cooldown")
            _ = engine.handle(.escape)
        }
    }

    func testNovelWordPromotionThresholdRecencyDecayAndEnglishCalibration() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let tmpUserDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_novel_test_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tmpUserDB) }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: tmpUserDB)

        // 1. Novel Chinese word NOT in base lexicon (`输入发` for `shu'ru'fa`):
        //    After 1 survival, it is probationary and MUST NOT hijack #1 from `输入法`!
        store.recordUsage(word: "输入发", pinyin: "shu'ru'fa")
        let segs = FullPinyinParser.segment("shurufa", maxPaths: 2)
        let cands1 = store.generateCandidates(segmentations: segs, rawInputLength: 7)
        XCTAssertEqual(cands1.first?.text, "输入法", "1-time novel typo must never hijack #1 from 输入法: \(cands1.prefix(5).map(\.text))")
        let lookup1 = store.lookupExact(syllables: ["shu", "ru", "fa"], limit: 10)
        XCTAssertTrue(lookup1.first(where: { $0.word == "输入发" })?.isNovelProbationary ?? false, "1-time novel word must be probationary")

        // After 2nd confirmed survival, legitimate novel term promotes out of probationary tier
        store.recordUsage(word: "输入发", pinyin: "shu'ru'fa")
        let lookup2 = store.lookupExact(syllables: ["shu", "ru", "fa"], limit: 10)
        XCTAssertFalse(lookup2.first(where: { $0.word == "输入发" })?.isNovelProbationary ?? true, "2-time novel word should graduate from probation")

        // 2. English user history calibration: 1-time typo (`codexyz`) must NOT become `常用` or beat `code`!
        store.recordUsage(word: "codexyz", pinyin: "codexyz")
        let en1 = store.lookupEnglish(prefix: "code", limit: 10)
        XCTAssertEqual(en1.first?.word.lowercased(), "code", "1-time novel English typo must not beat 'code': \(en1.map(\.word))")
        if let typoEntry = en1.first(where: { $0.word == "codexyz" }) {
            XCTAssertFalse(typoEntry.isUserWord, "count == 1 English word must NOT be tagged 常用")
            XCTAssertTrue(typoEntry.isNovelProbationary, "1-time novel English word must be probationary")
        }

        // Known English word committed once (`codes`) also must NOT be tagged `常用` until count >= 3
        store.recordUsage(word: "codes", pinyin: "codes")
        let enKnown1 = store.lookupEnglish(prefix: "codes", limit: 5)
        XCTAssertFalse(enKnown1.first(where: { $0.word.lowercased() == "codes" })?.isUserWord ?? true, "count == 1 known English word must NOT be tagged 常用")

        // 3. Recency decay math check (45-day half-life, 0.25 floor)
        let now = Date().timeIntervalSince1970
        let effFresh = LexiconStore.effectiveUserCount(count: 4, lastUsed: now, rejectCount: 0, now: now)
        let eff45d = LexiconStore.effectiveUserCount(count: 4, lastUsed: now - 45 * 86_400, rejectCount: 0, now: now)
        let eff180d = LexiconStore.effectiveUserCount(count: 20, lastUsed: now - 180 * 86_400, rejectCount: 0, now: now)
        XCTAssertEqual(effFresh, 4.0, accuracy: 0.01)
        XCTAssertEqual(eff45d, 2.0, accuracy: 0.05)
        XCTAssertEqual(eff180d, 5.0, accuracy: 0.05, "Long-term high-frequency favorite should floor at 0.25 decay")
    }

    func testRightClickDeleteCandidateAndBulkPrune() {
        let tmpUserDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_rightclick_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tmpUserDB) }

        let store = LexiconStore(lexiconPath: nil, userDBPath: tmpUserDB)
        // Seed a persistent annoying custom typo with count=5 (marked `常用`!)
        for _ in 0..<5 {
            store.recordUsage(word: "你好呀错", pinyin: "ni'hao")
        }
        // Also seed a 1-time entry to verify bulk prune
        store.recordUsage(word: "临时错词", pinyin: "lin'shi")

        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "rightclick_test")

        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        let beforeList = engine.currentSnapshot.visibleCandidates.map(\.text)
        guard let badOffset = beforeList.firstIndex(of: "你好呀错") else {
            XCTFail("Expected seeded user word '你好呀错' in visible candidates, got \(beforeList)")
            return
        }

        // Right-click delete on candidate chip!
        let deleted = engine.deleteCandidateOnCurrentPage(pageOffset: badOffset)
        XCTAssertEqual(deleted, "你好呀错")

        // Immediately disappears from visible candidates AND deleted from SQLite user_words!
        let afterList = engine.currentSnapshot.candidates.map(\.text)
        XCTAssertFalse(afterList.contains("你好呀错"), "Right-click deleted word must vanish immediately: \(afterList)")
        XCTAssertTrue(store.listUserWords(search: "你好呀错").isEmpty, "Right-click deleted word must be purged from user_words")

        // Bulk prune count <= 1 removes `临时错词`
        XCTAssertEqual(store.listUserWords(search: "临时错词").count, 1)
        let pruned = store.pruneLowFrequencyUserWords(maxCount: 1)
        XCTAssertEqual(pruned, 1)
        XCTAssertTrue(store.listUserWords(search: "临时错词").isEmpty)
    }

    func testXiaoheDvRollbackRestoresDefaultWithoutPenalty() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let tmpUserDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_dv_rollback_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tmpUserDB) }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: tmpUserDB)
        for _ in 0..<15 { store.recordUsage(word: "对", pinyin: "dui") }

        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .xiaohe

        var fakeClock: TimeInterval = 500.0
        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.nowProvider = { fakeClock }
        engine.activateTask(id: "dv_test")

        // 1. Commit "对" under Xiaohe `dv`, then backspace immediately.
        _ = engine.handle(.character("d"))
        _ = engine.handle(.character("v"))
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "对")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.source, .userHistory)
        XCTAssertEqual(engine.handle(.space), .commit("对"))

        fakeClock += 0.5
        _ = engine.handle(.backspace)

        // 2. Re-type `dv`: "对" reverts to default unboosted lexicon state (#1 by base freq 255k,
        //    no .userHistory badge, and NEVER banished to position #67 behind rare glyphs!).
        _ = engine.handle(.character("d"))
        _ = engine.handle(.character("v"))
        let snap1 = engine.currentSnapshot
        XCTAssertEqual(snap1.candidates.first?.text, "对", "Backspaced '对' must stay #1 by default lexicon freq, got \(snap1.candidates.prefix(5).map(\.text))")
        XCTAssertEqual(snap1.candidates.first?.source, .lexicon, "Backspaced '对' should revert to unboosted default .lexicon state during cooldown")
        _ = engine.handle(.escape)

        // 3. After short 30s cooldown expires, personal history priority returns cleanly.
        fakeClock += engine.sessionSuppressionTTLSeconds + 1.0
        _ = engine.handle(.character("d"))
        _ = engine.handle(.character("v"))
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "对")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.source, .userHistory)
        _ = engine.handle(.escape)

        // 4. Boost lower-freq "队" ahead of "对" (count=20), commit & backspace "队":
        //    "队" loses user priority so "对" returns to #1, while "队" sits cleanly at default #2 (Page 1).
        for _ in 0..<25 { store.recordUsage(word: "队", pinyin: "dui") }
        _ = engine.handle(.character("d"))
        _ = engine.handle(.character("v"))
        let duiIdxBefore = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "队" }) ?? -1
        XCTAssertGreaterThanOrEqual(duiIdxBefore, 0)
        XCTAssertLessThan(duiIdxBefore, 5)
        XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: duiIdxBefore), .commit("队"))
        fakeClock += 0.5
        _ = engine.handle(.backspace)

        _ = engine.handle(.character("d"))
        _ = engine.handle(.character("v"))
        let snapAfter = engine.currentSnapshot
        XCTAssertEqual(snapAfter.candidates.first?.text, "对")
        let duiIdxAfter = snapAfter.candidates.firstIndex(where: { $0.text == "队" })
        XCTAssertEqual(duiIdxAfter, 1, "Rolled-back '队' should return to its natural default rank #2 (index 1), not tail: \(snapAfter.candidates.prefix(5).map(\.text))")
        XCTAssertEqual(snapAfter.candidates[1].source, .lexicon)
    }

    // MARK: - 7. Daily / Weekly / Monthly / Yearly Typing Statistics & 365-Day Auto Rollup

    func testTypingStatsCountingRollupAndMultiDimensionReports() throws {
        // 1. Counting accuracy (CJK ideographs vs English words vs punctuation vs mid-word continuation)
        let c1 = TypingStatsStore.countChineseAndEnglish(in: "使用 Swift 6.0 和 Qwen2.5 开发，非常流畅！")
        XCTAssertEqual(c1.zhChars, 9)
        XCTAssertEqual(c1.enWords, 2)

        let c2 = TypingStatsStore.countChineseAndEnglish(in: "2026年12月8日")
        XCTAssertEqual(c2.zhChars, 3)
        XCTAssertEqual(c2.enWords, 0)

        let cCont = TypingStatsStore.countChineseAndEnglish(in: "est", continuingPreviousEnglishWord: true)
        XCTAssertEqual(cCont.zhChars, 0)
        XCTAssertEqual(cCont.enWords, 0, "Mid-word English suffix continuation must not double-count")

        // 2. SQLite daily storage, 365-day cutoff, boundary-month rollup, idempotency, and all 4 dimensions
        let tmpStatsDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_stats_\(UUID().uuidString).sqlite").path
        defer {
            try? FileManager.default.removeItem(atPath: tmpStatsDB)
            try? FileManager.default.removeItem(atPath: tmpStatsDB + "-wal")
            try? FileManager.default.removeItem(atPath: tmpStatsDB + "-shm")
        }

        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        cal.firstWeekday = 2

        func makeDate(_ y: Int, _ m: Int, _ d: Int) -> Date {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
        }

        let store = TypingStatsStore(dbPath: tmpStatsDB, retentionDays: 365, timeZone: utc)
        let refToday = makeDate(2026, 12, 8) // Tuesday; 365-day window is [2025-12-09 .. 2026-12-08]

        // Older than 1 year (2024-06) -> rolls up into monthly_stats["2024-06"]
        store.record(zhChars: 100, enWords: 20, on: makeDate(2024, 6, 10))
        store.record(zhChars: 50, enWords: 10, on: makeDate(2024, 6, 15))
        // Boundary month 2025-12: 12/05 & 12/08 roll into monthly_stats["2025-12"], while 12/09 stays in daily_stats!
        store.record(zhChars: 40, enWords: 5, on: makeDate(2025, 12, 5))
        store.record(zhChars: 60, enWords: 7, on: makeDate(2025, 12, 8))
        store.record(zhChars: 30, enWords: 3, on: makeDate(2025, 12, 9))
        // Current week (Mon 2026-12-07 & Tue 2026-12-08)
        store.record(zhChars: 120, enWords: 15, on: makeDate(2026, 12, 7))
        store.record(zhChars: 80, enWords: 10, on: refToday)
        store.flush()

        let rolled = store.rollupOldDailyStats(referenceDate: refToday)
        XCTAssertEqual(rolled, 4, "4 rows strictly older than 365 days must be rolled up into monthly_stats")
        // Second rollup must be a no-op (zero double counting)
        XCTAssertEqual(store.rollupOldDailyStats(referenceDate: refToday), 0)

        let dayReport = store.report(granularity: .day, limit: 14, referenceDate: refToday)
        XCTAssertEqual(dayReport.summary.cachedDailyCount, 3, "Only 2025-12-09, 2026-12-07, 2026-12-08 remain in daily_stats")
        XCTAssertEqual(dayReport.summary.archivedMonthCount, 2, "2024-06 and 2025-12 archived into monthly_stats")
        XCTAssertEqual(dayReport.summary.todayZh, 80)
        XCTAssertEqual(dayReport.summary.todayEn, 10)
        XCTAssertEqual(dayReport.summary.thisWeekZh, 200)
        XCTAssertEqual(dayReport.summary.thisWeekEn, 25)
        XCTAssertEqual(dayReport.summary.thisMonthZh, 200)
        XCTAssertEqual(dayReport.summary.thisMonthEn, 25)
        XCTAssertEqual(dayReport.summary.allTimeZh, 480)
        XCTAssertEqual(dayReport.summary.allTimeEn, 70)
        XCTAssertEqual(dayReport.buckets.count, 14)
        XCTAssertEqual(dayReport.buckets.last?.id, "2026-12-08")
        XCTAssertEqual(dayReport.buckets.last?.zhChars, 80)

        let weekReport = store.report(granularity: .week, limit: 4, referenceDate: refToday)
        XCTAssertEqual(weekReport.buckets.count, 4)
        XCTAssertEqual(weekReport.buckets.last?.zhChars, 200)
        XCTAssertEqual(weekReport.buckets.last?.enWords, 25)

        let monthReport = store.report(granularity: .month, limit: 0, referenceDate: refToday)
        let dec2025 = monthReport.buckets.first(where: { $0.id == "2025-12" })
        XCTAssertEqual(dec2025?.zhChars, 130, "Boundary month 2025-12 must merge archived (100) + remaining daily (30) cleanly")
        XCTAssertEqual(dec2025?.enWords, 15)
        let jun2024 = monthReport.buckets.first(where: { $0.id == "2024-06" })
        XCTAssertEqual(jun2024?.zhChars, 150)
        XCTAssertEqual(jun2024?.enWords, 30)

        let yearReport = store.report(granularity: .year, limit: 0, referenceDate: refToday)
        XCTAssertEqual(yearReport.buckets.map(\.id), ["2024", "2025", "2026"])
        XCTAssertEqual(yearReport.buckets[0].zhChars, 150)
        XCTAssertEqual(yearReport.buckets[1].zhChars, 130)
        XCTAssertEqual(yearReport.buckets[2].zhChars, 200)

        // 3. End-to-end InputEngine recording (Chinese, mixed English, mid-word T+est, English mode, & secure-field skip)
        let engStatsDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart_pinyin_eng_stats_\(UUID().uuidString).sqlite").path
        defer {
            try? FileManager.default.removeItem(atPath: engStatsDB)
            try? FileManager.default.removeItem(atPath: engStatsDB + "-wal")
            try? FileManager.default.removeItem(atPath: engStatsDB + "-shm")
        }
        let engStats = TypingStatsStore(dbPath: engStatsDB, timeZone: utc)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(lexiconPath: nil, userDBPath: nil),
            typingStats: engStats,
            settings: settings,
            persistSettings: false
        )
        engine.statsDateProvider = { refToday }
        engine.activateTask(id: "stats_test")

        // Chinese: 你好 (2 zh)
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"))
        // English: Docker (1 en)
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Docker"))
        // Mid-word T + est -> counts as 1 English word total (after space)
        _ = engine.handle(.space)
        _ = engine.handle(.character("T"))
        _ = engine.handle(.space)
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.enter)
        // English mode (Shift): "hello world " -> 2 English words
        _ = engine.handle(.shiftTap)
        for ch in "hello" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.space)
        for ch in "world" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.shiftTap) // flushes "world" on switch back to Chinese!
        // Secure field must record NOTHING
        engine.setSecureFieldActive(true)
        for ch in "nihao" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.space)
        engine.setSecureFieldActive(false)

        let totals = engStats.todayTotals(referenceDate: refToday)
        XCTAssertEqual(totals.zhChars, 2, "Expected 2 Chinese chars (secure field excluded)")
        XCTAssertEqual(totals.enWords, 4, "Expected 4 English words: Docker + Test(T+est) + hello + world")
    }

    func testAcceptRecommendKeyCommitsFirstCandidateWhileComposing() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .xiaohe
        settings.recommendAcceptKey = .leftControl

        let engine = InputEngine(
            lexicon: LexiconStore(lexiconPath: nil, userDBPath: nil),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "ctrl_composing_test")

        // 1. Half-typed single initial (`n`) -> Ctrl (.acceptRecommend) commits first candidate ("你")
        _ = engine.handle(.character("n"))
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        let firstSingle = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertFalse(firstSingle.isEmpty)
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit(firstSingle))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 2. Half-typed multi-syllable (`nih` -> ni'h -> "你好") -> Ctrl (.acceptRecommend) commits first candidate
        for ch in "nih" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        let firstPhrase = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(firstPhrase, "你好")
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit("你好"))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 3. When panel is hidden (not composing, no recommendation), Ctrl passes through cleanly
        XCTAssertEqual(engine.handle(.acceptRecommend), .passThrough)
    }

    func testNoIncompleteInitialPollutionInCompleteSyllables() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        for scheme in [PinyinScheme.xiaohe, PinyinScheme.fullPinyin] {
            var settings = SmartPinyinSettings()
            settings.enableLLMPrediction = false
            settings.enableNextInputPrediction = false
            settings.scheme = scheme

            let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
            engine.activateTask(id: "kefu_\(scheme.rawValue)")
            for ch in "kefu" { _ = engine.handle(.character(String(ch))) }
            let snap = engine.currentSnapshot
            let texts = snap.candidates.map(\.text)
            for bogus in ["看", "框", "开", "快", "空", "口", "卡"] {
                XCTAssertFalse(
                    texts.contains(bogus),
                    "[\(scheme.rawValue)] 'kefu' must never contain unrelated initial-only char '\(bogus)': \(texts.prefix(15))"
                )
            }
            XCTAssertTrue(texts.contains("克服"), "[\(scheme.rawValue)] Expected '克服' in kefu candidates")
            XCTAssertTrue(texts.contains("可"), "[\(scheme.rawValue)] Expected first-syllable '可(ke)' in kefu candidates")
            if scheme == .xiaohe {
                XCTAssertEqual(snap.secondaryHint, "ke'fu", "Matching Xiaohe & Full Pinyin syllables should not append '· 全拼'")
            }
        }
    }
}
