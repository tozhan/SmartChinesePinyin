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
    private var stmtLookupUserPair: OpaquePointer?
    private var stmtUpdateUserReject: OpaquePointer?
    private var stmtDeleteUserPair: OpaquePointer?
    private var stmtDeleteUserWordOnly: OpaquePointer?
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

    /// Snapshot of a single entry in the local writable personal dictionary (`user_words`).
    public struct UserWordRecord: Identifiable, Equatable, Sendable {
        public var id: String { "\(word)|\(pinyin)" }
        public let word: String
        public let pinyin: String
        public let count: Int
        public let rejectCount: Int
        public let lastUsed: Date
        public let isEnglish: Bool

        public init(word: String, pinyin: String, count: Int, rejectCount: Int, lastUsed: Date, isEnglish: Bool) {
            self.word = word
            self.pinyin = pinyin
            self.count = count
            self.rejectCount = rejectCount
            self.lastUsed = lastUsed
            self.isEnglish = isEnglish
        }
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
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count, last_used, reject_count FROM user_words WHERE pinyin = ?1 ORDER BY count DESC, last_used DESC LIMIT ?2;", -1, &stmtExactUser, nil)
            sqlite3_prepare_v2(userDB, "INSERT INTO user_words (word, pinyin, initials, count, last_used, reject_count) VALUES (?1, ?2, ?3, 1, ?4, 0) ON CONFLICT(word, pinyin) DO UPDATE SET count = count + 1, last_used = excluded.last_used, reject_count = CASE WHEN reject_count > 0 THEN reject_count - 1 ELSE 0 END;", -1, &stmtUpsertUser, nil)
            sqlite3_prepare_v2(userDB, "SELECT count, last_used, reject_count FROM user_words WHERE word = ?1 AND pinyin = ?2 LIMIT 1;", -1, &stmtLookupUserPair, nil)
            sqlite3_prepare_v2(userDB, "UPDATE user_words SET reject_count = ?3 WHERE word = ?1 AND pinyin = ?2;", -1, &stmtUpdateUserReject, nil)
            sqlite3_prepare_v2(userDB, "DELETE FROM user_words WHERE word = ?1 AND pinyin = ?2;", -1, &stmtDeleteUserPair, nil)
            sqlite3_prepare_v2(userDB, "DELETE FROM user_words WHERE word = ?1;", -1, &stmtDeleteUserWordOnly, nil)
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count, last_used, reject_count FROM user_words WHERE initials = ?1 ORDER BY count DESC, last_used DESC LIMIT ?2;", -1, &stmtInitialsUser, nil)
            sqlite3_prepare_v2(userDB, "SELECT word, pinyin, count, last_used, reject_count FROM user_words WHERE initials = '__en__' AND pinyin >= ?1 AND pinyin < ?2 ORDER BY (pinyin = ?1) DESC, count DESC, last_used DESC LIMIT ?3;", -1, &stmtEnglishUser, nil)
        }
    }

    private func finalizeStatements() {
        let stmts = [
            stmtExactDB, stmtExactUser, stmtUpsertUser,
            stmtLookupUserPair, stmtUpdateUserReject, stmtDeleteUserPair, stmtDeleteUserWordOnly,
            stmtPrefixDB, stmtInitialsDB, stmtInitialsUser,
            stmtEnglishDB, stmtEnglishUser
        ]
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
                reject_count INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (word, pinyin)
            );
            CREATE INDEX IF NOT EXISTS idx_user_pinyin ON user_words(pinyin, count DESC);
            CREATE INDEX IF NOT EXISTS idx_user_initials ON user_words(initials, count DESC);
            CREATE INDEX IF NOT EXISTS idx_user_evict ON user_words(count ASC, last_used ASC);
            """
            sqlite3_exec(userDB, createSQL, nil, nil, nil)
            migrateUserDBSchemaLocked()
            prepareUserStatements()

            // Compact any leftover WAL and enforce limits cleanly on startup
            pruneUserDBIfNeededLocked(forceCheckpoint: true)
        }
    }

    /// Losslessly migrate existing `user_history.sqlite` databases created before `reject_count` existed.
    private func migrateUserDBSchemaLocked() {
        guard let userDB else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        var hasRejectCount = false
        if sqlite3_prepare_v2(userDB, "PRAGMA table_info(user_words);", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(stmt, 1), String(cString: namePtr) == "reject_count" {
                    hasRejectCount = true
                    break
                }
            }
        }
        if !hasRejectCount {
            sqlite3_exec(userDB, "ALTER TABLE user_words ADD COLUMN reject_count INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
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
    public func recordUsage(word: String, pinyin: String, timestamp: TimeInterval? = nil) {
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
        let now = timestamp ?? Date().timeIntervalSince1970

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

    /// Record negative feedback when the user deletes a recently committed word.
    /// Increments `reject_count` on matching `user_words` rows and automatically removes
    /// entries whose effective score drops to `<= 0`, preventing typos from sticking around.
    public func recordRejection(word: String, pinyin: String = "", now: TimeInterval? = nil) {
        guard !word.isEmpty else { return }
        let isASCII = word.allSatisfy(\.isASCII)
        let normKey: String
        if !pinyin.isEmpty {
            normKey = isASCII ? word.lowercased() : pinyin
        } else {
            normKey = isASCII ? word.lowercased() : ""
        }
        let currentNow = now ?? Date().timeIntervalSince1970

        lock.lock()
        defer { lock.unlock() }
        guard let userDB else { return }

        var matchedRows: [(pinyin: String, count: Double, lastUsed: Double, rejectCount: Double)] = []
        if !normKey.isEmpty, let stmt = stmtLookupUserPair {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, word, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, normKey, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                matchedRows.append((
                    pinyin: normKey,
                    count: Double(sqlite3_column_int64(stmt, 0)),
                    lastUsed: sqlite3_column_double(stmt, 1),
                    rejectCount: Double(sqlite3_column_int64(stmt, 2))
                ))
            }
        }

        // Fallback: if exact `(word, pinyin)` didn't exist (e.g. polyphone or alternate reading), check by `word`
        if matchedRows.isEmpty {
            var qStmt: OpaquePointer?
            if sqlite3_prepare_v2(userDB, "SELECT pinyin, count, last_used, reject_count FROM user_words WHERE word = ?1;", -1, &qStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(qStmt, 1, word, -1, SQLITE_TRANSIENT)
                while sqlite3_step(qStmt) == SQLITE_ROW {
                    if let pPtr = sqlite3_column_text(qStmt, 0) {
                        matchedRows.append((
                            pinyin: String(cString: pPtr),
                            count: Double(sqlite3_column_int64(qStmt, 1)),
                            lastUsed: sqlite3_column_double(qStmt, 2),
                            rejectCount: Double(sqlite3_column_int64(qStmt, 3))
                        ))
                    }
                }
            }
            sqlite3_finalize(qStmt)
        }

        guard !matchedRows.isEmpty else { return }

        for row in matchedRows {
            let newReject = row.rejectCount + 1.0
            let eff = Self.effectiveUserCount(
                count: row.count,
                lastUsed: row.lastUsed,
                rejectCount: newReject,
                now: currentNow
            )
            if eff <= 0.0 {
                if let delStmt = stmtDeleteUserPair {
                    sqlite3_reset(delStmt)
                    sqlite3_clear_bindings(delStmt)
                    sqlite3_bind_text(delStmt, 1, word, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(delStmt, 2, row.pinyin, -1, SQLITE_TRANSIENT)
                    sqlite3_step(delStmt)
                }
            } else if let updStmt = stmtUpdateUserReject {
                sqlite3_reset(updStmt)
                sqlite3_clear_bindings(updStmt)
                sqlite3_bind_text(updStmt, 1, word, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(updStmt, 2, row.pinyin, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(updStmt, 3, Int64(newReject))
                sqlite3_step(updStmt)
            }
        }
        clearCachesLocked()
    }

    /// Permanently delete a personal word from `user_words` (triggered by right-click delete or Preferences).
    @discardableResult
    public func deleteUserWord(word: String, pinyin: String? = nil) -> Bool {
        guard !word.isEmpty else { return false }
        let isASCII = word.allSatisfy(\.isASCII)

        lock.lock()
        defer { lock.unlock() }
        guard let userDB else { return false }

        var deletedChanges: Int32 = 0
        if let pinyin, !pinyin.isEmpty, let stmt = stmtDeleteUserPair {
            let normKey = isASCII ? word.lowercased() : pinyin
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, word, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, normKey, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            deletedChanges = sqlite3_changes(userDB)
        }

        // Fallback to deleting by `word` (case-insensitive for ASCII) when pinyin didn't match exact stored key
        if deletedChanges == 0 {
            if isASCII {
                var delEn: OpaquePointer?
                if sqlite3_prepare_v2(userDB, "DELETE FROM user_words WHERE initials = '__en__' AND pinyin = ?1;", -1, &delEn, nil) == SQLITE_OK {
                    sqlite3_bind_text(delEn, 1, word.lowercased(), -1, SQLITE_TRANSIENT)
                    sqlite3_step(delEn)
                    deletedChanges = sqlite3_changes(userDB)
                }
                sqlite3_finalize(delEn)
            } else if let stmt = stmtDeleteUserWordOnly {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, word, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                deletedChanges = sqlite3_changes(userDB)
            }
        }

        if deletedChanges > 0 {
            clearCachesLocked()
            return true
        }
        return false
    }

    /// List entries from `user_words` for the Preferences personal dictionary manager.
    public func listUserWords(search: String = "", limit: Int = 200) -> [UserWordRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let userDB else { return [] }

        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let sql: String
        if trimmed.isEmpty {
            sql = "SELECT word, pinyin, initials, count, reject_count, last_used FROM user_words ORDER BY count DESC, last_used DESC LIMIT ?1;"
        } else {
            sql = "SELECT word, pinyin, initials, count, reject_count, last_used FROM user_words WHERE word LIKE ?1 OR pinyin LIKE ?1 ORDER BY count DESC, last_used DESC LIMIT ?2;"
        }

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(userDB, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }

        if trimmed.isEmpty {
            sqlite3_bind_int(stmt, 1, Int32(limit))
        } else {
            let pat = "%\(trimmed)%"
            sqlite3_bind_text(stmt, 1, pat, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(limit))
        }

        var rows: [UserWordRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let wPtr = sqlite3_column_text(stmt, 0),
                  let pPtr = sqlite3_column_text(stmt, 1),
                  let iPtr = sqlite3_column_text(stmt, 2) else { continue }
            let word = String(cString: wPtr)
            let pinyin = String(cString: pPtr)
            let initials = String(cString: iPtr)
            let count = Int(sqlite3_column_int64(stmt, 3))
            let rejectCount = Int(sqlite3_column_int64(stmt, 4))
            let lastUsed = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            rows.append(UserWordRecord(
                word: word,
                pinyin: pinyin,
                count: count,
                rejectCount: rejectCount,
                lastUsed: lastUsed,
                isEnglish: initials == "__en__"
            ))
        }
        return rows
    }

    /// Delete one-off / low-frequency entries (`count <= maxCount`) from `user_words` in bulk.
    @discardableResult
    public func pruneLowFrequencyUserWords(maxCount: Int = 1) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let userDB else { return 0 }

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(userDB, "DELETE FROM user_words WHERE count <= ?1;", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        sqlite3_bind_int(stmt, 1, Int32(maxCount))
        sqlite3_step(stmt)
        let deleted = Int(sqlite3_changes(userDB))
        if deleted > 0 {
            sqlite3_exec(userDB, "PRAGMA incremental_vacuum(256);", nil, nil, nil)
            sqlite3_wal_checkpoint_v2(userDB, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            clearCachesLocked()
        }
        return deleted
    }

    public struct LexiconEntry: Sendable {
        public let word: String
        public let pinyin: String
        public let freq: Double
        public let isUserWord: Bool
        /// True when a word is NOT in the base dictionary and has `< 2` effective confirmed survivals
        /// (probationary: kept available at lower priority so a 1-time typo never hijacks Position #1).
        public let isNovelProbationary: Bool

        public init(word: String, pinyin: String, freq: Double, isUserWord: Bool, isNovelProbationary: Bool = false) {
            self.word = word
            self.pinyin = pinyin
            self.freq = freq
            self.isUserWord = isUserWord
            self.isNovelProbationary = isNovelProbationary
        }
    }

    /// Lookup offline English words matching `prefix` (case-insensitive), merging personal history
    /// (with recency decay, rejection penalty, and novel-word promotion gating) + bundled `english_words`.
    /// Words in `unprioritizedWords` skip personal-history boosts and revert to default base-lexicon ranking.
    public func lookupEnglish(
        prefix: String,
        limit: Int = 8,
        unprioritizedWords: Set<String> = []
    ) -> [LexiconEntry] {
        let low = prefix.lowercased()
        guard !low.isEmpty else { return [] }
        let upper = low + "\u{7f}"
        let cacheKey = "\(low)|\(limit)"
        let bypassCache = !unprioritizedWords.isEmpty
        let unprioritizedLower: Set<String> = bypassCache ? Set(unprioritizedWords.map { $0.lowercased() }) : []

        lock.lock()
        defer { lock.unlock() }

        if !bypassCache, let cached = englishCache[cacheKey] {
            return cached
        }

        let now = Date().timeIntervalSince1970

        // 1. Collect user-learned English words with decayed, rejection-adjusted effective count
        var userCounts: [String: (word: String, effCount: Double)] = [:]
        if let stmt = stmtEnglishUser {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, low, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, upper, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 3, Int32(max(limit * 2, 24)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let pPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let p = String(cString: pPtr)
                    if bypassCache && unprioritizedLower.contains(p) { continue }
                    let cnt = Double(sqlite3_column_int64(stmt, 2))
                    let lastUsed = sqlite3_column_double(stmt, 3)
                    let rejectCnt = Double(sqlite3_column_int64(stmt, 4))
                    let eff = Self.effectiveUserCount(count: cnt, lastUsed: lastUsed, rejectCount: rejectCnt, now: now)
                    guard eff > 0.0 else { continue }
                    if let prev = userCounts[p] {
                        if eff > prev.effCount { userCounts[p] = (w, eff) }
                    } else {
                        userCounts[p] = (w, eff)
                    }
                }
            }
        }

        var results: [LexiconEntry] = []
        var seenLower = Set<String>()

        // 2. Main offline `english_words` table blended with calibrated personal boost
        if let stmt = stmtEnglishDB {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, low, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, upper, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 3, Int32(max(limit * 4, 60) + userCounts.count))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let wPtr = sqlite3_column_text(stmt, 0),
                   let lPtr = sqlite3_column_text(stmt, 1) {
                    let w = String(cString: wPtr)
                    let l = String(cString: lPtr)
                    let baseFreq = Double(sqlite3_column_int64(stmt, 2))
                    if seenLower.insert(l).inserted {
                        if let u = userCounts[l] {
                            let boosted = baseFreq + Self.calibratedUserBoost(count: u.effCount)
                            results.append(LexiconEntry(
                                word: u.word,
                                pinyin: l,
                                freq: boosted,
                                isUserWord: u.effCount >= 3.0,
                                isNovelProbationary: false
                            ))
                        } else {
                            results.append(LexiconEntry(word: w, pinyin: l, freq: baseFreq, isUserWord: false))
                        }
                    }
                }
            }
        }

        // 3. Novel user English words (identifiers/acronyms not in base `english_words`):
        // require >= 2 confirmed survivals before promoting out of probationary tier!
        for (l, u) in userCounts where seenLower.insert(l).inserted {
            let probationary = u.effCount < 2.0
            results.append(LexiconEntry(
                word: u.word,
                pinyin: l,
                freq: Self.calibratedNovelUserFreq(effectiveCount: u.effCount),
                isUserWord: u.effCount >= 3.0,
                isNovelProbationary: probationary
            ))
        }

        // Keep exact matches first, then favor shorter matching words blended with frequency & personal history
        // (e.g. `can`/`case`/`call` before `callback`, `pass`/`page`/`path` before `password`/`package`).
        // Guardrail: never let an ultra-obscure tail entry (`maco` freq=669) hijack a 100x+ more frequent
        // or explicit CamelCase match (`macO` -> `macOS` freq=420,000).
        let hasInternalCamelCase = prefix.dropFirst().contains(where: \.isUppercase)
        let topCompletionFreq = results
            .filter { $0.pinyin != low && !$0.isNovelProbationary }
            .map(\.freq)
            .max() ?? 0
        func isStrongExact(_ e: LexiconEntry) -> Bool {
            guard e.pinyin == low && !e.isNovelProbationary else { return false }
            if hasInternalCamelCase && !e.word.hasPrefix(prefix) {
                return false
            }
            if !e.isUserWord && e.freq < 2500 && topCompletionFreq >= e.freq * 100 {
                return false
            }
            return true
        }
        results.sort { a, b in
            let aExact = isStrongExact(a)
            let bExact = isStrongExact(b)
            if aExact != bExact { return aExact }
            if hasInternalCamelCase {
                let aCamel = a.word.hasPrefix(prefix)
                let bCamel = b.word.hasPrefix(prefix)
                if aCamel != bCamel { return aCamel }
            }
            if a.isNovelProbationary != b.isNovelProbationary { return !a.isNovelProbationary }
            let aExtra = Double(max(0, a.pinyin.count - low.count))
            let bExtra = Double(max(0, b.pinyin.count - low.count))
            let aRank = log10(max(1.0, a.freq)) + (a.isUserWord ? 0.65 : 0.0) - aExtra * 0.32
            let bRank = log10(max(1.0, b.freq)) + (b.isUserWord ? 0.65 : 0.0) - bExtra * 0.32
            if abs(aRank - bRank) > 0.001 { return aRank > bRank }
            if a.pinyin.count != b.pinyin.count { return a.pinyin.count < b.pinyin.count }
            return a.freq > b.freq
        }

        let finalRes = Array(results.prefix(limit))
        if !bypassCache {
            if englishCache.count >= maxCacheEntries { englishCache.removeAll(keepingCapacity: true) }
            englishCache[cacheKey] = finalRes
        }
        return finalRes
    }

    public func hasEnglishPrefix(_ prefix: String) -> Bool {
        !lookupEnglish(prefix: prefix, limit: 1).isEmpty
    }

    /// Returns true when `word` is an exact non-probationary entry in `english_words` or `user_words`.
    public func hasExactEnglishWord(_ word: String) -> Bool {
        let low = word.lowercased()
        guard !low.isEmpty, let first = lookupEnglish(prefix: low, limit: 1).first else { return false }
        return first.pinyin == low && !first.isNovelProbationary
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

    /// Compute time-decayed, rejection-penalized effective usage count for a `user_words` entry.
    /// - 45-day half-life recency decay (floored at 0.25 so long-term favorite words stay remembered).
    /// - Each deletion/rejection (`rejectCount`) deducts 2.0 effective uses.
    public static func effectiveUserCount(
        count: Double,
        lastUsed: TimeInterval,
        rejectCount: Double,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Double {
        guard count > 0 else { return -rejectCount * 2.0 }
        let ageDays = max(0.0, (now - lastUsed) / 86_400.0)
        // Zero decay within the first 12 hours so fresh integer counts (2, 3) stay exact without FP rounding loss
        let decay = (ageDays < 0.5) ? 1.0 : max(0.25, pow(0.5, ageDays / 45.0))
        return count * decay - rejectCount * 2.0
    }

    /// Calibrated personal-history frequency boost so a single accidental commit (`effCount <= 1`)
    /// gives only a mild nudge instead of catapulting rare characters above everyday vocabulary
    /// (like `就`, `家`, `几`, `机`), while genuinely repeated phrases (`effCount >= 3`) rise smoothly.
    private static func calibratedUserBoost(count: Double) -> Double {
        if count <= 0.0 { return 0.0 }
        if count <= 1.0 { return 12_000.0 * count }
        if count <= 2.0 { return 12_000.0 + (count - 1.0) * 18_000.0 }
        return min(600_000.0, 30_000.0 + (count - 2.0) * 35_000.0)
    }

    /// Frequency assigned to a novel user-coined word NOT present in `lexicon.sqlite`.
    /// Requires `>= 2` effective confirmed survivals before promoting out of the probationary tier.
    private static func calibratedNovelUserFreq(effectiveCount: Double) -> Double {
        if effectiveCount <= 0.0 { return 0.0 }
        if effectiveCount < 2.0 {
            return max(500.0, 3_500.0 * effectiveCount)
        }
        if effectiveCount < 3.0 {
            return 85_000.0 + (effectiveCount - 2.0) * 65_000.0
        }
        return min(600_000.0, 150_000.0 + (effectiveCount - 3.0) * 45_000.0)
    }

    private func collectUserCountsLocked(
        stmt: OpaquePointer?,
        key: String,
        rowLimit: Int,
        now: TimeInterval,
        unprioritizedWords: Set<String>,
        pinyinMatches: ((String) -> Bool)? = nil
    ) -> [String: (pinyin: String, count: Double)] {
        var userCounts: [String: (pinyin: String, count: Double)] = [:]
        guard let stmt else { return userCounts }
        let hasUnprioritized = !unprioritizedWords.isEmpty
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(rowLimit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let wPtr = sqlite3_column_text(stmt, 0),
                  let pPtr = sqlite3_column_text(stmt, 1) else { continue }
            let w = String(cString: wPtr)
            if hasUnprioritized && unprioritizedWords.contains(w) { continue }
            let p = String(cString: pPtr)
            let cnt = Double(sqlite3_column_int64(stmt, 2))
            let lastUsed = sqlite3_column_double(stmt, 3)
            let rejectCnt = Double(sqlite3_column_int64(stmt, 4))
            let eff = Self.effectiveUserCount(count: cnt, lastUsed: lastUsed, rejectCount: rejectCnt, now: now)
            guard eff > 0.0 else { continue }
            if let pinyinMatches, !pinyinMatches(p) { continue }
            if let prev = userCounts[w] {
                if eff > prev.count { userCounts[w] = (p, eff) }
            } else {
                userCounts[w] = (p, eff)
            }
        }
        return userCounts
    }

    private func queryAndBlendLocked(
        stmt: OpaquePointer?,
        bind: (OpaquePointer) -> Void,
        matchesPinyin: (String) -> Bool,
        userCounts: [String: (pinyin: String, count: Double)],
        limit: Int,
        earlyStopAtLimitPlusUser: Bool
    ) -> [LexiconEntry] {
        var results: [LexiconEntry] = []
        var seen = Set<String>()

        func appendBlended(word: String, pinyin: String, baseFreq: Double) {
            if let u = userCounts[word] {
                let boosted = baseFreq + Self.calibratedUserBoost(count: u.count)
                results.append(LexiconEntry(word: word, pinyin: pinyin, freq: boosted, isUserWord: u.count >= 3.0))
            } else {
                results.append(LexiconEntry(word: word, pinyin: pinyin, freq: baseFreq, isUserWord: false))
            }
        }

        if let stmt {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bind(stmt)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let wPtr = sqlite3_column_text(stmt, 0),
                      let pPtr = sqlite3_column_text(stmt, 1) else { continue }
                let w = String(cString: wPtr)
                let p = String(cString: pPtr)
                let baseFreq = Double(sqlite3_column_int64(stmt, 2))
                if matchesPinyin(p), seen.insert(w).inserted {
                    appendBlended(word: w, pinyin: p, baseFreq: baseFreq)
                    if earlyStopAtLimitPlusUser && results.count >= limit + userCounts.count { break }
                }
            }
        } else if db == nil {
            for item in Self.fallbackVocab where matchesPinyin(item.pinyin) {
                if seen.insert(item.word).inserted {
                    appendBlended(word: item.word, pinyin: item.pinyin, baseFreq: Double(item.freq))
                }
            }
        }

        // Append any personal words not present in the base corpus (probationary until >= 2 confirmed survivals!)
        for (w, u) in userCounts where seen.insert(w).inserted {
            results.append(LexiconEntry(
                word: w,
                pinyin: u.pinyin,
                freq: Self.calibratedNovelUserFreq(effectiveCount: u.count),
                isUserWord: u.count >= 3.0,
                isNovelProbationary: u.count < 2.0
            ))
        }

        results.sort { a, b in
            if a.isNovelProbationary != b.isNovelProbationary { return !a.isNovelProbationary }
            return a.freq > b.freq
        }
        return Array(results.prefix(limit))
    }

    /// Exact syllable-sequence lookup (e.g. `["ni", "hao"]` -> `"ni'hao"`).
    /// Words in `unprioritizedWords` skip personal-history boosts and revert to default base-lexicon ranking.
    public func lookupExact(
        syllables: [String],
        limit: Int = 20,
        unprioritizedWords: Set<String> = []
    ) -> [LexiconEntry] {
        guard !syllables.isEmpty else { return [] }
        let key = syllables.map { PinyinTable.normalizeSyllable($0) }.joined(separator: "'")
        let cacheKey = "\(key)|\(limit)"
        let bypassCache = !unprioritizedWords.isEmpty

        lock.lock()
        defer { lock.unlock() }

        if !bypassCache, let cached = exactCache[cacheKey] {
            return cached
        }

        let userCounts = collectUserCountsLocked(
            stmt: stmtExactUser,
            key: key,
            rowLimit: max(limit * 2, 32),
            now: Date().timeIntervalSince1970,
            unprioritizedWords: unprioritizedWords
        )

        let finalRes = queryAndBlendLocked(
            stmt: stmtExactDB,
            bind: { stmt in
                sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 2, Int32(max(limit + userCounts.count, limit)))
            },
            matchesPinyin: { $0 == key },
            userCounts: userCounts,
            limit: limit,
            earlyStopAtLimitPlusUser: false
        )
        if !bypassCache {
            if exactCache.count >= maxCacheEntries { exactCache.removeAll(keepingCapacity: true) }
            exactCache[cacheKey] = finalRes
        }
        return finalRes
    }

    /// Lookup where one or more spans may be partial prefixes / abbreviated initials (简拼 or mid-syllable typing).
    public func lookupFlexible(
        spans: [PinyinSpan],
        limit: Int = 20,
        unprioritizedWords: Set<String> = []
    ) -> [LexiconEntry] {
        guard !spans.isEmpty else { return [] }
        if spans.allSatisfy(\.isComplete) {
            return lookupExact(syllables: spans.map(\.syllable), limit: limit, unprioritizedWords: unprioritizedWords)
        }

        let initials = spans.compactMap { $0.syllable.first }.map(String.init).joined()
        let charLen = spans.count
        let cacheKey = spans.map { "\($0.syllable):\($0.isComplete ? 1 : 0)" }.joined(separator: "'") + "|\(limit)"
        let bypassCache = !unprioritizedWords.isEmpty

        lock.lock()
        defer { lock.unlock() }

        if !bypassCache, let cached = flexCache[cacheKey] {
            return cached
        }

        let spanMatch: (String) -> Bool = { self.matchesSpans(pinyin: $0, spans: spans) }
        let userCounts = collectUserCountsLocked(
            stmt: stmtInitialsUser,
            key: initials,
            rowLimit: max(limit * 2, 48),
            now: Date().timeIntervalSince1970,
            unprioritizedWords: unprioritizedWords,
            pinyinMatches: spanMatch
        )

        func cacheAndReturn(_ res: [LexiconEntry]) -> [LexiconEntry] {
            if !bypassCache {
                if flexCache.count >= maxCacheEntries { flexCache.removeAll(keepingCapacity: true) }
                flexCache[cacheKey] = res
            }
            return res
        }

        // CRITICAL PERF: For 1-char incomplete prefix (e.g. "s", "sh", "zh", "w"), NEVER use a pinyin range
        // query (`pinyin >= 's' AND pinyin < 's\x7f' ORDER BY freq DESC`), which forces a 12ms SQLite temp B-tree sort!
        // Instead use the exact covering index `idx_initials_len_freq (initials, char_len, freq DESC)` (< 0.1ms)!
        if charLen >= 2 && spans.dropLast().allSatisfy(\.isComplete) {
            let prefixStr = spans.map(\.syllable).joined(separator: "'")
            let upperStr = prefixStr + "\u{7f}"
            let prefixRes = queryAndBlendLocked(
                stmt: stmtPrefixDB,
                bind: { stmt in
                    sqlite3_bind_text(stmt, 1, prefixStr, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, upperStr, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int(stmt, 3, Int32(charLen))
                    sqlite3_bind_int(stmt, 4, Int32(limit * 3))
                },
                matchesPinyin: spanMatch,
                userCounts: userCounts,
                limit: limit,
                earlyStopAtLimitPlusUser: true
            )
            if !prefixRes.isEmpty {
                return cacheAndReturn(prefixRes)
            }
        }

        // Fast indexed lookup via `idx_initials_len_freq (initials, char_len, freq DESC)` — ZERO temp B-tree sort!
        let initialsRes = queryAndBlendLocked(
            stmt: stmtInitialsDB,
            bind: { stmt in
                sqlite3_bind_text(stmt, 1, initials, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 2, Int32(charLen))
                sqlite3_bind_int(stmt, 3, Int32(limit * 8))
            },
            matchesPinyin: spanMatch,
            userCounts: userCounts,
            limit: limit,
            earlyStopAtLimitPlusUser: true
        )
        return cacheAndReturn(initialsRes)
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
    /// - Parameter pageSize: Candidate bar page size; used to keep top-frequency chars inside the first 3 pages.
    public func generateCandidates(
        segmentations: [PinyinSegmentation],
        rawInputLength: Int,
        maxCandidates: Int = 220,
        pageSize: Int = 5,
        unprioritizedWords: Set<String> = []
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
        let primaryComplete = primary.spans.first?.isComplete == true
        // Homophone-heavy syllables (`yi` 275+, future full-CJK ~400+) must not be truncated mid-list.
        let singleSylFetchLimit = 800
        let firstThreePages = max(pageSize, min(27, pageSize * 3))

        // 1. Exact/flexible matches for the full input across top segmentations (handles xi'an vs xian, fang'an vs fan'gan!)
        // When the primary segmentation is already 100% complete (`de`, `ke'fu`, `fan'gan`), skip incomplete
        // secondary splits (`d'e`, `k'e'fu`) so abbreviated initials never pollute exact-syllable candidates.
        var fullMatches: [Candidate] = []
        var probationaryMatches: [Candidate] = []
        for (segIdx, seg) in segmentations.prefix(3).enumerated() {
            if isSingleSpan && primaryComplete && seg.spans.count != 1 {
                continue
            }
            if segIdx > 0 && primary.isAllComplete && !seg.isAllComplete {
                continue
            }
            let fetchLimit: Int
            if isSingleSpan && segIdx == 0 {
                fetchLimit = singleSylFetchLimit
            } else if segIdx == 0 {
                fetchLimit = 80
            } else {
                fetchLimit = 24
            }
            let entries = lookupFlexible(spans: seg.spans, limit: fetchLimit, unprioritizedWords: unprioritizedWords)
            let segPenalty = Double(segIdx) * 0.35
            for e in entries {
                if e.isNovelProbationary {
                    let score = log10(max(1.0, e.freq)) + 4.0 - segPenalty
                    probationaryMatches.append(Candidate(
                        text: e.word,
                        pinyin: e.pinyin,
                        consumedInputLength: rawInputLength,
                        consumedSyllables: seg.spans.count,
                        score: score,
                        source: .lexicon,
                        annotation: nil
                    ))
                } else {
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
        }
        fullMatches.sort { $0.score > $1.score }
        probationaryMatches.sort { $0.score > $1.score }

        // 2. Collect Viterbi sentences + first-syllable single chars first (used for page-1 pin below).
        var sentences: [Candidate] = []
        if primary.spans.count >= 2 && primary.spans.count <= 16 {
            sentences = buildViterbiSentences(
                spans: primary.spans,
                rawInputLength: rawInputLength,
                topK: 3,
                unprioritizedWords: unprioritizedWords
            )
        }

        var firstCharCandidates: [Candidate] = []
        if !isSingleSpan || segmentations.count > 1 {
            for (segIdx, seg) in segmentations.prefix(2).enumerated() {
                if let firstSpan = seg.spans.first {
                    // Never degrade a complete primary syllable (`ke:true` in `ke'fu`) into an incomplete
                    // 1-letter initial (`k:false` from `k'e'fu`), which would pull unrelated `看(kan)` / `框(kuang)`!
                    if segIdx > 0 {
                        if primaryComplete && !firstSpan.isComplete { continue }
                        if primary.isAllComplete && !seg.isAllComplete { continue }
                    }
                    // Pull the full first-syllable homophone list so rare chars remain reachable via paging.
                    let charLimit = (segIdx == 0) ? singleSylFetchLimit : 40
                    let entries = lookupFlexible(spans: [firstSpan], limit: charLimit, unprioritizedWords: unprioritizedWords)
                    let segPenalty = Double(segIdx) * 0.35
                    for e in entries where !e.isNovelProbationary {
                        // Keep first-char scores competitive with short phrases so they stay usable after
                        // long-sentence demotion, while remaining below dominant full-match scores (~12+).
                        let score = log10(max(1.0, e.freq)) + 5.0 - segPenalty + (e.isUserWord ? 0.25 : 0.0)
                        firstCharCandidates.append(Candidate(
                            text: e.word,
                            pinyin: e.pinyin,
                            consumedInputLength: firstSpan.end,
                            consumedSyllables: 1,
                            score: score,
                            source: e.isUserWord ? .userHistory : .lexicon,
                            annotation: e.isUserWord ? "常用" : nil
                        ))
                    }
                }
            }
            firstCharCandidates.sort { $0.score > $1.score }
        }

        // Sogou-style layout for multi-syllable input:
        //   exact full-length phrases (incl. novel exact hits) → Viterbi 整句 → first-syllable chars
        //   → remaining phrases/prefixes → other probationary fragments
        // Exact whole-input matches (现实生活) must beat high-freq concatenations (显示+生活).
        let fullSylCount = primary.spans.count
        let exactFullMatches = fullMatches.filter {
            $0.consumedSyllables == fullSylCount && $0.consumedInputLength == rawInputLength
        }
        // Novel user phrases that exactly cover the typed syllables — promote out of the buried
        // probationary tail (count==1 used to hide 现实生活 behind 显示生活 + 15 first-chars).
        let exactFullProbationary = probationaryMatches.filter {
            $0.consumedSyllables == fullSylCount && $0.consumedInputLength == rawInputLength
        }
        let otherProbationary = probationaryMatches.filter {
            !($0.consumedSyllables == fullSylCount && $0.consumedInputLength == rawInputLength)
        }

        if primary.spans.count >= 2 {
            // Score bonus already in fullMatches; also surface exact novel phrases with a competitive score.
            var exactLeaders = exactFullMatches
            for p in exactFullProbationary {
                // Promote to sit with normal exact matches (keep text/pinyin/consumption).
                exactLeaders.append(Candidate(
                    text: p.text,
                    pinyin: p.pinyin,
                    consumedInputLength: p.consumedInputLength,
                    consumedSyllables: p.consumedSyllables,
                    score: max(p.score, 9.0) + Double(fullSylCount) * 0.35,
                    source: .userHistory,
                    annotation: "常用"
                ))
            }
            exactLeaders.sort { $0.score > $1.score }

            // Collect sub-phrase prefixes (length n-1 down to 2) sorted by frequency + length score
            // so multi-syllable inputs (e.g. Xiaohe `buyciifj` -> `不要吃饭`) keep the full-sentence
            // recommendation at #1 while surfacing high-frequency sub-phrases (`不要`, `不要吃`) right on Page 1!
            var prefixCandidates: [Candidate] = []
            let spans = primary.spans
            if spans.count >= 3 {
                let maxPrefixLen = min(spans.count - 1, 6)
                for prefixLen in stride(from: maxPrefixLen, through: 2, by: -1) {
                    let subSpans = Array(spans[0..<prefixLen])
                    let consumedLen = subSpans.last?.end ?? 0
                    let entries = lookupFlexible(spans: subSpans, limit: 12, unprioritizedWords: unprioritizedWords)
                    for e in entries where !e.isNovelProbationary {
                        let score = log10(max(1.0, e.freq)) + Double(prefixLen) * 0.4 + (e.isUserWord ? 0.25 : 0.0)
                        prefixCandidates.append(Candidate(
                            text: e.word,
                            pinyin: e.pinyin,
                            consumedInputLength: consumedLen,
                            consumedSyllables: prefixLen,
                            score: score,
                            source: e.isUserWord ? .userHistory : .lexicon
                        ))
                    }
                }
                prefixCandidates.sort { $0.score > $1.score }
            }

            for m in exactLeaders { appendUnique(m) }
            // Always keep the top full-sentence Viterbi candidate right after exact whole-input matches (#1 when no exact match)
            if let topSentence = sentences.first { appendUnique(topSentence) }
            // Surface top sub-phrases (e.g. `不要`, `不要吃`, `今天`) immediately on Page 1-2 for stepwise selection
            for p in prefixCandidates.prefix(8) { appendUnique(p) }
            // Secondary Viterbi sentence variants follow top sub-phrases
            for s in sentences.dropFirst() { appendUnique(s) }
            // First-syllable chars for single-char stepwise selection
            for c in firstCharCandidates.prefix(firstThreePages) { appendUnique(c) }
            for m in fullMatches where m.consumedSyllables != fullSylCount { appendUnique(m) }
            for m in fullMatches { appendUnique(m) }
            for p in prefixCandidates.dropFirst(8) { appendUnique(p) }
        } else {
            // Single syllable: emit highest-frequency chars first (already score-sorted), no multi-char noise.
            for m in fullMatches { appendUnique(m) }
            for s in sentences { appendUnique(s) }
        }

        // Other probationary fragments stay after normal matches (avoid accidental 1-count noise on page 1).
        for p in otherProbationary { appendUnique(p) }

        // 3. Remaining first-syllable characters (already pinned into the first 3 pages above for multi-syllable).
        for c in firstCharCandidates { appendUnique(c) }

        // Single-syllable offline list must stay strictly frequency-sorted (常用 → 低频).
        // English/AI interleaving (≈1/4 early-window quota) is applied later in InputEngine.
        if isSingleSpan && primaryComplete {
            let singles = allCandidates
                .filter { $0.consumedSyllables == 1 && $0.source != .english && $0.source != .rawInput }
                .sorted { $0.score > $1.score }
            let others = allCandidates.filter {
                !($0.consumedSyllables == 1 && $0.source != .english && $0.source != .rawInput)
            }
            allCandidates = singles + others
        }

        let cap = isSingleSpan ? max(maxCandidates, singleSylFetchLimit) : maxCandidates
        return Array(allCandidates.prefix(cap))
    }

    /// Viterbi dynamic programming over syllable spans to construct fluent whole-sentence candidates.
    private func buildViterbiSentences(
        spans: [PinyinSpan],
        rawInputLength: Int,
        topK: Int = 3,
        unprioritizedWords: Set<String> = []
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
                let entries = lookupFlexible(spans: subSpans, limit: len == 1 ? 4 : 3, unprioritizedWords: unprioritizedWords)
                guard !entries.isEmpty else { continue }

                for entry in entries {
                    // Allow multi-char novel/user phrases (even probationary count==1) into Viterbi —
                    // otherwise exact hits like 现实生活 lose to high-freq concatenations 显示+生活.
                    if entry.isNovelProbationary && len < 2 { continue }
                    let prob = min(0.5, max(1.0, entry.freq) / corpusMass)
                    // Mild multi-char cohesion bonus on top of true negative log-probability.
                    // Extra +0.55 for long exact chunks so whole phrases beat 2+2 concatenations.
                    let longBonus = (len >= 3) ? 0.55 : 0.0
                    let wordScore = log10(prob) + Double(len - 1) * 0.35 - 0.15 + longBonus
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
