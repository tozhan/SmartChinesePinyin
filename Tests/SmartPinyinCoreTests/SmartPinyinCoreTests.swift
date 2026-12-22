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

        // Shift tap toggles English mode — English mode offers candidate selection and auto-spaces after Chinese!
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertFalse(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.handle(.character("a")), .handled)
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "a")
        XCTAssertEqual(engine.handle(.space), .commit(" a "))
        XCTAssertEqual(engine.contextStore.currentContextText(), "你好，小鹤双拼 a ")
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

        // Part A: Chinese mode supports basic inline English input & inference while protecting Chinese #1!
        engine.syncSurroundingPrefix("我们使用 DES 和 lldb-rpc-server 排查")
        for ch in "de" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "的")
        XCTAssertTrue(
            engine.currentSnapshot.candidates.contains(where: { $0.text.lowercased() == "des" && $0.annotation == "任务词" }),
            "Chinese mode should still surface task-context English word as secondary candidate without displacing '的'"
        )
        XCTAssertEqual(engine.handle(.escape), .handled)

        // Lowercase non-pinyin English word in Chinese mode (`python`) surfaces directly at #1
        for ch in "python" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "python")
        XCTAssertEqual(engine.handle(.escape), .handled)

        // Task-context identifier in Chinese mode (`lld` -> `lldb-rpc-server`)
        for ch in "lld" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "lldb-rpc-server")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.annotation, "任务词")
        XCTAssertEqual(engine.handle(.escape), .handled)

        // Uppercase / CamelCase inline English in Chinese mode (`Cac` -> `Cache`, `macO` -> `macOS`)
        for ch in "Cac" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "Cache")
        XCTAssertEqual(engine.handle(.space), .commit(" Cache"))

        for ch in "macO" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "macOS")
        XCTAssertEqual(engine.handle(.escape), .handled)

        // Part B: Switch to English mode (Shift) -> full English candidate selection (common words + task context + AI·EN)!
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertFalse(engine.currentSnapshot.isChineseMode)

        // 1. Uppercase prefix (`Cac` -> `Cache`!)
        engine.clearCurrentTaskContext()
        for ch in "Cac" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "Cache")
        XCTAssertEqual(engine.handle(.space), .commit("Cache "))

        // 2. Lowercase English word (`python` -> `Python ` after `Cache `, no double space!)
        for ch in "python" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        let topPython = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(topPython.lowercased(), "python")
        XCTAssertEqual(engine.handle(.space), .commit(topPython + " "))

        // 3. CamelCase (`macO` -> `macOS`)
        for ch in "macO" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "macOS")
        XCTAssertEqual(engine.handle(.space), .commit("macOS "))

        // 4. Task-context English identifier extraction (`lldb-rpc-server` -> typing `lld`)
        engine.syncSurroundingPrefix("我发现 lldb-rpc-server 内存很高，排查")
        for ch in "lld" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "lldb-rpc-server")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.annotation, "任务词")
        XCTAssertEqual(engine.handle(.space), .commit(" lldb-rpc-server "))

        // 5. In English mode, pressing Tab while composing commits Candidate #1 (+ trailing space) instead of cycling!
        engine.clearCurrentTaskContext()
        for ch in "pyth" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        let firstPyth = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(firstPyth.lowercased(), "python")
        XCTAssertEqual(engine.handle(.tab), .commit(firstPyth + " "))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 5. LLM AI·EN merging in English mode: complete word `per` stays #1, while prefix `perf` leads with AI·EN `performance`
        engine.clearCurrentTaskContext()
        for ch in "per" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        let enLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "performance", pinyin: "performance", score: 12.2, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
            LLMClient.PredictedItem(text: "permission", pinyin: "permission", score: 11.1, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
            // Any stray Chinese item from LLM must be filtered out in English mode
            LLMClient.PredictedItem(text: "配置", pinyin: "pei'zhi", score: 15.0, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐"),
        ]
        engine.mergeLLMCandidates(enLLM, rawInputLength: engine.rawInput.count, primarySpans: [])
        XCTAssertEqual(engine.mergedCandidates.first?.text, "per", "Complete English word 'per' must remain #1")
        XCTAssertEqual(engine.mergedCandidates.dropFirst().first?.text, "performance")
        XCTAssertEqual(engine.mergedCandidates.dropFirst().first?.annotation, "AI·EN")
        XCTAssertFalse(engine.mergedCandidates.contains(where: { $0.text == "配置" }))
        XCTAssertEqual(engine.handle(.escape), .handled)

        for ch in "perf" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        engine.mergeLLMCandidates(
            [LLMClient.PredictedItem(text: "performance", pinyin: "performance", score: 12.2, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN")],
            rawInputLength: engine.rawInput.count,
            primarySpans: []
        )
        XCTAssertEqual(engine.mergedCandidates.first?.text, "performance")
        XCTAssertEqual(engine.mergedCandidates.first?.annotation, "AI·EN")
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

        XCTAssertEqual(engine.handle(.shiftTap), .handled) // switch to English mode
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Docker "))

        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("build "))

        XCTAssertEqual(engine.handle(.shiftTap), .handled) // switch back to Chinese mode
        for ch in "kaifa" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("开发"))

        XCTAssertEqual(engine.handle(.character(".")), .commit("。"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "使用 Docker build 开发。")

        // 1b. Existing space between two English words MUST NOT insert a second space!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("Docker ")
        engine.setChineseMode(false)
        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("build "))

        // 2. English alphanumeric token (Qwen2.5) -> Chinese gets space, while bare digits (2026年) do NOT!
        engine.setChineseMode(true)
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("支持 Qwen2.5")
        for ch in "moxing" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" 模型"))

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("2026")
        for ch in "nian" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("年"))

        // 3. Switching to English mode (Shift) right after Chinese auto-spaces the committed English word
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("测试")
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        for ch in "API" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit(" API "))
        XCTAssertEqual(engine.contextStore.currentContextText(), "测试 API ")

        // 4. Enter commits raw English with auto-space after Chinese
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // back to Chinese
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("运行")
        for ch in "mytool" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit(" mytool"))

        // 5. Start of a NEW line (after Enter, click/cursor move, or multiline sync ending in `\n`)
        //    MUST NEVER insert a leading space before English words (in either Chinese or English mode)!
        XCTAssertEqual(engine.handle(.enter), .passThrough) // newline after " mytool"
        engine.setChineseMode(false)
        for ch in "Code" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Code "), "English at start of new line must NOT have a leading space")

        // 5b. Clicking a new line / pressing Cmd+Left / Home resets auto-space boundary while keeping AI context!
        let ctxBeforeReset = engine.contextStore.currentContextText()
        engine.resetImmediateAutoSpaceBoundary()
        XCTAssertEqual(engine.contextStore.currentContextText(), ctxBeforeReset, "AI context must stay intact across line/cursor resets")
        for ch in "Swift" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Swift "), "English after cursor move / click to line start must NOT have a leading space")

        // 5c. English mode (via Shift) at start of new line after Chinese MUST NOT insert a leading space!
        engine.setChineseMode(true)
        engine.syncSurroundingPrefix("上一行中文\n")
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // enter English mode
        for ch in "hello" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit("hello "), "English mode at start of new line must not insert leading space")
        XCTAssertEqual(engine.handle(.shiftTap), .handled) // back to Chinese mode

        // 5d. Arrow movement away from Chinese word resets auto-space boundary -> no stray leading space!
        engine.syncSurroundingPrefix("你好")
        XCTAssertEqual(engine.handle(.arrowUp), .passThrough)
        engine.setChineseMode(false)
        for ch in "Hello" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Hello "))

        // 5e. Backspacing back to start of line clears auto-space boundary -> no stray leading space!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("测")
        XCTAssertEqual(engine.handle(.backspace), .passThrough)
        for ch in "Test" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Test "))

        // 5f. Mid-word English continuations MUST NEVER insert a space inside a single English word:
        //     - 1-char prefix `T` (via 1/Enter) + `est` / `ext` -> `Test` / `Text`
        //     - 2-char prefix `Te` + `st` -> `Test`
        //     - Backspacing into an existing English word (`Testing` -> Backspace x3 -> `Test` + `ed` -> `Tested`)
        //     - Synced cursor right after English letters (`syncSurroundingPrefix("T")` / `"Test"` + suffix)
        //     - Raw Enter suffix after a whole word (`Docker` + `s` via Enter -> `Dockers`)
        engine.clearCurrentTaskContext()
        _ = engine.handle(.character("T"))
        XCTAssertEqual(engine.handle(.character("1")), .commit("T"))
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("est"), "T + est (Enter) must not insert space")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Test")

        engine.clearCurrentTaskContext()
        _ = engine.handle(.character("T"))
        XCTAssertEqual(engine.handle(.character("1")), .commit("T"))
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
        XCTAssertEqual(engine.handle(.character("1")), .commit(" T"))
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.enter), .commit("est"))
        XCTAssertEqual(engine.contextStore.currentContextText(), "使用 Test")

        engine.clearCurrentTaskContext()
        for ch in "Testing" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("Testing"))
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
        XCTAssertEqual(engine.handle(.character("1")), .commit("Docker"))
        _ = engine.handle(.character("s"))
        XCTAssertEqual(engine.handle(.enter), .commit("s"), "Raw Enter suffix after English word must not insert space")

        // 5g. Smart two-word boundary detection across separate candidate boxes (even with pre-keystroke host sync!):
        //     - Standalone 1-letter English words (`I` + `am` -> `I am`) & raw literal on punctuation (`foo.`)
        //     - TitleCase + TitleCase (`Test` + `Case` -> `Test Case`, `API` + `Server` -> `API Server`)
        //     - Dictionary two words (`Docker` + host sync + `build` -> `Docker build`)
        //     - Compound word in ONE box (`codebase`) stays joined; in TWO separate boxes (`code` + `base`) gets space!
        //     - 2-letter acronyms/words (`AI` + `Model` -> `AI Model`, `in` + `memory` -> `in memory`),
        //       while 2-letter prefix forming a single dict word (`in` + `put` -> `input`, `Te` + `st` -> `Test`) stays joined!
        //     - Enter commits NEVER insert English-to-English space (`Test`↵ + `Case`↵ -> `TestCase`, `Docker`↵ + `build`↵ -> `Dockerbuild`)
        engine.clearCurrentTaskContext()
        _ = engine.handle(.character("I"))
        XCTAssertEqual(engine.handle(.space), .commit("I "))
        for ch in "am" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("am "))
        XCTAssertEqual(engine.contextStore.currentContextText(), "I am ")

        engine.clearCurrentTaskContext()
        for ch in "foo" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character(".")), .commit("foo."))

        engine.clearCurrentTaskContext()
        for ch in "Test" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("Test"))
        engine.syncSurroundingPrefix("Test") // simulates SmartPinyinController pre-keystroke host sync
        for ch in "Case" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit(" Case"), "Two separate TitleCase words must auto-space even after host sync")
        XCTAssertEqual(engine.contextStore.currentContextText(), "Test Case")

        engine.clearCurrentTaskContext()
        for ch in "API" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("API"))
        engine.syncSurroundingPrefix("API")
        for ch in "Server" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit(" Server"))

        engine.clearCurrentTaskContext()
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("Docker"))
        engine.syncSurroundingPrefix("Docker")
        for ch in "build" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit(" build"), "Two dictionary words must auto-space even after host sync")

        // Compound word: 1 box -> joined (`Keyboard`), 2 boxes -> spaced (`Key board`)
        engine.clearCurrentTaskContext()
        for ch in "Keyboard" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Keyboard "))

        engine.clearCurrentTaskContext()
        for ch in "Key" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("Key"))
        for ch in "board" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit(" board"), "Two separate candidate boxes for compound parts must auto-space")

        // 2-letter word / acronym boundaries
        engine.clearCurrentTaskContext()
        for ch in "AI" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit("AI"))
        for ch in "Model" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.character("1")), .commit(" Model"))

        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("in")
        for ch in "memory" { _ = engine.handle(.character(String(ch))) }
        let memCommit = engine.handle(.character("1"))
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
        XCTAssertEqual(engine.handle(.space), .commit("Swift "), "Existing space after Chinese must NOT insert a second space")

        let redactedPrefixEn = SensitiveTextRedactor.redactPreservingBoundary("Swift ")
        XCTAssertEqual(redactedPrefixEn, "Swift ")
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix(redactedPrefixEn)
        engine.setChineseMode(true)
        for ch in "kaifa" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("开发"), "Existing space after English must NOT insert a second space")

        // Verify redactPreservingBoundary still scrubs secrets while keeping trailing space
        let scrubbedWithSpace = SensitiveTextRedactor.redactPreservingBoundary("测试密码：MySecret99 ")
        XCTAssertFalse(scrubbedWithSpace.contains("MySecret99"))
        XCTAssertTrue(scrubbedWithSpace.hasSuffix(" "))

        // 6. Turning setting OFF disables auto-spacing completely
        engine.settings.autoSpaceBetweenZhAndEn = false
        engine.setChineseMode(false)
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("使用")
        for ch in "Swift" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit("Swift "))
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

        // 6. Markdown link URLs & bare URLs are stripped cleanly while keeping readable anchor labels & trailing space!
        let mdInput = "参考 [架构年度规划](https://bytedance.feishu.cn/docx/AbCdEf1234567890?from=wiki) 以及 https://example.com/very/long/path/report.html 的结论 "
        let mdClean = SensitiveTextRedactor.redactPreservingBoundary(mdInput)
        XCTAssertTrue(mdClean.contains("架构年度规划"), "Markdown link title must survive: \(mdClean)")
        XCTAssertFalse(mdClean.contains("https://"), "Raw URLs must be stripped from LLM context: \(mdClean)")
        XCTAssertTrue(mdClean.hasSuffix(" "), "Trailing whitespace boundary must be preserved: '\(mdClean)'")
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
        // Switch to English mode: Docker (1 en), mid-word T + est (1 en), hello + world (2 en)
        _ = engine.handle(.shiftTap)
        for ch in "Docker" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.handle(.space), .commit(" Docker "))
        // Mid-word T + est -> counts as 1 English word total (after space)
        _ = engine.handle(.character("T"))
        _ = engine.handle(.character("1"))
        for ch in "est" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.enter)
        // English mode candidate commits: "hello" + " world" -> 2 English words
        _ = engine.handle(.space)
        for ch in "hello" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.space)
        for ch in "world" { _ = engine.handle(.character(String(ch))) }
        _ = engine.handle(.shiftTap) // commits " world" and switches back to Chinese!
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

    func testShiftTapAlwaysTogglesChineseAndEnglishEvenWithCandidatePanelVisible() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin
        settings.autoSpaceBetweenZhAndEn = true

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "shift_candidate_toggle_test")

        // 1. Composing Chinese pinyin with candidate panel visible -> Shift commits raw text, hides panel, AND switches to English!
        for ch in "nihao" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.handle(.shiftTap), .commit("nihao"))
        XCTAssertFalse(engine.currentSnapshot.isChineseMode, "Shift while composing must switch to English mode")
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertFalse(engine.isComposing)
        // Subsequent keystrokes in English mode enter English candidate composition, and Shift commits + switches back to Chinese!
        XCTAssertEqual(engine.handle(.character("x")), .handled)
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.handle(.shiftTap), .commit("x"))
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 2. Composing after existing Chinese text -> Shift auto-spaces raw ASCII and switches to English mode!
        engine.clearCurrentTaskContext()
        engine.syncSurroundingPrefix("测试")
        for ch in "git" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        XCTAssertEqual(engine.handle(.shiftTap), .commit(" git"))
        XCTAssertFalse(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertEqual(engine.contextStore.currentContextText(), "测试 git")

        // Toggle back to Chinese mode
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)

        // 3. Partial selection composing (`committedPrefix` + remaining `rawInput`) -> Shift commits both and switches to English!
        engine.clearCurrentTaskContext()
        for ch in "jintiantianqi" {
            _ = engine.handle(.character(String(ch)))
        }
        if let idx = engine.currentSnapshot.candidates.firstIndex(where: { $0.text == "今天" }) {
            let page = idx / engine.settings.pageSize
            for _ in 0..<page { engine.nextPage() }
            let offset = idx % engine.settings.pageSize
            XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: offset), .handled)
            XCTAssertEqual(engine.currentSnapshot.committedPrefix, "今天")
            XCTAssertEqual(engine.currentSnapshot.rawInput, "tianqi")
            XCTAssertEqual(engine.handle(.shiftTap), .commit("今天tianqi"))
            XCTAssertFalse(engine.currentSnapshot.isChineseMode)
            XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        } else {
            XCTFail("Expected prefix candidate '今天'")
        }

        // Toggle back to Chinese mode
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)

        // 4. AI auto-recommendation candidate bar (`.nextPredict`) visible -> Shift dismisses panel and switches to English!
        engine.nextPredictions = [Candidate(text: "测试", source: .llmNextPredict)]
        engine.panelMode = .nextPredict
        XCTAssertEqual(engine.currentSnapshot.mode, .nextPredict)
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertFalse(engine.currentSnapshot.isChineseMode, "Shift during .nextPredict must switch to English mode")
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertTrue(engine.currentSnapshot.candidates.isEmpty)

        // 5. Shift again in English mode returns cleanly to Chinese mode
        XCTAssertEqual(engine.handle(.shiftTap), .handled)
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)
    }

    func testModifierTapDetectorIgnoresShiftSelectionCapitalizationAndLongHold() {
        let detector = ModifierTapDetector(maxTapDuration: 0.40, dedupWindow: 0.08)
        let leftShift: UInt16 = 0x38
        let rightShift: UInt16 = 0x3C
        let leftCmd: UInt16 = 0x37

        // 1. Clean quick standalone Shift tap -> triggers once
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 10.00, eventTimestamp: 10.00))
        XCTAssertEqual(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 10.12, eventTimestamp: 10.12), leftShift)

        // 2. Duplicate delivery of the exact same Shift tap (controller + global monitor) -> triggers ONLY once!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 11.00, eventTimestamp: 11.00))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 11.002, eventTimestamp: 11.00))
        XCTAssertEqual(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 11.10, eventTimestamp: 11.10), leftShift)
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 11.102, eventTimestamp: 11.10))

        // 3. Shift + letter (capitalization, e.g. Shift + A) -> NEVER triggers!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 12.00, eventTimestamp: 12.00))
        detector.noteDisqualifyingActivity(at: 12.05) // 'A' keyDown
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 12.12, eventTimestamp: 12.12))

        // 4. Shift + Arrow / hardware keyDown seen ONLY via CGEventTap external timestamp -> NEVER triggers!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 13.00, eventTimestamp: 13.00))
        XCTAssertNil(detector.handleFlagsChanged(
            keyCode: leftShift,
            activeModifiers: [],
            time: 13.15,
            eventTimestamp: 13.15,
            externalDisqualifyingTime: 13.06 // Shift+LeftArrow observed by CGEventTap
        ))

        // 5. Shift + Mouse click / drag selection -> NEVER triggers!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 14.00, eventTimestamp: 14.00))
        detector.noteDisqualifyingActivity(at: 14.08) // leftMouseDown / leftMouseDragged
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 14.18, eventTimestamp: 14.18))

        // 6. Releasing Shift while mouse button is still held down -> NEVER triggers!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 15.00, eventTimestamp: 15.00))
        XCTAssertNil(detector.handleFlagsChanged(
            keyCode: leftShift,
            activeModifiers: [],
            time: 15.10,
            eventTimestamp: 15.10,
            anyMouseButtonPressed: true
        ))

        // 7. Holding Shift longer than maxTapDuration (0.40s) while hesitating/selecting -> NEVER triggers!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 16.00, eventTimestamp: 16.00))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 16.45, eventTimestamp: 16.45))

        // 8. Multi-modifier chords (Shift + Cmd, Left Shift + Right Shift) -> NEVER trigger!
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 17.00, eventTimestamp: 17.00))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftCmd, activeModifiers: [.shift, .command], time: 17.05, eventTimestamp: 17.05))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftCmd, activeModifiers: .shift, time: 17.10, eventTimestamp: 17.10))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 17.15, eventTimestamp: 17.15))

        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 18.00, eventTimestamp: 18.00))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: rightShift, activeModifiers: .shift, time: 18.04, eventTimestamp: 18.04))
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 18.10, eventTimestamp: 18.10))

        // 9. Typing a normal character right BEFORE tapping Shift (rollover) still allows intentional Shift tap!
        detector.noteDisqualifyingActivity(at: 19.00) // previous letter 'o' keyDown
        XCTAssertNil(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: .shift, time: 19.03, eventTimestamp: 19.03))
        XCTAssertEqual(detector.handleFlagsChanged(keyCode: leftShift, activeModifiers: [], time: 19.12, eventTimestamp: 19.12), leftShift)

        // 10. Double-Shift toggle semantics:
        //     - Single Shift tap does NOT toggle
        //     - Two consecutive Shift taps within 0.45s DO toggle
        //     - Third immediate tap does NOT toggle back (starts fresh pair)
        //     - Intervening key/mouse activity between two Shift taps cancels the double-tap
        //     - Two slow Shift taps (> 0.45s apart) do NOT toggle
        let d2 = ModifierTapDetector(maxTapDuration: 0.40, dedupWindow: 0.04, doubleTapInterval: 0.45)
        func tapShift(_ code: UInt16, down: TimeInterval, up: TimeInterval) -> Bool {
            _ = d2.handleFlagsChanged(keyCode: code, activeModifiers: .shift, time: down, eventTimestamp: down)
            guard d2.handleFlagsChanged(keyCode: code, activeModifiers: [], time: up, eventTimestamp: up) != nil else {
                return false
            }
            return d2.consumeDoubleShiftTap(at: up, eventTimestamp: up)
        }
        // Clean double-tap -> 1st false, 2nd true, 3rd false
        XCTAssertFalse(tapShift(leftShift, down: 20.00, up: 20.06))
        XCTAssertTrue(tapShift(leftShift, down: 20.11, up: 20.17))
        XCTAssertFalse(tapShift(leftShift, down: 20.22, up: 20.28))

        // Intervening keyDown breaks double-tap
        d2.resetPending()
        XCTAssertFalse(tapShift(leftShift, down: 21.00, up: 21.06))
        d2.noteDisqualifyingActivity(at: 21.12, eventTimestamp: 21.12)
        XCTAssertFalse(tapShift(leftShift, down: 21.18, up: 21.24))

        // Too slow (> 0.45s) does NOT trigger
        d2.resetPending()
        XCTAssertFalse(tapShift(leftShift, down: 22.00, up: 22.06))
        XCTAssertFalse(tapShift(leftShift, down: 22.55, up: 22.62))

        // Left Shift + Right Shift rapid pair also works cleanly
        d2.resetPending()
        XCTAssertFalse(tapShift(leftShift, down: 23.00, up: 23.06))
        XCTAssertTrue(tapShift(rightShift, down: 23.12, up: 23.18))

        // 11. Standalone Option (⌥) single-tap detection (used for Chinese/English toggle)
        //     while still ignoring Option+Arrow / Option+Letter / Option+Click / Cmd+Option / long hold:
        let leftOption: UInt16 = 0x3A
        let rightOption: UInt16 = 0x3D
        let dOpt = ModifierTapDetector(maxTapDuration: 0.40, dedupWindow: 0.04)
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: .option, time: 30.00, eventTimestamp: 30.00))
        XCTAssertEqual(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: [], time: 30.10, eventTimestamp: 30.10), leftOption)
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: rightOption, activeModifiers: .option, time: 31.00, eventTimestamp: 31.00))
        XCTAssertEqual(dOpt.handleFlagsChanged(keyCode: rightOption, activeModifiers: [], time: 31.11, eventTimestamp: 31.11), rightOption)
        // Option + Arrow / Backspace (hardware keyDown) -> ignored
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: .option, time: 32.00, eventTimestamp: 32.00))
        XCTAssertNil(dOpt.handleFlagsChanged(
            keyCode: leftOption,
            activeModifiers: [],
            time: 32.15,
            eventTimestamp: 32.15,
            externalDisqualifyingTime: 32.06
        ))
        // Option + Cmd chord -> ignored
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: .option, time: 33.00, eventTimestamp: 33.00))
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: 0x37, activeModifiers: [.option, .command], time: 33.05, eventTimestamp: 33.05))
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: [], time: 33.12, eventTimestamp: 33.12))
        // Long hold Option (> 0.40s) -> ignored
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: .option, time: 34.00, eventTimestamp: 34.00))
        XCTAssertNil(dOpt.handleFlagsChanged(keyCode: leftOption, activeModifiers: [], time: 34.50, eventTimestamp: 34.50))

        // 12. Double-Command (⌘ ⌘) toggle semantics:
        //     - Single Command tap does NOT toggle
        //     - Two consecutive Command taps (Left or Right) within 0.45s DO toggle once
        //     - Triple Command tap does NOT immediately toggle back
        //     - Cmd+C followed by Cmd+V NEVER triggers
        //     - Intervening key/mouse activity between two Command taps cancels the double-tap
        //     - Two slow Command taps (> 0.45s apart) do NOT toggle
        let rightCmd: UInt16 = 0x36
        let dCmd = ModifierTapDetector(maxTapDuration: 0.40, dedupWindow: 0.04, doubleTapInterval: 0.45)
        func tapCmd(_ code: UInt16, down: TimeInterval, up: TimeInterval, extKey: TimeInterval = 0) -> Bool {
            XCTAssertNil(dCmd.handleFlagsChanged(keyCode: code, activeModifiers: .command, time: down, eventTimestamp: down))
            guard dCmd.handleFlagsChanged(
                keyCode: code,
                activeModifiers: [],
                time: up,
                eventTimestamp: up,
                externalDisqualifyingTime: extKey
            ) == code else {
                return false
            }
            return dCmd.consumeDoubleCommandTap(at: up, eventTimestamp: up)
        }
        XCTAssertFalse(tapCmd(leftCmd, down: 40.00, up: 40.06))
        XCTAssertTrue(tapCmd(leftCmd, down: 40.12, up: 40.18))
        XCTAssertFalse(tapCmd(leftCmd, down: 40.23, up: 40.29))

        // Cmd+C followed immediately by Cmd+V -> neither counts as standalone tap!
        dCmd.resetPending()
        XCTAssertFalse(tapCmd(leftCmd, down: 41.00, up: 41.10, extKey: 41.04))
        XCTAssertFalse(tapCmd(leftCmd, down: 41.15, up: 41.25, extKey: 41.19))

        // Intervening keyDown between two Command taps cancels double-tap
        dCmd.resetPending()
        XCTAssertFalse(tapCmd(leftCmd, down: 42.00, up: 42.06))
        dCmd.noteDisqualifyingActivity(at: 42.12, eventTimestamp: 42.12)
        XCTAssertFalse(tapCmd(leftCmd, down: 42.18, up: 42.24))

        // Too slow (> 0.45s) does NOT trigger
        dCmd.resetPending()
        XCTAssertFalse(tapCmd(leftCmd, down: 43.00, up: 43.06))
        XCTAssertFalse(tapCmd(leftCmd, down: 43.55, up: 43.62))

        // Left Command + Right Command rapid pair also works cleanly
        dCmd.resetPending()
        XCTAssertFalse(tapCmd(leftCmd, down: 44.00, up: 44.06))
        XCTAssertTrue(tapCmd(rightCmd, down: 44.12, up: 44.18))
    }

    func testExpandedLexiconCoversColloquialWordsAndIdioms() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        guard store.entryCount > 500_000 else {
            throw XCTSkip("Expanded rime-ice lexicon not built yet")
        }

        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "expanded_lexicon_test")

        let fullPinyinCases: [(input: String, expected: String)] = [
            ("daochi", "捯饬"),
            ("tucao", "吐槽"),
            ("kaopu", "靠谱"),
            ("bailan", "摆烂"),
            ("shekong", "社恐"),
            ("hualongdianjing", "画龙点睛"),
            ("hupenghuanyou", "呼朋唤友"),
            ("shanbaganxiu", "善罢甘休"),
            ("yaodingyaguan", "咬定牙关"),
        ]

        for (raw, expected) in fullPinyinCases {
            for ch in raw {
                _ = engine.handle(.character(String(ch)))
            }
            let top5 = engine.currentSnapshot.candidates.prefix(5).map(\.text)
            XCTAssertEqual(top5.first, expected, "Expected '\(expected)' as #1 for '\(raw)', got \(top5)")
            _ = engine.handle(.escape)
        }

        // Also verify Xiaohe Shuangpin for "捯饬" (`dcii` -> dao'chi)
        engine.setScheme(.xiaohe)
        for ch in "dcii" {
            _ = engine.handle(.character(String(ch)))
        }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "捯饬")
        _ = engine.handle(.escape)

        // Verify expanded modern English vocabulary (~100k words via wordfreq) covers medical/academic
        // multi-token words (`rheumatic`, `rheumatoid`, `rheumatism`, `cardiovascular`, `ubiquitous`, `don't`)
        // while keeping archaic 1934 Webster fossils (`codeclination`, `codecree`) excluded!
        engine.setChineseMode(false)
        for ch in "rheum" {
            _ = engine.handle(.character(String(ch)))
        }
        let rheumTop = engine.currentSnapshot.candidates.prefix(5).map(\.text)
        XCTAssertTrue(rheumTop.contains("rheumatic"), "Expected 'rheumatic' in top-5 for 'rheum', got \(rheumTop)")
        XCTAssertTrue(rheumTop.contains("rheumatoid"), "Expected 'rheumatoid' in top-5 for 'rheum', got \(rheumTop)")
        XCTAssertTrue(rheumTop.contains("rheumatism"), "Expected 'rheumatism' in top-5 for 'rheum', got \(rheumTop)")
        _ = engine.handle(.escape)

        XCTAssertTrue(store.hasExactEnglishWord("rheumatic"))
        XCTAssertTrue(store.hasExactEnglishWord("ubiquitous"))
        XCTAssertTrue(store.hasExactEnglishWord("cardiovascular"))
        XCTAssertTrue(store.hasExactEnglishWord("don't"))
        XCTAssertFalse(store.hasExactEnglishWord("codeclination"), "Archaic Webster fossil must stay excluded")
        XCTAssertFalse(store.hasExactEnglishWord("codecree"), "Archaic Webster fossil must stay excluded")
    }

    func testChineseModeNumericDotConvertsPeriodBetweenDigitsToAsciiPoint() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.isFullWidthPunctuation = true
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "numeric_dot_test")

        // 1. Typing `.` directly after a digit (`2` + `.` + `3` -> `2.3`) immediately emits ASCII `.`!
        XCTAssertEqual(engine.handle(.character("2")), .passThrough)
        XCTAssertEqual(engine.handle(.character(".")), .commit("."))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertEqual(engine.handle(.character("3")), .passThrough)

        // 2. Multi-segment version / IP address (`192.168.1.1`) & numbered list (`1. `) work directly without extra Space!
        engine.resetImmediateAutoSpaceBoundary()
        for ch in "192" { XCTAssertEqual(engine.handle(.character(String(ch))), .passThrough) }
        XCTAssertEqual(engine.handle(.character(".")), .commit("."))
        for ch in "168" { XCTAssertEqual(engine.handle(.character(String(ch))), .passThrough) }
        XCTAssertEqual(engine.handle(.character(".")), .commit("."))
        XCTAssertEqual(engine.handle(.character("1")), .passThrough)
        XCTAssertEqual(engine.handle(.character(".")), .commit("."))
        XCTAssertEqual(engine.handle(.character("1")), .passThrough)

        // 3. Surrounding context ending in a digit (`一共2` + `.`) also emits ASCII `.`!
        engine.syncSurroundingPrefix("一共2")
        XCTAssertEqual(engine.handle(.character(".")), .commit("."))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 4. Typing `.` after Chinese text (NOT a digit) still commits `。` immediately without popping up a panel!
        engine.syncSurroundingPrefix("今天天气不错")
        XCTAssertEqual(engine.handle(.character(".")), .commit("。"))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)

        // 5. Typing `.` while composing Chinese still commits candidate + Chinese `。`!
        engine.syncSurroundingPrefix("")
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.character(".")), .commit("你好。"))

        // 6. Regression guard: a stale async AX snapshot captured BEFORE typing `2` arriving right before `.`
        //    must NEVER wipe `immediateAutoSpaceTail` or turn `2.` back into `2。`!
        engine.syncSurroundingPrefix("")
        let genBeforeDigit = engine.userEditGeneration
        XCTAssertEqual(engine.handle(.character("2")), .passThrough)
        engine.applyWindowContext(
            WindowContextSnapshot(
                bundleId: "numeric_dot_test",
                isSecureInput: false,
                focusedInputPrefix: "",
                chatBackgroundContext: "[New Week]",
                windowTitle: "New Week"
            ),
            hasIMKitSurroundingText: false,
            expectedEditGeneration: genBeforeDigit
        )
        XCTAssertEqual(engine.handle(.character(".")), .commit("."), "Stale async AX snapshot must never clobber freshly typed digit before '.'")
    }

    func testObsidianHeaderUnverifiedAXFallbackNeverInsertsLeadingAutoSpace() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.autoSpaceBetweenZhAndEn = true
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "md.obsidian")

        // 1. Unverified Tier-3 AX fallback (e.g. Obsidian CodeMirror editor ending in English word without caret offset):
        //    MUST enrich LLM context while NEVER inserting a spurious leading space before Chinese in a new Header!
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "md.obsidian",
            isSecureInput: false,
            focusedInputPrefix: "New Week\nReview Sandbox",
            hasVerifiedCaretPosition: false,
            chatBackgroundContext: "[New Week]",
            windowTitle: "New Week"
        ))
        XCTAssertGreaterThan(engine.currentSnapshot.llmContextLength, 10)
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"), "Unverified AX fallback must NEVER prepend a space in Obsidian headers!")

        // 2. Paragraph-start `loc == 0` preceding-sibling context terminated by `\n`:
        //    MUST NOT prepend a space on the new Header line!
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "md.obsidian",
            isSecureInput: false,
            focusedInputPrefix: "New Week\n",
            hasVerifiedCaretPosition: true,
            chatBackgroundContext: "[New Week]",
            windowTitle: "New Week"
        ))
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"), "Newline-terminated sibling paragraph must NEVER prepend a space!")

        // 3. Verified same-line English caret (`使用 Swift` + Chinese): genuine auto-spacing still works!
        //    Even when AX reports an English-ending prefix (`hasVerifiedCaretPosition: true`) in Obsidian
        //    (e.g. Chromium `<div>` concatenation without `\n` before a Header), AX must NEVER inject a leading space!
        engine.resetImmediateAutoSpaceBoundary()
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "md.obsidian",
            isSecureInput: false,
            focusedInputPrefix: "使用 Swift",
            hasVerifiedCaretPosition: true,
            chatBackgroundContext: "[New Week]",
            windowTitle: "New Week"
        ))
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"), "External AX prefix must NEVER inject a phantom leading space after cursor jump/click!")

        // 4. Focus/click IMKit sync (`updateAutoSpaceBoundary: false`) enriches LLM context without adding a leading space!
        engine.resetImmediateAutoSpaceBoundary()
        engine.syncSurroundingPrefix("New Week", updateAutoSpaceBoundary: false)
        XCTAssertEqual(engine.currentSnapshot.taskContextLength, 8)
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit("你好"), "Click/focus IMKit sync must not inject a leading space in Obsidian headers!")

        // 5. Continuous local same-line typing (`Swift` -> `你好`) STILL auto-spaces cleanly!
        engine.resetImmediateAutoSpaceBoundary()
        for ch in "Swift" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.enter), .commit("Swift"))
        for ch in "nihao" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.handle(.space), .commit(" 你好"), "Continuous local English -> Chinese typing must still auto-space!")
    }

    func testLLMCandidateStabilityGuardPreventsBaitAndSwitchOnSlowOrSelectedComposing() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "stability_guard_test")

        for ch in "yi" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        let beforeTop3 = Array(engine.mergedCandidates.prefix(3).map(\.text))
        XCTAssertEqual(beforeTop3.count, 3)

        // Simulate an LLM response that tries to push an AI phrase into slot #1-#3 while `freezeTopCount == 3`
        // (medium-latency arrival 180ms..650ms after last keystroke): slots #1-#3 MUST keep their exact word order,
        // while preserving any LLM `AI` badge on frozen words and surfacing `AI推荐` in slots #4+!
        let llmItems: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: beforeTop3[0], pinyin: "yi", score: 15.5, source: "llm_reranked", consumedSyllables: 1, annotation: "AI"),
            LLMClient.PredictedItem(text: "一直", pinyin: "yi'zhi", score: 15.0, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐"),
            LLMClient.PredictedItem(text: "一般", pinyin: "yi'ban", score: 14.5, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐"),
            LLMClient.PredictedItem(text: "意思", pinyin: "yi'si", score: 14.0, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐"),
        ]
        engine.mergeLLMCandidates(
            llmItems,
            rawInputLength: 2,
            primarySpans: engine.currentSegmentations.first?.spans ?? [],
            freezeTopCount: 3
        )
        let afterTop3 = Array(engine.mergedCandidates.prefix(3).map(\.text))
        XCTAssertEqual(afterTop3, beforeTop3, "Top 3 candidates must stay frozen during medium-latency LLM arrival so user selection never changes!")
        XCTAssertEqual(engine.mergedCandidates.first?.annotation, "AI", "Frozen #1 should retain its AI badge when LLM confirms it")
        XCTAssertTrue(
            engine.mergedCandidates.dropFirst(3).prefix(6).map(\.text).contains("一直"),
            "AI recommendation should still surface safely in slots #4+ without hijacking #1-#3!"
        )
    }

    func testGrid3x3DefaultLayoutMigrationAnd2DArrowNavigation() throws {
        // 1. Fresh defaults use 3x3 grid with 9 candidates per page
        let fresh = SmartPinyinSettings()
        XCTAssertEqual(fresh.layout, .grid3x3)
        XCTAssertEqual(fresh.pageSize, 9)

        // 2. Legacy v1 UserDefaults saved with old horizontal default automatically upgrades once to 3x3 grid
        let legacyHorizontal = """
        {"scheme":"xiaohe","layout":"horizontal","pageSize":5}
        """.data(using: .utf8)!
        let migrated = try JSONDecoder().decode(SmartPinyinSettings.self, from: legacyHorizontal)
        XCTAssertEqual(migrated.layout, .grid3x3)
        XCTAssertEqual(migrated.pageSize, 9)
        XCTAssertEqual(migrated.layoutVersion, 2)

        // 3. Explicit v2 choice to switch back to horizontal is preserved
        let explicitHorizontal = """
        {"scheme":"xiaohe","layout":"horizontal","pageSize":6,"layoutVersion":2}
        """.data(using: .utf8)!
        let preserved = try JSONDecoder().decode(SmartPinyinSettings.self, from: explicitHorizontal)
        XCTAssertEqual(preserved.layout, .horizontal)
        XCTAssertEqual(preserved.pageSize, 6)

        // 4. 2D arrow navigation across 3 rows x 3 columns (`0 1 2` / `3 4 5` / `6 7 8`) and page rollover
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin
        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        for ch in "yi" { XCTAssertEqual(engine.handle(.character(String(ch))), .handled) }
        XCTAssertEqual(engine.currentSnapshot.visibleCandidates.count, 9)
        XCTAssertEqual(engine.currentSnapshot.selectedIndex, 0)

        // Down moves +3 (row 0 col 0 -> row 1 col 0 -> row 2 col 0)
        XCTAssertEqual(engine.handle(.arrowDown), .handled)
        XCTAssertEqual(engine.currentSnapshot.selectedIndex, 3)
        XCTAssertEqual(engine.handle(.arrowRight), .handled)
        XCTAssertEqual(engine.currentSnapshot.selectedIndex, 4)
        XCTAssertEqual(engine.handle(.arrowDown), .handled)
        XCTAssertEqual(engine.currentSnapshot.selectedIndex, 7)
        // Down from bottom row rolls over to next page same column (page 1, col 1 -> global index 10)
        if engine.currentSnapshot.candidates.count > 10 {
            XCTAssertEqual(engine.handle(.arrowDown), .handled)
            XCTAssertEqual(engine.currentSnapshot.currentPage, 1)
            XCTAssertEqual(engine.currentSnapshot.selectedIndex, 10)
            // Up from top row of page 1 returns to bottom row col 1 of page 0 (index 7)
            XCTAssertEqual(engine.handle(.arrowUp), .handled)
            XCTAssertEqual(engine.currentSnapshot.currentPage, 0)
            XCTAssertEqual(engine.currentSnapshot.selectedIndex, 7)
        }
        XCTAssertEqual(engine.handle(.arrowUp), .handled)
        XCTAssertEqual(engine.currentSnapshot.selectedIndex, 4)

        // 5. `llmContextLength` accurately reflects combined LLM inference context (typed + window background)
        //    and immediately drops to 0 in secure/password fields!
        XCTAssertEqual(engine.handle(.escape), .handled)
        XCTAssertEqual(engine.currentSnapshot.llmContextLength, 0)
        engine.syncSurroundingPrefix("今天讨论项目方案")
        XCTAssertEqual(engine.currentSnapshot.taskContextLength, 8)
        XCTAssertEqual(engine.currentSnapshot.llmContextLength, 8)
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "default",
            isSecureInput: false,
            focusedInputPrefix: nil,
            chatBackgroundContext: "[聊天] 下周发布新版本",
            windowTitle: "产品群"
        ))
        XCTAssertGreaterThan(engine.currentSnapshot.llmContextLength, 8)

        // Clicking into a different conversation inside the same app (empty input box + new chat messages)
        // clears stale typed text from the old thread while loading the new conversation's context silently!
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "default",
            isSecureInput: false,
            focusedInputPrefix: "",
            chatBackgroundContext: "[技术评审] 排查一下数据库慢查询原因",
            windowTitle: "技术评审"
        ))
        XCTAssertEqual(engine.currentSnapshot.taskContextLength, 0)
        XCTAssertGreaterThan(engine.currentSnapshot.llmContextLength, 10)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden, "Silent cursor-click context refresh must never pop up UI")

        // Placing cursor mid-paragraph via AX focusedInputPrefix immediately updates both typed & LLM context lengths
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "default",
            isSecureInput: false,
            focusedInputPrefix: "我们准备把索引优化一下，",
            chatBackgroundContext: "[技术评审] 排查一下数据库慢查询原因",
            windowTitle: "技术评审"
        ))
        XCTAssertEqual(engine.currentSnapshot.taskContextLength, 12)
        XCTAssertGreaterThan(engine.currentSnapshot.llmContextLength, 25)
        XCTAssertTrue(engine.currentSnapshot.llmContextPreview.contains("我们准备把索引优化一下"))
        XCTAssertTrue(engine.currentSnapshot.llmContextPreview.contains("数据库慢查询原因"))

        // Overlapping snippets already inside typed text must NOT be double-counted via windowBackground!
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "default",
            isSecureInput: false,
            focusedInputPrefix: "权限：MAC 和 DAC 策略\nReview Sandbox 方案\n这是一个测试用例示例",
            chatBackgroundContext: "权限：MAC 和 DAC 策略 | Review Sandbox 方案 | 这是一个测试用例示例",
            windowTitle: "New Week"
        ))
        XCTAssertEqual(
            engine.currentSnapshot.llmContextLength,
            engine.currentSnapshot.taskContextLength,
            "Duplicate document lines in windowBackground must be deduplicated instead of double-counted!"
        )

        engine.setSecureFieldActive(true)
        XCTAssertEqual(engine.currentSnapshot.llmContextLength, 0)
        XCTAssertEqual(engine.currentSnapshot.llmContextPreview, "")
    }

    func testMultiSyllableRollbackAndLLMMergeNeverBuriesDominantWord() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .xiaohe

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "yinwei_rank_test")

        // 1. Fresh Xiaohe `ybww` -> `因为` must be #1 in offline base candidates
        for ch in "ybww" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "因为")
        XCTAssertEqual(engine.handle(.space), .commit("因为"))

        // 2. Simulate immediate Backspace rollback (30s temporary cooldown, non-permanent) + LLM callback
        //    returning obscure `yin'wei` homophones (`引为`, `音位`, `淫威`, `隐位`, `吟味`).
        //    `因为` (base freq 900,000) MUST remain #1 instead of being banished behind them to #6!
        _ = engine.handle(.backspace)
        for ch in "ybww" { _ = engine.handle(.character(String(ch))) }
        let simulatedLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "因为", pinyin: "yin'wei", score: 12.0, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "引为", pinyin: "yin'wei", score: 8.5, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "音位", pinyin: "yin'wei", score: 8.1, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "淫威", pinyin: "yin'wei", score: 7.9, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "隐位", pinyin: "yin'wei", score: 7.2, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "吟味", pinyin: "yin'wei", score: 7.1, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
        ]
        engine.mergeLLMCandidates(
            simulatedLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? []
        )
        let mergedTop6 = engine.mergedCandidates.prefix(6).map(\.text)
        XCTAssertEqual(
            mergedTop6.first,
            "因为",
            "Temporarily rolled-back dominant word '因为' must stay #1 ahead of obscure homophones, got \(mergedTop6)"
        )
        _ = engine.handle(.escape)
    }

    func testAIRecommendationsOccupyQuarterQuotaOnFrontPages() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.pageSize = 5
        settings.scheme = .fullPinyin

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "ai_quota_test")

        // 1. Multi-syllable input with MANY offline phrases (`shijian` has dozens of phrases in 1M-word lexicon):
        //    AI-generated continuations (`时间安排`, `时间节点`, `时间管理`) must appear at slot #4 (idx 3),
        //    slot #8 (idx 7), and slot #12 (idx 11) — i.e., ~1/4 of the front window — NOT buried after all offline phrases!
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        XCTAssertGreaterThan(engine.baseCandidates.filter { $0.consumedSyllables == 2 }.count, 10)

        let multiLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "时间", pinyin: "shi'jian", score: 12.5, source: "llm_reranked", consumedSyllables: 2, annotation: "AI"),
            LLMClient.PredictedItem(text: "时间安排", pinyin: "shi'jian'an'pai", score: 11.4, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐"),
            LLMClient.PredictedItem(text: "事件", pinyin: "shi'jian", score: 11.2, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "实践", pinyin: "shi'jian", score: 11.0, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "时间节点", pinyin: "shi'jian'jie'dian", score: 10.8, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐"),
            LLMClient.PredictedItem(text: "时间管理", pinyin: "shi'jian'guan'li", score: 10.5, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐"),
        ]
        engine.mergeLLMCandidates(
            multiLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? []
        )
        let top12 = Array(engine.mergedCandidates.prefix(12))
        XCTAssertEqual(top12[0].text, "时间", "Position #1 must remain exact-length Chinese word")
        XCTAssertEqual(top12[3].text, "时间安排", "Slot #4 (Page 1) must surface the top AI推荐 continuation, got \(top12.map(\.text))")
        XCTAssertEqual(top12[3].annotation, "AI推荐")
        XCTAssertEqual(top12[7].text, "时间节点", "Slot #8 (Page 2) must surface the 2nd AI推荐 continuation, got \(top12.map(\.text))")
        XCTAssertEqual(top12[11].text, "时间管理", "Slot #12 (Page 3) must surface the 3rd AI推荐 continuation, got \(top12.map(\.text))")
        // Ordinary llm_reranked items without explicit AI annotation must NOT get spammed with a fake "AI" badge
        XCTAssertNil(top12[1].annotation, "Ordinary reranked word '事件' should not receive a default 'AI' badge")
        _ = engine.handle(.escape)

        // 2. Single-syllable incomplete initial (`h`): Chinese AI推荐 (`会议`) must win Page-1 slot #4 ahead of
        //    generic English words, AND LLM contextual rerank (`会`) must lead ahead of static `和`!
        engine.setScheme(.xiaohe)
        _ = engine.handle(.character("h"))
        let singleLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "会", pinyin: "hui", score: 12.6, source: "llm_reranked", consumedSyllables: 1, annotation: "AI"),
            LLMClient.PredictedItem(text: "hello", pinyin: "hello", score: 10.0, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
            LLMClient.PredictedItem(text: "会议", pinyin: "hui'yi", score: 11.8, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐"),
            LLMClient.PredictedItem(text: "和", pinyin: "he", score: 11.5, source: "llm_reranked", consumedSyllables: 1, annotation: nil),
            LLMClient.PredictedItem(text: "好", pinyin: "hao", score: 11.3, source: "llm_reranked", consumedSyllables: 1, annotation: nil),
        ]
        engine.mergeLLMCandidates(
            singleLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? []
        )
        let page1 = Array(engine.mergedCandidates.prefix(5))
        XCTAssertEqual(page1[0].text, "会", "Incomplete 1-letter 'h' should honor LLM contextual rerank '会' at #1, got \(page1.map(\.text))")
        XCTAssertEqual(page1[3].text, "会议", "Page-1 slot #4 should prioritize Chinese AI推荐 '会议' over English 'hello', got \(page1.map(\.text))")
        _ = engine.handle(.escape)
    }

    func testEnglishModeContextAwareCapitalization() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .xiaohe

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "en_casing_test")
        engine.setChineseMode(false)

        // 1. All lowercase input MUST produce strictly lowercase candidates (even for `Cache`, `Memory`, `API`, `BE`, `macOS`, `Google`, `The`)!
        engine.syncSurroundingPrefix("we should clear the ")
        for ch in "cac" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "cache")
        let midSentenceLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "Cache", pinyin: "cache", score: 12.0, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
            LLMClient.PredictedItem(text: "Caching", pinyin: "caching", score: 10.5, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
        ]
        engine.mergeLLMCandidates(midSentenceLLM, rawInputLength: 3, primarySpans: [])
        XCTAssertEqual(engine.mergedCandidates.first?.text, "cache")
        XCTAssertEqual(engine.mergedCandidates.dropFirst().first?.text, "caching")
        _ = engine.handle(.escape)

        // 2. Even after sentence-ending punctuation (`. ` / `! ` / `。`), lowercase input stays lowercase!
        engine.syncSurroundingPrefix("It works well. ")
        for ch in "cac" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "cache")
        _ = engine.handle(.escape)

        // 2b. Unambiguous always-capitalized English words (`Friday`, `Monday`, `January`, `English`,
        //     `China`, `Christmas`, `I`, `I'm`, `Google`, `macOS`, `MacBook`) ARE default-capitalized
        //     even when typed in lowercase, while ambiguous words (`may`, `march`) stay lowercase!
        engine.syncSurroundingPrefix("See you on ")
        for ch in "fri" { _ = engine.handle(.character(String(ch))) }
        XCTAssertTrue(
            engine.currentSnapshot.candidates.prefix(5).map(\.text).contains("Friday"),
            "Expected 'Friday' capitalized when typing 'fri', got \(engine.currentSnapshot.candidates.prefix(5).map(\.text))"
        )
        _ = engine.handle(.escape)

        for ch in "friday" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "Friday")
        _ = engine.handle(.escape)

        engine.syncSurroundingPrefix("Done! ")
        _ = engine.handle(.character("i"))
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "I")
        _ = engine.handle(.escape)

        XCTAssertEqual(InputEngine.applyEnglishCasing("friday", rawInput: "fri"), "Friday")
        XCTAssertEqual(InputEngine.applyEnglishCasing("monday", rawInput: "mon"), "Monday")
        XCTAssertEqual(InputEngine.applyEnglishCasing("january", rawInput: "jan"), "January")
        XCTAssertEqual(InputEngine.applyEnglishCasing("english", rawInput: "eng"), "English")
        XCTAssertEqual(InputEngine.applyEnglishCasing("chinese", rawInput: "chi"), "Chinese")
        XCTAssertEqual(InputEngine.applyEnglishCasing("christmas", rawInput: "chr"), "Christmas")
        XCTAssertEqual(InputEngine.applyEnglishCasing("i'm", rawInput: "i'm"), "I'm")
        XCTAssertEqual(InputEngine.applyEnglishCasing("google", rawInput: "goo"), "Google")
        XCTAssertEqual(InputEngine.applyEnglishCasing("macos", rawInput: "mac"), "macOS")
        XCTAssertEqual(InputEngine.applyEnglishCasing("macbook", rawInput: "mac"), "MacBook")
        // Ambiguous words like `may` and `march` must remain lowercase unless user types uppercase!
        XCTAssertEqual(InputEngine.applyEnglishCasing("may", rawInput: "may"), "may")
        XCTAssertEqual(InputEngine.applyEnglishCasing("march", rawInput: "mar"), "march")

        // 3. Ordinary lowercase words & generic acronyms (`api`, `be`, `memory`, `the`) stay lowercase when user did not type uppercase
        engine.syncSurroundingPrefix("call the ")
        for ch in "api" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "api")
        _ = engine.handle(.escape)

        for ch in "mac" { _ = engine.handle(.character(String(ch))) }
        XCTAssertTrue(engine.currentSnapshot.candidates.map(\.text).contains("macOS"))
        _ = engine.handle(.escape)

        XCTAssertEqual(InputEngine.applyEnglishCasing("BE", rawInput: "be"), "be")
        XCTAssertEqual(InputEngine.applyEnglishCasing("Memory", rawInput: "mem"), "memory")
        XCTAssertEqual(InputEngine.applyEnglishCasing("The", rawInput: "the"), "the")

        // 4. Explicit uppercase typed by user IS always preserved (`Cac` -> `Cache`, `API` -> `API`, `macO` -> `macOS`, `BE` -> `BE`)
        for ch in "Cac" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "Cache")
        _ = engine.handle(.escape)

        XCTAssertEqual(InputEngine.applyEnglishCasing("api", rawInput: "API"), "API")
        XCTAssertEqual(InputEngine.applyEnglishCasing("be", rawInput: "BE"), "BE")
        XCTAssertEqual(InputEngine.applyEnglishCasing("macOS", rawInput: "macO"), "macOS")
        XCTAssertEqual(InputEngine.applyEnglishCasing("the", rawInput: "The"), "The")

        // 5. Earlier sentence starting with "The ..." (or chat background ending in "？") must NEVER hijack
        //    mid-sentence lowercase "the" into capitalized "The" as a `任务词`!
        engine.clearCurrentTaskContext()
        engine.applyWindowContext(WindowContextSnapshot(
            bundleId: "en_casing_test",
            isSecureInput: false,
            focusedInputPrefix: nil,
            chatBackgroundContext: "[Chat] The server is ready. Did you check it?",
            windowTitle: "Chat"
        ))
        engine.syncSurroundingPrefix("The previous sentence ended. Now I check ")
        for ch in "the" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(
            engine.currentSnapshot.candidates.first?.text,
            "the",
            "Mid-sentence lowercase 'the' must NOT be hijacked by earlier sentence-start 'The', got \(engine.currentSnapshot.candidates.prefix(5).map(\.text))"
        )
        // Even if LLM sends "The" tagged as `任务词`, mergeLLMCandidates must normalize ordinary word to "the"!
        engine.mergeLLMCandidates(
            [LLMClient.PredictedItem(text: "The", pinyin: "the", score: 13.0, source: "llm_english", consumedSyllables: 1, annotation: "任务词")],
            rawInputLength: 3,
            primarySpans: []
        )
        XCTAssertEqual(engine.mergedCandidates.first?.text, "the")
        _ = engine.handle(.escape)
    }

    func testEnglishModeContinuousNextWordRecommendationWithAutoSpacing() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = true
        settings.autoSpaceBetweenZhAndEn = true

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "en_continuous_next_test")
        engine.setChineseMode(false)

        // 1. In English mode, Space-committed words ending in a trailing space MUST trigger next-word AI prediction,
        //    while bare spaces, newlines, and punctuation must NOT!
        XCTAssertTrue(engine.shouldTriggerNextPrediction(after: "hello "))
        XCTAssertTrue(engine.shouldTriggerNextPrediction(after: " Docker "))
        XCTAssertFalse(engine.shouldTriggerNextPrediction(after: " "))
        XCTAssertFalse(engine.shouldTriggerNextPrediction(after: "hello, "))
        XCTAssertFalse(engine.shouldTriggerNextPrediction(after: "hello."))
        XCTAssertFalse(engine.shouldTriggerNextPrediction(after: "\n"))

        // In Chinese mode, trailing space still suppresses next-word popup
        engine.setChineseMode(true)
        XCTAssertFalse(engine.shouldTriggerNextPrediction(after: "你好 "))
        XCTAssertTrue(engine.shouldTriggerNextPrediction(after: "你好"))

        // 2. Chaining English next-word AI recommendations via acceptRecommend / number key:
        //    each accepted word outputs `word + " "` with ZERO double spaces!
        engine.setChineseMode(false)
        _ = engine.handle(.character("I"))
        XCTAssertEqual(engine.handle(.space), .commit("I "))

        engine.nextPredictions = [
            Candidate(text: "want", pinyin: "want", source: .llmEnglish, annotation: "AI·EN"),
            Candidate(text: "think", pinyin: "think", source: .llmEnglish, annotation: "AI·EN"),
        ]
        engine.panelMode = .nextPredict
        engine.selectedIndex = 0
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit("want "))

        engine.nextPredictions = [
            Candidate(text: "to", pinyin: "to", source: .llmEnglish, annotation: "AI·EN"),
            Candidate(text: "a", pinyin: "a", source: .llmEnglish, annotation: "AI·EN"),
        ]
        engine.panelMode = .nextPredict
        engine.selectedIndex = 0
        XCTAssertEqual(engine.handle(.character("1")), .commit("to "))

        engine.nextPredictions = [
            Candidate(text: "build", pinyin: "build", source: .llmEnglish, annotation: "AI·EN"),
        ]
        engine.panelMode = .nextPredict
        engine.selectedIndex = 0
        XCTAssertEqual(engine.handle(.acceptRecommend), .commit("build "))

        XCTAssertEqual(engine.contextStore.currentContextText(), "I want to build ")
    }

    func testMultiSyllableSurfacesSubPhrasesAlongsideFullSentence() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.pageSize = 5
        settings.scheme = .xiaohe

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "subphrase_test")

        // 1. Xiaohe `buyciifj` (`bu'yao'chi'fan`): full sentence `不要吃饭` stays #1,
        //    AND sub-phrase `不要` appears immediately on Page 1 (not buried behind 15+ single chars!)
        for ch in "buyciifj" { _ = engine.handle(.character(String(ch))) }
        let offlinePage1 = engine.currentSnapshot.visibleCandidates.map(\.text)
        XCTAssertEqual(offlinePage1.first, "不要吃饭", "Full sentence must remain #1, got \(offlinePage1)")
        XCTAssertTrue(offlinePage1.contains("不要"), "Sub-phrase '不要' must appear on Page 1, got \(offlinePage1)")

        // 2. After LLM merge callback, `不要` must STILL remain on Page 1 alongside `不要吃饭`!
        let simulatedLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "不要吃饭", pinyin: "bu'yao'chi'fan", score: 11.5, source: "llm_reranked", consumedSyllables: 4, annotation: "AI"),
            LLMClient.PredictedItem(text: "不要", pinyin: "bu'yao", score: 10.8, source: "llm_reranked", consumedSyllables: 2, annotation: nil),
            LLMClient.PredictedItem(text: "不", pinyin: "bu", score: 9.5, source: "llm_reranked", consumedSyllables: 1, annotation: nil),
        ]
        engine.mergeLLMCandidates(
            simulatedLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? []
        )
        let mergedPage1 = engine.currentSnapshot.visibleCandidates.map(\.text)
        XCTAssertEqual(mergedPage1.first, "不要吃饭", "Full sentence must remain #1 after LLM merge, got \(mergedPage1)")
        XCTAssertTrue(mergedPage1.contains("不要"), "Sub-phrase '不要' must stay on Page 1 after LLM merge, got \(mergedPage1)")

        // 3. Selecting `不要` from Page 1 commits it to `committedPrefix` and keeps `iifj` (`chi'fan`) composing!
        let buYaoOffset = mergedPage1.firstIndex(of: "不要")!
        XCTAssertEqual(engine.selectCandidateOnCurrentPage(pageOffset: buYaoOffset), .handled)
        XCTAssertEqual(engine.currentSnapshot.committedPrefix, "不要")
        XCTAssertEqual(engine.currentSnapshot.rawInput, "iifj")
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "吃饭")
        XCTAssertEqual(engine.handle(.space), .commit("不要吃饭"))
    }

    func testEnglishModePrioritizesShortestMatchingWords() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .xiaohe

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "en_short_first_test")
        engine.setChineseMode(false)

        // 1. `ca`: short common words (`can`/`car`/`case`/`call`) must outrank long `callback`
        for ch in "ca" { _ = engine.handle(.character(String(ch))) }
        let caCands = engine.currentSnapshot.candidates.map(\.text)
        let idxCan = caCands.firstIndex(of: "can") ?? Int.max
        let idxCallback = caCands.firstIndex(of: "callback") ?? Int.max
        XCTAssertLessThan(idxCan, idxCallback, "Expected short 'can' ahead of long 'callback', got \(caCands.prefix(8))")
        _ = engine.handle(.escape)

        // 2. `pa`: short common words (`page`/`pass`/`path`) must outrank long `password`/`package`
        for ch in "pa" { _ = engine.handle(.character(String(ch))) }
        let paCands = engine.currentSnapshot.candidates.map(\.text)
        let idxPass = paCands.firstIndex(of: "pass") ?? Int.max
        let idxPassword = paCands.firstIndex(of: "password") ?? Int.max
        XCTAssertLessThan(idxPass, idxPassword, "Expected short 'pass' ahead of long 'password', got \(paCands.prefix(8))")
        _ = engine.handle(.escape)

        // 3. `co`: short `code`/`cool`/`copy` must outrank longer `context`/`commit`
        for ch in "co" { _ = engine.handle(.character(String(ch))) }
        let coCands = engine.currentSnapshot.candidates.map(\.text)
        let idxCode = coCands.firstIndex(of: "code") ?? Int.max
        let idxContext = coCands.firstIndex(of: "context") ?? Int.max
        XCTAssertLessThan(idxCode, idxContext, "Expected short 'code' ahead of longer 'context', got \(coCands.prefix(8))")
        _ = engine.handle(.escape)

        // 4. Complete word `be` MUST be #1 (lowercase `be`, never `BE` or `before`), even when LLM ranks `before` higher!
        for ch in "be" { _ = engine.handle(.character(String(ch))) }
        XCTAssertEqual(engine.currentSnapshot.candidates.first?.text, "be")
        engine.mergeLLMCandidates(
            [
                LLMClient.PredictedItem(text: "before", pinyin: "before", score: 13.5, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
                LLMClient.PredictedItem(text: "because", pinyin: "because", score: 12.8, source: "llm_english", consumedSyllables: 1, annotation: "AI·EN"),
                LLMClient.PredictedItem(text: "BE", pinyin: "be", score: 9.0, source: "llm_english", consumedSyllables: 1, annotation: nil),
            ],
            rawInputLength: 2,
            primarySpans: []
        )
        XCTAssertEqual(
            engine.mergedCandidates.first?.text,
            "be",
            "Exact complete word 'be' must always stay #1 ahead of 'before', got \(engine.mergedCandidates.prefix(5).map(\.text))"
        )
        _ = engine.handle(.escape)
    }

    func testConfidenceTieredAICandidatePromotionAndLayeredFreeze() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dbPath = projectRoot.appendingPathComponent("data/lexicon.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw XCTSkip("lexicon.sqlite not present")
        }

        let store = LexiconStore(lexiconPath: dbPath, userDBPath: nil)
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.pageSize = 9
        settings.scheme = .fullPinyin

        let engine = InputEngine(lexicon: store, settings: settings, persistSettings: false)
        engine.activateTask(id: "confidence_tier_test")

        // 1. Multi-syllable (`shijian`):
        //    - Ultra-high-confidence (`llmLogp >= -1.2`) `AI推荐` claims #1 when fast (`freezeTopCount == 0`).
        //    - High-confidence (`-2.5 <= llmLogp < -1.2`) `AI推荐` lands right at #3 (after ultra-high #1 & exact #2),
        //      NOT buried in the #4/#8 auxiliary jail!
        //    - Ordinary (`llmLogp < -2.5`) `AI推荐` stays in the #4 auxiliary quota slot.
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        let offlineFirst = engine.mergedCandidates[0].text
        let multiLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "时间安排", pinyin: "shi'jian'an'pai", score: 13.8, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐", llmLogp: -0.82),
            LLMClient.PredictedItem(text: "时间", pinyin: "shi'jian", score: 13.1, source: "llm_reranked", consumedSyllables: 2, annotation: "AI", llmLogp: -1.05),
            LLMClient.PredictedItem(text: "时间节点", pinyin: "shi'jian'jie'dian", score: 11.4, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐", llmLogp: -1.85),
            LLMClient.PredictedItem(text: "事件", pinyin: "shi'jian", score: 10.2, source: "llm_reranked", consumedSyllables: 2, annotation: nil, llmLogp: -4.10),
            LLMClient.PredictedItem(text: "时间管理", pinyin: "shi'jian'guan'li", score: 9.5, source: "llm_generated", consumedSyllables: 2, annotation: "AI推荐", llmLogp: -3.20),
        ]
        engine.mergeLLMCandidates(
            multiLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? [],
            freezeTopCount: 0
        )
        let top5 = Array(engine.mergedCandidates.prefix(5).map(\.text))
        XCTAssertEqual(top5[0], "时间安排", "Ultra-high-conf AI推荐 must reach #1 on fast arrival, got \(top5)")
        XCTAssertEqual(top5[1], "时间", "Exact AI match should follow at #2, got \(top5)")
        XCTAssertEqual(top5[2], "时间节点", "High-conf AI推荐 (-1.85) should land at #3 instead of #4/#8, got \(top5)")
        XCTAssertEqual(top5[3], "时间管理", "Ordinary AI推荐 (-3.20) should keep the #4 auxiliary slot, got \(top5)")
        _ = engine.handle(.escape)

        // 2. Layered stability guard (`freezeTopCount == 1`, medium latency 240ms..480ms):
        //    #1 stays locked to offline first word (protecting Space bar!), while ultra-high-conf `时间安排`
        //    immediately surfaces at #2 instead of being trapped at #4+!
        for ch in "shijian" { _ = engine.handle(.character(String(ch))) }
        engine.mergeLLMCandidates(
            multiLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? [],
            freezeTopCount: 1
        )
        let mediumTop4 = Array(engine.mergedCandidates.prefix(4).map(\.text))
        XCTAssertEqual(mediumTop4[0], offlineFirst, "Medium-latency freezeTopCount=1 must lock #1 against Space-bar flash")
        XCTAssertEqual(mediumTop4[1], "时间安排", "Ultra-high-conf AI推荐 must immediately take #2 when #1 is frozen, got \(mediumTop4)")
        XCTAssertEqual(mediumTop4[2], "时间节点", "High-conf AI推荐 must take #3 when #1 is frozen, got \(mediumTop4)")
        _ = engine.handle(.escape)

        // 3. Single-syllable incomplete initial (`sh`):
        //    Ultra-high-conf `输入法` (`-0.72`) claims #1; high-conf `输入` (`-1.75`) lands in #2/#3!
        engine.setScheme(.fullPinyin)
        for ch in "sh" { _ = engine.handle(.character(String(ch))) }
        let singleLLM: [LLMClient.PredictedItem] = [
            LLMClient.PredictedItem(text: "输入法", pinyin: "shu'ru'fa", score: 13.6, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐", llmLogp: -0.72),
            LLMClient.PredictedItem(text: "输", pinyin: "shu", score: 12.2, source: "llm_reranked", consumedSyllables: 1, annotation: "AI", llmLogp: -1.10),
            LLMClient.PredictedItem(text: "输入", pinyin: "shu'ru", score: 11.5, source: "llm_generated", consumedSyllables: 1, annotation: "AI推荐", llmLogp: -1.75),
            LLMClient.PredictedItem(text: "是", pinyin: "shi", score: 9.2, source: "llm_reranked", consumedSyllables: 1, annotation: nil, llmLogp: -5.20),
        ]
        engine.mergeLLMCandidates(
            singleLLM,
            rawInputLength: engine.rawInput.count,
            primarySpans: engine.currentSegmentations.first?.spans ?? [],
            freezeTopCount: 0
        )
        let shTop4 = Array(engine.mergedCandidates.prefix(4).map(\.text))
        XCTAssertEqual(shTop4[0], "输入法", "Ultra-high-conf proactive AI '输入法' should reach #1 for 'sh', got \(shTop4)")
        XCTAssertEqual(shTop4[1], "输", "Exact ultra-high-conf '输' should sit at #2, got \(shTop4)")
        XCTAssertEqual(shTop4[2], "输入", "High-conf '输入' should land at #3, got \(shTop4)")
        _ = engine.handle(.escape)
    }

    func testChineseModeTabCommitsSelectedOrFirstCandidateWhileComposing() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "zh_tab_commit_test")

        for ch in "nihao" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertTrue(engine.currentSnapshot.isChineseMode)
        XCTAssertEqual(engine.currentSnapshot.mode, .composing)
        let firstWord = engine.currentSnapshot.candidates.first?.text ?? ""
        XCTAssertEqual(firstWord, "你好")
        XCTAssertEqual(engine.handle(.tab), .commit("你好"))
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
    }

    func testFocusSwitchCommitCurrentCompositionHonorsSelectionAndIsIdempotent() {
        var settings = SmartPinyinSettings()
        settings.enableLLMPrediction = false
        settings.enableNextInputPrediction = false
        settings.scheme = .fullPinyin

        let engine = InputEngine(
            lexicon: LexiconStore(userDBPath: nil),
            contextStore: TaskContextStore(),
            settings: settings,
            persistSettings: false
        )
        engine.activateTask(id: "focus_commit_test")

        // 1. Default first candidate commits cleanly on focus departure, and second call is a safe no-op.
        for ch in "nihao" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertEqual(engine.commitCurrentCompositionWithoutNextPredict(), .commit("你好"))
        XCTAssertFalse(engine.isComposing)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
        XCTAssertEqual(engine.commitCurrentCompositionWithoutNextPredict(), .passThrough)

        // 2. If user highlighted candidate #2 via arrow key before switching focus, commit the highlighted word!
        for ch in "shi" {
            XCTAssertEqual(engine.handle(.character(String(ch))), .handled)
        }
        XCTAssertGreaterThanOrEqual(engine.currentSnapshot.candidates.count, 2)
        let secondWord = engine.currentSnapshot.candidates[1].text
        XCTAssertEqual(engine.handle(.arrowRight), .handled)
        XCTAssertEqual(engine.commitCurrentCompositionWithoutNextPredict(), .commit(secondWord))
        XCTAssertFalse(engine.isComposing)
        XCTAssertEqual(engine.currentSnapshot.mode, .hidden)
    }
}
