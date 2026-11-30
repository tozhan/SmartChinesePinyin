import Foundation
import SQLite3

/// High-speed offline Chinese lexicon backed by bundled SQLite (`lexicon.sqlite`)
/// plus a local writable user-history SQLite database (`user_history.sqlite`).
/// 100% offline — zero network calls.
public final class LexiconStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private var userDB: OpaquePointer?
    private let lock = NSLock()

    // Reusable prepared statements & bounded in-memory query cache for < 1ms fast-typing latency
    private var stmtExactDB: OpaquePointer?
    private var stmtExactUser: OpaquePointer?
    private var stmtUpsertUser: OpaquePointer?
    private var stmtPrefixDB: OpaquePointer?
    private var stmtInitialsDB: OpaquePointer?
    private var stmtInitialsUser: OpaquePointer?
    private var stmtEnglishDB: OpaquePointer?
    private var stmtEnglishUser: OpaquePointer?

    private var exactCache: [String: [LexiconEntry]] = [:]
    private var flexCache: [String: [LexiconEntry]] = [:]
    private var englishCache: [String: [LexiconEntry]] = [:]
    private let maxCacheEntries = 512

    // Strict storage caps for writable `user_history.sqlite` (prevents unbounded disk growth)
    public let maxUserWordEntries: Int
    public let maxUserDBSizeBytes: Int
    private let pruneCheckInterval: Int
    private var userDBPathStored: String?
    private var writesSinceLastPrune: Int = 0

    public struct UserDBStats: Sendable {
        public let rowCount: Int
        public let maxEntries: Int
        public let dbFileBytes: Int64
        public let walFileBytes: Int64
        public let maxBytes: Int

        public init(rowCount: Int, maxEntries: Int, dbFileBytes: Int64, walFileBytes: Int64, maxBytes: Int) {
            self.rowCount = rowCount
            self.maxEntries = maxEntries
            self.dbFileBytes = dbFileBytes
            self.walFileBytes = walFileBytes
            self.maxBytes = maxBytes
        }

        public var totalDiskBytes: Int64 { dbFileBytes + walFileBytes }
    }

    public private(set) var isLoaded: Bool = false
    public private(set) var entryCount: Int = 0

    /// Built-in minimal fallback vocabulary used ONLY if `lexicon.sqlite` hasn't been generated yet
    /// (e.g. during isolated unit tests before running build_lexicon.py).
    private static let fallbackVocab: [(word: String, pinyin: String, freq: Int)] = [
        ("你", "ni", 900000), ("好", "hao", 950000), ("你好", "ni'hao", 850000),
        ("我", "wo", 990000), ("们", "men", 800000), ("我们", "wo'men", 920000),
        ("是", "shi", 980000), ("的", "de", 999000), ("了", "le", 970000),
        ("在", "zai", 960000), ("和", "he", 910000), ("有", "you", 940000),
        ("今", "jin", 600000), ("天", "tian", 750000), ("今天", "jin'tian", 880000),
        ("气", "qi", 650000), ("天气", "tian'qi", 720000), ("很", "hen", 860000),
        ("很好", "hen'hao", 700000), ("世", "shi", 550000), ("界", "jie", 540000),
        ("世界", "shi'jie", 760000), ("中", "zhong", 820000), ("文", "wen", 700000),
        ("中文", "zhong'wen", 780000), ("输", "shu", 500000), ("入", "ru", 520000),
        ("法", "fa", 580000), ("输入", "shu'ru", 750000), ("输入法", "shu'ru'fa", 820000),
        ("小", "xiao", 790000), ("鹤", "he", 350000), ("双", "shuang", 450000),
        ("拼", "pin", 480000), ("双拼", "shuang'pin", 720000), ("小鹤双拼", "xiao'he'shuang'pin", 850000),
        ("全", "quan", 620000), ("全拼", "quan'pin", 700000), ("拼", "pin", 480000),
        ("音", "yin", 500000), ("拼音", "pin'yin", 760000), ("本", "ben", 640000),
        ("地", "di", 720000), ("本地", "ben'di", 740000), ("预", "yu", 460000),
        ("测", "ce", 470000), ("预测", "yu'ce", 730000), ("模", "mo", 480000),
        ("型", "xing", 500000), ("模型", "mo'xing", 750000), ("大", "da", 880000),
        ("大模型", "da'mo'xing", 790000), ("搜", "sou", 420000), ("狗", "gou", 400000),
        ("搜狗", "sou'gou", 740000), ("西", "xi", 600000), ("安", "an", 650000),
        ("西安", "xi'an", 710000), ("先", "xian", 730000), ("方", "fang", 660000),
        ("案", "an", 560000), ("方案", "fang'an", 760000), ("反", "fan", 550000),
        ("感", "gan", 610000), ("反感", "fan'gan", 450000), ("开", "kai", 780000),
        ("会", "hui", 850000), ("开会", "kai'hui", 770000), ("发", "fa", 740000),
        ("开发", "kai'fa", 780000), ("女", "nv", 620000), ("人", "ren", 920000),
        ("女人", "nv'ren", 680000), ("绿", "lv", 490000), ("色", "se", 520000),
        ("绿色", "lv'se", 650000), ("省", "sheng", 530000), ("略", "lve", 420000),
        ("省略", "sheng'lve", 600000), ("上", "shang", 840000), ("下", "xia", 830000),
        ("上下文", "shang'xia'wen", 750000), ("任", "ren", 520000), ("务", "wu", 540000),
        ("任务", "ren'wu", 740000), ("项", "xiang", 560000), ("目", "mu", 580000),
        ("项目", "xiang'mu", 770000), ("评", "ping", 480000), ("审", "shen", 470000),
        ("评审", "ping'shen", 700000), ("产", "chan", 550000), ("品", "pin", 540000),
        ("产品", "chan'pin", 760000), ("长", "chang", 660000), ("长安", "chang'an", 620000),
        ("静", "jing", 500000), ("安静", "an'jing", 670000),
    ]

    public init(lexiconPath: String? = SmartPinyinPaths.resolveLexiconPath(),
                userDBPath: String? = SmartPinyinPaths.userDBPath(),
                maxUserWordEntries: Int = 20_000,
                maxUserDBSizeBytes: Int = 20 * 1024 * 1024,
                pruneCheckInterval: Int = 100) {
        self.maxUserWordEntries = max(20, maxUserWordEntries)
        self.maxUserDBSizeBytes = max(256 * 1024, maxUserDBSizeBytes)
        self.pruneCheckInterval = max(5, pruneCheckInterval)

        if let lexiconPath, FileManager.default.fileExists(atPath: lexiconPath) {
            if sqlite3_open_v2(lexiconPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
                // Memory-map read-only lexicon DB & give generous page cache for zero-disk-stall fast typing
                sqlite3_exec(db, "PRAGMA mmap_size = 33554432; PRAGMA cache_size = -16000; PRAGMA temp_store = MEMORY;", nil, nil, nil)
                isLoaded = true
                entryCount = countEntries()
                prepareReadStatements()
            }
        }
        if let userDBPath {
            self.userDBPathStored = userDBPath
            openUserDB(path: userDBPath)
        }
    }

    deinit {
        finalizeStatements()
        if let userDB {
            sqlite3_wal_checkpoint_v2(userDB, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(userDB)
        }
        if let db { sqlite3_close(db) }
    }

    private func prepareReadStatements() {
        if let db {
            sqlite3_prepare_v2(db, "SELECT word, pinyin, freq FROM entries WHERE pinyin = ?1 ORDER BY freq DESC LIMIT ?2;", -1, &stmtExactDB, nil)
            sqlite3_prepare_v2(db, "SELECT word, pinyin, freq FROM entries WHERE pinyin >= ?1 AND pinyin < ?2 AND char_len = ?3 ORDER BY freq DESC LIMIT ?4;", -1, &stmtPrefixDB, nil)
            sqlite3_prepare_v2(db, "SELECT word, pinyin, freq FROM entries WHERE initials = ?1 AND char_len = ?2 ORDER BY freq DESC LIMIT ?3;", -1, &stmtInitialsDB, nil)
            sqlite3_prepare_v2(db, "SELECT word, lower_word, freq FROM english_words WHERE lower_word >= ?1 AND lower_word < ?2 ORDER BY (lower_word = ?1) DESC, freq DESC LIMIT ?3;", -1, &stmtEnglishDB, nil)
        }
    }

    private func prepareUserStatements() {
        if let userDB {
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count FROM user_words WHERE pinyin = ?1 ORDER BY count DESC, last_used DESC LIMIT ?2;", -1, &stmtExactUser, nil)
            sqlite3_prepare_v2(userDB, "INSERT INTO user_words (word, pinyin, initials, count, last_used) VALUES (?1, ?2, ?3, 1, ?4) ON CONFLICT(word, pinyin) DO UPDATE SET count = count + 1, last_used = excluded.last_used;", -1, &stmtUpsertUser, nil)
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count FROM user_words WHERE initials = ?1 ORDER BY count DESC LIMIT ?2;", -1, &stmtInitialsUser, nil)
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count FROM user_words WHERE initials = '__en__' AND pinyin >= ?1 AND pinyin < ?2 ORDER BY (pinyin = ?1) DESC, count DESC, last_used DESC LIMIT ?3;", -1, &stmtEnglishUser, nil)
        }
    }

    private func finalizeStatements() {
        let stmts = [stmtExactDB, stmtExactUser, stmtUpsertUser, stmtPrefixDB, stmtInitialsDB, stmtInitialsUser, stmtEnglishDB, stmtEnglishUser]
        for s in stmts where s != nil { sqlite3_finalize(s) }
    }

    private func clearCachesLocked() {
        exactCache.removeAll(keepingCapacity: true)
        flexCache.removeAll(keepingCapacity: true)
        englishCache.removeAll(keepingCapacity: true)
    }

    private func openUserDB(path: String) {
        if sqlite3_open_v2(path, &userDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            // Enable INCREMENTAL auto-vacuum once on existing DBs so freed pages actually return to disk
            let currentAutoVac = querySingleInt64(db: userDB, sql: "PRAGMA auto_vacuum;")
            if currentAutoVac != 2 {
                sqlite3_exec(userDB, "PRAGMA auto_vacuum = INCREMENTAL; VACUUM;", nil, nil, nil)
            }

            // Hard SQLite storage guardrails: bound WAL journal (2 MB), auto-checkpoint (~800 KB),
            // and hard max_page_count ceiling (`maxUserDBSizeBytes / pageSize`)
            let pageSize = max(4096, Int(querySingleInt64(db: userDB, sql: "PRAGMA page_size;")))
            let maxPages = max(64, maxUserDBSizeBytes / pageSize)
            let journalLimit = min(2 * 1024 * 1024, max(256 * 1024, maxUserDBSizeBytes / 4))
            sqlite3_exec(
                userDB,
                """
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;
                PRAGMA journal_size_limit = \(journalLimit);
                PRAGMA wal_autocheckpoint = 200;
                PRAGMA max_page_count = \(maxPages);
                """,
                nil, nil, nil
            )

            let createSQL = """
            CREATE TABLE IF NOT EXISTS user_words (
                word TEXT NOT NULL,
                pinyin TEXT NOT NULL,
                initials TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 1,
                last_used REAL NOT NULL,
                PRIMARY KEY (word, pinyin)
            );
            CREATE INDEX IF NOT EXISTS idx_user_pinyin ON user_words(pinyin, count DESC);
            CREATE INDEX IF NOT EXISTS idx_user_initials ON user_words(initials, count DESC);
            CREATE INDEX IF NOT EXISTS idx_user_evict ON user_words(count ASC, last_used ASC);
            """
            sqlite3_exec(userDB, createSQL, nil, nil, nil)
            prepareUserStatements()

            // Compact any leftover WAL and enforce limits cleanly on startup
            pruneUserDBIfNeededLocked(forceCheckpoint: true)
        }
    }

    private func querySingleInt64(db: OpaquePointer?, sql: String) -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return 0
    }

    /// Enforce row-count (LFU+LRU) and disk-size ceilings on `user_history.sqlite`,
    /// reclaiming freed pages via incremental vacuum and truncating the WAL journal.
    private func pruneUserDBIfNeededLocked(forceCheckpoint: Bool = false) {
        guard let userDB else { return }

        let rowCount = Int(querySingleInt64(db: userDB, sql: "SELECT COUNT(*) FROM user_words;"))
        let pageCount = Int(querySingleInt64(db: userDB, sql: "PRAGMA page_count;"))
        let pageSize = max(4096, Int(querySingleInt64(db: userDB, sql: "PRAGMA page_size;")))
        let dbBytes = pageCount * pageSize
        let softByteLimit = Int(Double(maxUserDBSizeBytes) * 0.80)

        var didDelete = false
        if rowCount > maxUserWordEntries || dbBytes > softByteLimit {
            let targetRows = Int(Double(maxUserWordEntries) * 0.80)
            let deleteByCount = max(0, rowCount - targetRows)
            let deleteBySize = (dbBytes > softByteLimit) ? max(1, rowCount / 5) : 0
            let toDelete = min(rowCount, max(deleteByCount, deleteBySize))
            if toDelete > 0 {
                // Evict least-frequently used & oldest entries first (preserves high-frequency favorite words!)
                let delSQL = """
                DELETE FROM user_words
                WHERE rowid IN (
                    SELECT rowid FROM user_words
                    ORDER BY count ASC, last_used ASC
                    LIMIT \(toDelete)
                );
                """
                sqlite3_exec(userDB, delSQL, nil, nil, nil)
                didDelete = true
            }
        }

        if didDelete {
            sqlite3_exec(userDB, "PRAGMA incremental_vacuum(256);", nil, nil, nil)
            clearCachesLocked()
        }

        if didDelete || forceCheckpoint {
            sqlite3_wal_checkpoint_v2(userDB, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        }
    }

    /// Inspect current personal dictionary row count and actual disk footprint (`sqlite` + `-wal`).
    public func userDBStats() -> UserDBStats {
        lock.lock()
        defer { lock.unlock() }
        let rows = Int(querySingleInt64(db: userDB, sql: "SELECT COUNT(*) FROM user_words;"))
        var dbBytes: Int64 = 0
        var walBytes: Int64 = 0
        if let path = userDBPathStored {
            let fm = FileManager.default
            if let attr = try? fm.attributesOfItem(atPath: path), let sz = attr[.size] as? NSNumber {
                dbBytes = sz.int64Value
            }
            if let walAttr = try? fm.attributesOfItem(atPath: path + "-wal"), let sz = walAttr[.size] as? NSNumber {
                walBytes = sz.int64Value
            }
        }
        return UserDBStats(
            rowCount: rows,
            maxEntries: maxUserWordEntries,
            dbFileBytes: dbBytes,
            walFileBytes: walBytes,
            maxBytes: maxUserDBSizeBytes
        )
    }

    /// Manually compact & truncate `user_history.sqlite` (and enforce row/size caps immediately).
    @discardableResult
    public func compactUserDB() -> UserDBStats {
        lock.lock()
        pruneUserDBIfNeededLocked(forceCheckpoint: true)
        if let userDB {
            sqlite3_exec(userDB, "PRAGMA incremental_vacuum; PRAGMA optimize;", nil, nil, nil)
            sqlite3_wal_checkpoint_v2(userDB, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        }
        lock.unlock()
        return userDBStats()
    }

    private func countEntries() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM entries;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int64(stmt, 0))
            }
        }
        return 0
    }

    /// Record a committed Chinese or English word locally so personal vocabulary rises naturally over time.
    public func recordUsage(word: String, pinyin: String) {
        guard !word.isEmpty, !pinyin.isEmpty else { return }
        let isASCII = word.allSatisfy(\.isASCII)
        let normKey: String
        let initials: String
        if isASCII {
            normKey = word.lowercased()
            initials = "__en__"
        } else {
            let syllables = pinyin.split(separator: "'").map(String.init)
            guard !syllables.isEmpty else { return }
            normKey = pinyin
            initials = syllables.compactMap(\.first).map(String.init).joined()
        }
        let now = Date().timeIntervalSince1970

        lock.lock()
        defer { lock.unlock() }
        guard let stmt = stmtUpsertUser else { return }

        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, word, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, normKey, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, initials, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, now)
        let stepRes = sqlite3_step(stmt)

        // If SQLite hit hard `max_page_count` (SQLITE_FULL), prune immediately and retry once cleanly
        if stepRes == SQLITE_FULL {
            pruneUserDBIfNeededLocked(forceCheckpoint: true)
            sqlite3_reset(stmt)
            sqlite3_step(stmt)
        } else {
            writesSinceLastPrune += 1
            if writesSinceLastPrune >= pruneCheckInterval {
                writesSinceLastPrune = 0
                pruneUserDBIfNeededLocked(forceCheckpoint: true)
            }
        }
        clearCachesLocked()
    }

    public struct LexiconEntry: Sendable {
        public let word: String
        public let pinyin: String
        public let freq: Double
        public let isUserWord: Bool
    }

    /// Lookup offline English words matching `prefix` (case-insensitive), merging personal history
    /// + bundled `english_words` table in `lexicon.sqlite`.
    public func lookupEnglish(prefix: String, limit: Int = 8) -> [LexiconEntry] {
        let low = prefix.lowercased()
        guard !low.isEmpty else { return [] }
        let upper = low + "\u{7f}"
        let cacheKey = "\(low)|\(limit)"

        lock.lock()
        defer { lock.unlock() }

        if let cached = englishCache[cacheKey] {
            return cached
        }

        var results: [LexiconEntry] = []
        var seenLower = Set<String>()

        // 1. User-learned English words matching prefix
        if let stmt = stmtEnglishUser {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, low, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, upper, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 3, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    let cnt = Double(sqlite3_column_int64(stmt, 2))
                    if seenLower.insert(p).inserted {
                        results.append(LexiconEntry(
                            word: w,
                            pinyin: p,
                            freq: 600_000.0 + cnt * 80_000.0,
                            isUserWord: true
                        ))
                    }
                }
            }
        }

        // 2. Main offline `english_words` table
        if let stmt = stmtEnglishDB {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, low, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, upper, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 3, Int32(limit * 2))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let lPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let l = String(cString: lPtr)
                    let f = Double(sqlite3_column_int64(stmt, 2))
                    if seenLower.insert(l).inserted {
                        results.append(LexiconEntry(word: w, pinyin: l, freq: f, isUserWord: false))
                        if results.count >= limit { break }
                    }
                }
            }
        }

        let finalRes = Array(results.prefix(limit))
        if englishCache.count >= maxCacheEntries { englishCache.removeAll(keepingCapacity: true) }
        englishCache[cacheKey] = finalRes
        return finalRes
    }

    public func hasEnglishPrefix(_ prefix: String) -> Bool {
        !lookupEnglish(prefix: prefix, limit: 1).isEmpty
    }

    /// Extract unique ASCII words / identifiers (e.g. `lldb-rpc-server`, `SmartPinyinIM`, `KVCache`)
    /// from the current task context that start with `prefix` (most recent first).
    public static func extractContextEnglishWords(from context: String, prefix: String, limit: Int = 4) -> [String] {
        let low = prefix.lowercased()
        guard low.count >= 2, !context.isEmpty else { return [] }
        let scalars = Array(context.unicodeScalars)
        var tokens: [String] = []
        var cur = ""

        func isIdentStart(_ u: UnicodeScalar) -> Bool {
            (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122)
        }
        func isIdentCont(_ u: UnicodeScalar) -> Bool {
            isIdentStart(u) || (u.value >= 48 && u.value <= 57) || u == "_" || u == "-" || u == "." || u == "+"
        }

        for u in scalars {
            if cur.isEmpty {
                if isIdentStart(u) { cur.unicodeScalars.append(u) }
            } else if isIdentCont(u) {
                cur.unicodeScalars.append(u)
            } else {
                let trimmed = cur.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
                if trimmed.count >= 2 { tokens.append(trimmed) }
                cur = ""
            }
        }
        if !cur.isEmpty {
            let trimmed = cur.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
            if trimmed.count >= 2 { tokens.append(trimmed) }
        }

        var results: [String] = []
        var seen = Set<String>()
        for tok in tokens.reversed() {
            let tl = tok.lowercased()
            if tl.hasPrefix(low) && seen.insert(tl).inserted {
                results.append(tok)
                if results.count >= limit { break }
            }
        }
        return results
    }

    /// Calibrated personal-history frequency boost so a single accidental commit (`count == 1`)
    /// gives only a mild nudge instead of catapulting rare characters above everyday vocabulary
    /// (like `就`, `家`, `几`, `机`), while genuinely repeated phrases (`count >= 3`) rise smoothly.
    private static func calibratedUserBoost(count: Double) -> Double {
        if count <= 1.0 { return 12_000.0 }
        if count <= 2.0 { return 30_000.0 }
        return min(600_000.0, 30_000.0 + (count - 2.0) * 35_000.0)
    }

    /// Exact syllable-sequence lookup (e.g. `["ni", "hao"]` -> `"ni'hao"`).
    public func lookupExact(syllables: [String], limit: Int = 20) -> [LexiconEntry] {
        guard !syllables.isEmpty else { return [] }
        let key = syllables.map { PinyinTable.normalizeSyllable($0) }.joined(separator: "'")
        let cacheKey = "\(key)|\(limit)"

        lock.lock()
        defer { lock.unlock() }

        if let cached = exactCache[cacheKey] {
            return cached
        }

        // 1. Collect user history counts for this exact pinyin key
        var userCounts: [String: (pinyin: String, count: Double)] = [:]
        if let stmt = stmtExactUser {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(max(limit * 2, 32)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    let cnt = Double(sqlite3_column_int64(stmt, 2))
                    if let prev = userCounts[w] {
                        if cnt > prev.count { userCounts[w] = (p, cnt) }
                    } else {
                        userCounts[w] = (p, cnt)
                    }
                }
            }
        }

        // 2. Main offline SQLite lexicon blended with calibrated user boost
        var results: [LexiconEntry] = []
        var seen = Set<String>()
        if let stmt = stmtExactDB {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(max(limit + userCounts.count, limit)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    let baseFreq = Double(sqlite3_column_int64(stmt, 2))
                    if seen.insert(w).inserted {
                        if let u = userCounts[w] {
                            let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                            results.append(LexiconEntry(word: w, pinyin: p, freq: boosted, isUserWord: u.count >= 3.0))
                        } else {
                            results.append(LexiconEntry(word: w, pinyin: p, freq: baseFreq, isUserWord: false))
                        }
                    }
                }
            }
        } else if db == nil {
            for item in Self.fallbackVocab where item.pinyin == key {
                if seen.insert(item.word).inserted {
                    let baseFreq = Double(item.freq)
                    if let u = userCounts[item.word] {
                        let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                        results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: boosted, isUserWord: u.count >= 3.0))
                    } else {
                        results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: baseFreq, isUserWord: false))
                    }
                }
            }
        }

        // 3. Append any personal words not present in the base corpus
        for (w, u) in userCounts where seen.insert(w).inserted {
            results.append(LexiconEntry(
                word: w,
                pinyin: u.pinyin,
                freq: Self.calibratedUserBoost(count: u.count),
                isUserWord: u.count >= 3.0
            ))
        }

        results.sort { $0.freq > $1.freq }
        let finalRes = Array(results.prefix(limit))
        if exactCache.count >= maxCacheEntries { exactCache.removeAll(keepingCapacity: true) }
        exactCache[cacheKey] = finalRes
        return finalRes
    }

    /// Lookup where one or more spans may be partial prefixes / abbreviated initials (简拼 or mid-syllable typing).
    public func lookupFlexible(spans: [PinyinSpan], limit: Int = 20) -> [LexiconEntry] {
        guard !spans.isEmpty else { return [] }
        if spans.allSatisfy(\.isComplete) {
            return lookupExact(syllables: spans.map(\.syllable), limit: limit)
        }

        let initials = spans.compactMap { $0.syllable.first }.map(String.init).joined()
        let charLen = spans.count
        let cacheKey = spans.map { "\($0.syllable):\($0.isComplete ? 1 : 0)" }.joined(separator: "'") + "|\(limit)"

        lock.lock()
        defer { lock.unlock() }

        if let cached = flexCache[cacheKey] {
            return cached
        }

        // Collect matching user words up front so both prefix-range and initials-index paths blend cleanly
        var userCounts: [String: (pinyin: String, count: Double)] = [:]
        if let stmt = stmtInitialsUser {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, initials, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(max(limit * 2, 48)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    let cnt = Double(sqlite3_column_int64(stmt, 2))
                    if matchesSpans(pinyin: p, spans: spans) {
                        if let prev = userCounts[w] {
                            if cnt > prev.count { userCounts[w] = (p, cnt) }
                        } else {
                            userCounts[w] = (p, cnt)
                        }
                    }
                }
            }
        }

        // CRITICAL PERF: For 1-char incomplete prefix (e.g. "s", "sh", "zh", "w"), NEVER use a pinyin range
        // query (`pinyin >= 's' AND pinyin < 's\x7f' ORDER BY freq DESC`), which forces a 12ms SQLite temp B-tree sort!
        // Instead use the exact covering index `idx_initials_len_freq (initials, char_len, freq DESC)` (< 0.1ms)!
        let usePrefixRange = (charLen >= 2) && spans.dropLast().allSatisfy(\.isComplete)
        if usePrefixRange {
            let prefixStr = spans.map(\.syllable).joined(separator: "'")
            let upperStr = prefixStr + "\u{7f}"

            var results: [LexiconEntry] = []
            var seen = Set<String>()
            if let stmt = stmtPrefixDB {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, prefixStr, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, upperStr, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(charLen))
                sqlite3_bind_int(stmt, 4, Int32(limit * 3))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let wPtr = sqlite3_column_text(stmt, 0),
                       let pPtr = sqlite3_column_text(stmt, 1) {
                        let w = String(cString: wPtr)
                        let p = String(cString: pPtr)
                        let baseFreq = Double(sqlite3_column_int64(stmt, 2))
                        if matchesSpans(pinyin: p, spans: spans), seen.insert(w).inserted {
                            if let u = userCounts[w] {
                                let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                                results.append(LexiconEntry(word: w, pinyin: p, freq: boosted, isUserWord: u.count >= 3.0))
                            } else {
                                results.append(LexiconEntry(word: w, pinyin: p, freq: baseFreq, isUserWord: false))
                            }
                            if results.count >= limit + userCounts.count { break }
                        }
                    }
                }
            } else if db == nil {
                for item in Self.fallbackVocab where matchesSpans(pinyin: item.pinyin, spans: spans) {
                    if seen.insert(item.word).inserted {
                        let baseFreq = Double(item.freq)
                        if let u = userCounts[item.word] {
                            let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                            results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: boosted, isUserWord: u.count >= 3.0))
                        } else {
                            results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: baseFreq, isUserWord: false))
                        }
                    }
                }
            }
            for (w, u) in userCounts where seen.insert(w).inserted {
                results.append(LexiconEntry(
                    word: w,
                    pinyin: u.pinyin,
                    freq: Self.calibratedUserBoost(count: u.count),
                    isUserWord: u.count >= 3.0
                ))
            }
            if !results.isEmpty {
                results.sort { $0.freq > $1.freq }
                let finalRes = Array(results.prefix(limit))
                if flexCache.count >= maxCacheEntries { flexCache.removeAll(keepingCapacity: true) }
                flexCache[cacheKey] = finalRes
                return finalRes
            }
        }

        // Fast indexed lookup via `idx_initials_len_freq (initials, char_len, freq DESC)` — ZERO temp B-tree sort!
        var results: [LexiconEntry] = []
        var seen = Set<String>()

        if let stmt = stmtInitialsDB {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, initials, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(charLen))
            sqlite3_bind_int(stmt, 3, Int32(limit * 8))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    let baseFreq = Double(sqlite3_column_int64(stmt, 2))
                    if matchesSpans(pinyin: p, spans: spans), seen.insert(w).inserted {
                        if let u = userCounts[w] {
                            let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                            results.append(LexiconEntry(word: w, pinyin: p, freq: boosted, isUserWord: u.count >= 3.0))
                        } else {
                            results.append(LexiconEntry(word: w, pinyin: p, freq: baseFreq, isUserWord: false))
                        }
                        if results.count >= limit + userCounts.count { break }
                    }
                }
            }
        } else if db == nil {
            for item in Self.fallbackVocab where matchesSpans(pinyin: item.pinyin, spans: spans) {
                if seen.insert(item.word).inserted {
                    let baseFreq = Double(item.freq)
                    if let u = userCounts[item.word] {
                        let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                        results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: boosted, isUserWord: u.count >= 3.0))
                    } else {
                        results.append(LexiconEntry(word: item.word, pinyin: item.pinyin, freq: baseFreq, isUserWord: false))
                    }
                }
            }
        }

        for (w, u) in userCounts where seen.insert(w).inserted {
            results.append(LexiconEntry(
                word: w,
                pinyin: u.pinyin,
                freq: Self.calibratedUserBoost(count: u.count),
                isUserWord: u.count >= 3.0
            ))
        }

        results.sort { $0.freq > $1.freq }
        let finalRes = Array(results.prefix(limit))
        if flexCache.count >= maxCacheEntries { flexCache.removeAll(keepingCapacity: true) }
        flexCache[cacheKey] = finalRes
        return finalRes
    }

    /// Check whether an apostrophe-delimited pinyin string matches every span in `spans`.
    private func matchesSpans(pinyin: String, spans: [PinyinSpan]) -> Bool {
        let parts = pinyin.split(separator: "'").map(String.init)
        guard parts.count == spans.count else { return false }
        for (part, span) in zip(parts, spans) {
            if span.isComplete {
                if part != span.syllable { return false }
            } else {
                if !part.hasPrefix(span.syllable) { return false }
            }
        }
        return true
    }

    /// Fast Viterbi sentence composition + Sogou-ordered candidate list (full sentence -> exact full matches ->
    /// shorter prefix words -> complete single chars) across one or more segmentations.
    public func generateCandidates(
        segmentations: [PinyinSegmentation],
        rawInputLength: Int,
        maxCandidates: Int = 220
    ) -> [Candidate] {
        guard !segmentations.isEmpty else { return [] }

        var allCandidates: [Candidate] = []
        var seenText = Set<String>()

        func appendUnique(_ c: Candidate) {
            if seenText.insert(c.text).inserted {
                allCandidates.append(c)
            }
        }

        let primary = segmentations[0]
        let isSingleSpan = (primary.spans.count == 1)

        // 1. Exact/flexible matches for the full input across top segmentations (handles xi'an vs xian, fang'an vs fan'gan!)
        // For single-syllable inputs (e.g. `yi`, `shi`, `ji`), enumerate up to 240 homophones so NO common character is cut off!
        var fullMatches: [Candidate] = []
        for (segIdx, seg) in segmentations.prefix(3).enumerated() {
            let fetchLimit: Int
            if isSingleSpan && segIdx == 0 {
                fetchLimit = 240
            } else if segIdx == 0 {
                fetchLimit = 50
            } else {
                fetchLimit = 24
            }
            let entries = lookupFlexible(spans: seg.spans, limit: fetchLimit)
            let segPenalty = Double(segIdx) * 0.35
            for e in entries {
                let score = log10(max(1.0, e.freq)) + 6.0 - segPenalty + (e.isUserWord ? 0.25 : 0.0)
                fullMatches.append(Candidate(
                    text: e.word,
                    pinyin: e.pinyin,
                    consumedInputLength: rawInputLength,
                    consumedSyllables: seg.spans.count,
                    score: score,
                    source: e.isUserWord ? .userHistory : .lexicon,
                    annotation: e.isUserWord ? "常用" : nil
                ))
            }
        }
        fullMatches.sort { $0.score > $1.score }

        // 2. Viterbi full-sentence builder when input has >= 2 syllables
        if primary.spans.count >= 2 && primary.spans.count <= 16 {
            let sentences = buildViterbiSentences(spans: primary.spans, rawInputLength: rawInputLength, topK: 3)
            if fullMatches.isEmpty {
                for s in sentences { appendUnique(s) }
            } else {
                for m in fullMatches.prefix(8) { appendUnique(m) }
                for s in sentences { appendUnique(s) }
                for m in fullMatches.dropFirst(8) { appendUnique(m) }
            }
        } else {
            for m in fullMatches { appendUnique(m) }
        }

        // 3. Prefix words (length n-1 down to 2) from primary segmentation so user can select partial phrases cleanly!
        let spans = primary.spans
        if spans.count >= 2 {
            let maxPrefixLen = min(spans.count - 1, 6)
            for prefixLen in stride(from: maxPrefixLen, through: 2, by: -1) {
                let subSpans = Array(spans[0..<prefixLen])
                let consumedLen = subSpans.last?.end ?? 0
                let entries = lookupFlexible(spans: subSpans, limit: 16)
                for e in entries {
                    let score = log10(max(1.0, e.freq)) + Double(prefixLen) * 0.4
                    appendUnique(Candidate(
                        text: e.word,
                        pinyin: e.pinyin,
                        consumedInputLength: consumedLen,
                        consumedSyllables: prefixLen,
                        score: score,
                        source: e.isUserWord ? .userHistory : .lexicon
                    ))
                }
            }
        }

        // 4. Single-character candidates for the FIRST span across top 2 segmentations (always guarantees full char fallback)
        if !isSingleSpan || segmentations.count > 1 {
            for (segIdx, seg) in segmentations.prefix(2).enumerated() {
                if let firstSpan = seg.spans.first {
                    let charLimit = (segIdx == 0) ? 90 : 30
                    let entries = lookupFlexible(spans: [firstSpan], limit: charLimit)
                    for e in entries {
                        let score = log10(max(1.0, e.freq))
                        appendUnique(Candidate(
                            text: e.word,
                            pinyin: e.pinyin,
                            consumedInputLength: firstSpan.end,
                            consumedSyllables: 1,
                            score: score,
                            source: e.isUserWord ? .userHistory : .lexicon
                        ))
                    }
                }
            }
        }

        return Array(allCandidates.prefix(maxCandidates))
    }

    /// Viterbi dynamic programming over syllable spans to construct fluent whole-sentence candidates.
    private func buildViterbiSentences(
        spans: [PinyinSpan],
        rawInputLength: Int,
        topK: Int = 3
    ) -> [Candidate] {
        let n = spans.count
        guard n >= 2 else { return [] }

        struct Path {
            let text: String
            let pinyin: String
            let score: Double
            let wordCount: Int
        }

        var dp: [[Path]] = Array(repeating: [], count: n + 1)
        dp[0] = [Path(text: "", pinyin: "", score: 0, wordCount: 0)]

        let maxWordSpan = min(6, n)
        // Proper probabilistic unigram language model: log10(freq / corpusMass) < 0
        // ensures coherent multi-character words strictly outscore fragmented single chars!
        let corpusMass = 60_000_000.0
        for i in 0..<n {
            guard !dp[i].isEmpty else { continue }
            for len in 1...maxWordSpan where i + len <= n {
                let subSpans = Array(spans[i..<(i + len)])
                let entries = lookupFlexible(spans: subSpans, limit: len == 1 ? 4 : 3)
                guard !entries.isEmpty else { continue }

                for entry in entries {
                    let prob = min(0.5, max(1.0, entry.freq) / corpusMass)
                    // Mild multi-char cohesion bonus on top of true negative log-probability
                    let wordScore = log10(prob) + Double(len - 1) * 0.35 - 0.15
                    for prev in dp[i] {
                        let newPinyin = prev.pinyin.isEmpty ? entry.pinyin : (prev.pinyin + "'" + entry.pinyin)
                        dp[i + len].append(Path(
                            text: prev.text + entry.word,
                            pinyin: newPinyin,
                            score: prev.score + wordScore,
                            wordCount: prev.wordCount + 1
                        ))
                    }
                }
            }
            // Keep top beam at next reachable positions trimmed during sweep
            for nextPos in (i + 1)...min(n, i + maxWordSpan) {
                if dp[nextPos].count > topK * 4 {
                    dp[nextPos].sort { $0.score > $1.score }
                    var seen = Set<String>()
                    dp[nextPos] = dp[nextPos].filter { seen.insert($0.text).inserted }
                    if dp[nextPos].count > topK * 2 {
                        dp[nextPos] = Array(dp[nextPos].prefix(topK * 2))
                    }
                }
            }
        }

        let finals = dp[n].sorted { $0.score > $1.score }
        var seen = Set<String>()
        var results: [Candidate] = []
        for path in finals {
            if seen.insert(path.text).inserted {
                results.append(Candidate(
                    text: path.text,
                    pinyin: path.pinyin,
                    consumedInputLength: rawInputLength,
                    consumedSyllables: n,
                    score: path.score + 8.0,
                    source: .sentence,
                    annotation: path.wordCount > 1 ? "整句" : nil
                ))
                if results.count >= topK { break }
            }
        }
        return results
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
