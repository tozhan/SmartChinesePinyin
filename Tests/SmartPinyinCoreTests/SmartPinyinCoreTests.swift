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
}
