import Foundation
import SQLite3

/// Aggregation dimension for typing statistics display.
public enum TypingStatsGranularity: String, CaseIterable, Identifiable, Sendable {
    case day = "day"
    case week = "week"
    case month = "month"
    case year = "year"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .day: return "按天"
        case .week: return "按周"
        case .month: return "按月"
        case .year: return "按年"
        }
    }
}

/// Single time-bucket row in a typing statistics chart/table.
public struct TypingStatsBucket: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let detailLabel: String
    public let zhChars: Int
    public let enWords: Int

    public var total: Int { zhChars + enWords }

    public init(id: String, label: String, detailLabel: String, zhChars: Int, enWords: Int) {
        self.id = id
        self.label = label
        self.detailLabel = detailLabel
        self.zhChars = zhChars
        self.enWords = enWords
    }
}

/// High-level KPI summary across today, this week, this month, and all-time history.
public struct TypingStatsSummary: Equatable, Sendable {
    public let todayZh: Int
    public let todayEn: Int
    public let thisWeekZh: Int
    public let thisWeekEn: Int
    public let thisMonthZh: Int
    public let thisMonthEn: Int
    public let allTimeZh: Int
    public let allTimeEn: Int
    public let cachedDailyCount: Int
    public let archivedMonthCount: Int

    public static let empty = TypingStatsSummary(
        todayZh: 0, todayEn: 0,
        thisWeekZh: 0, thisWeekEn: 0,
        thisMonthZh: 0, thisMonthEn: 0,
        allTimeZh: 0, allTimeEn: 0,
        cachedDailyCount: 0, archivedMonthCount: 0
    )
}

/// Complete query response returned to UI layers.
public struct TypingStatsReport: Equatable, Sendable {
    public let granularity: TypingStatsGranularity
    public let summary: TypingStatsSummary
    public let buckets: [TypingStatsBucket]

    public var periodZhTotal: Int { buckets.reduce(0) { $0 + $1.zhChars } }
    public var periodEnTotal: Int { buckets.reduce(0) { $0 + $1.enWords } }

    public static let empty = TypingStatsReport(granularity: .day, summary: .empty, buckets: [])
}

/// 100% offline local SQLite store recording daily Chinese character counts & English word counts.
///
/// Storage invariant:
/// - `daily_stats` retains AT MOST the most recent `retentionDays` (default 365) calendar days.
/// - Days strictly older than `retentionDays` are automatically rolled up into `monthly_stats`
///   inside an atomic SQLite transaction (insert-add + delete), guaranteeing zero double counting
///   even across a boundary month partially split between `monthly_stats` and `daily_stats`.
public final class TypingStatsStore: @unchecked Sendable {
    public let retentionDays: Int

    private var db: OpaquePointer?
    private var stmtUpsertDay: OpaquePointer?
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.smartpinyin.typing-stats", qos: .utility)

    /// In-memory write buffer (`YYYY-MM-DD` -> `(zhChars, enWords)`) so keystrokes never block on disk I/O.
    private var pendingDeltas: [String: (zh: Int, en: Int)] = [:]
    private var flushScheduled: Bool = false
    private var lastRollupDayKey: String = ""
    private var calendar: Calendar

    public init(
        dbPath: String? = SmartPinyinPaths.typingStatsDBPath(),
        retentionDays: Int = 365,
        timeZone: TimeZone = .current
    ) {
        self.retentionDays = max(1, retentionDays)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = 2 // Monday-start ISO/CN week
        self.calendar = cal

        if let dbPath {
            openDB(path: dbPath)
            rollupOldDailyStats(referenceDate: Date())
        }
    }

    deinit {
        flush()
        lock.lock()
        if let stmtUpsertDay { sqlite3_finalize(stmtUpsertDay) }
        if let db {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(db)
        }
        lock.unlock()
    }

    // MARK: - Text Counting Helper

    /// Count Chinese ideographs and English word tokens in committed text.
    /// - Parameter continuingPreviousEnglishWord: Set true when `text` starts directly with an ASCII letter
    ///   appended onto an existing ASCII letter without whitespace (e.g. `T` + `est` -> `Test`, `Docker` + `s` -> `Dockers`),
    ///   so the continuation fragment does not double-count as a brand new English word.
    public static func countChineseAndEnglish(
        in text: String,
        continuingPreviousEnglishWord: Bool = false
    ) -> (zhChars: Int, enWords: Int) {
        var zh = 0
        var en = 0
        var inAsciiToken = false
        var tokenHasLetter = false

        for scalar in text.unicodeScalars {
            if isCJKChar(scalar) {
                if inAsciiToken && tokenHasLetter { en += 1 }
                inAsciiToken = false
                tokenHasLetter = false
                zh += 1
            } else if isASCIILetter(scalar) {
                inAsciiToken = true
                tokenHasLetter = true
            } else if isASCIIDigit(scalar) || scalar == "'" || scalar == "-" || scalar == "_" {
                if inAsciiToken {
                    // Stay inside identifier/contraction (`Qwen2-5`, `don't`, `user_id`)
                }
            } else {
                if inAsciiToken && tokenHasLetter { en += 1 }
                inAsciiToken = false
                tokenHasLetter = false
            }
        }
        if inAsciiToken && tokenHasLetter {
            en += 1
        }

        if continuingPreviousEnglishWord && en > 0,
           let first = text.unicodeScalars.first, isASCIILetter(first) {
            en -= 1
        }
        return (zh, en)
    }

    private static func isCJKChar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x20000 && v <= 0x2A6DF)
    }

    private static func isASCIILetter(_ s: UnicodeScalar) -> Bool {
        (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    // MARK: - Recording & Flushing

    /// Record typed counts for `date` asynchronously (O(1) memory update, zero typing stall).
    public func record(zhChars: Int, enWords: Int, on date: Date = Date()) {
        guard zhChars > 0 || enWords > 0 else { return }
        let dayKey = formatDay(date)
        var shouldSchedule = false
        var needsRollup = false

        lock.lock()
        let prev = pendingDeltas[dayKey] ?? (0, 0)
        pendingDeltas[dayKey] = (prev.zh + max(0, zhChars), prev.en + max(0, enWords))
        if !flushScheduled {
            flushScheduled = true
            shouldSchedule = true
        }
        if dayKey != lastRollupDayKey {
            needsRollup = true
        }
        lock.unlock()

        if shouldSchedule {
            ioQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                self.flush()
                if needsRollup {
                    self.rollupOldDailyStats(referenceDate: date)
                }
            }
        }
    }

    /// Synchronously flush any buffered counts to SQLite.
    public func flush() {
        lock.lock()
        flushPendingLocked()
        lock.unlock()
    }

    /// Aggregate all `daily_stats` older than `retentionDays` (default 365 days) into `monthly_stats`
    /// and remove those rolled-up rows from `daily_stats`.
    @discardableResult
    public func rollupOldDailyStats(referenceDate: Date = Date()) -> Int {
        let todayStart = calendar.startOfDay(for: referenceDate)
        let todayKey = formatDay(todayStart)
        guard let cutoffDate = calendar.date(byAdding: .day, value: -(retentionDays - 1), to: todayStart) else {
            return 0
        }
        let cutoffKey = formatDay(cutoffDate)

        lock.lock()
        defer { lock.unlock() }
        flushPendingLocked()
        lastRollupDayKey = todayKey

        guard let db else { return 0 }
        var rolledRows = 0

        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        var insertStmt: OpaquePointer?
        let insertSQL = """
        INSERT INTO monthly_stats (month, zh_chars, en_words)
        SELECT substr(day, 1, 7), SUM(zh_chars), SUM(en_words)
        FROM daily_stats
        WHERE day < ?1
        GROUP BY substr(day, 1, 7)
        ON CONFLICT(month) DO UPDATE SET
            zh_chars = monthly_stats.zh_chars + excluded.zh_chars,
            en_words = monthly_stats.en_words + excluded.en_words;
        """
        var ok = false
        if sqlite3_prepare_v2(db, insertSQL, -1, &insertStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(insertStmt, 1, cutoffKey, -1, SQLITE_TRANSIENT_STATS)
            ok = (sqlite3_step(insertStmt) == SQLITE_DONE)
        }
        sqlite3_finalize(insertStmt)

        if ok {
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM daily_stats WHERE day < ?1;", -1, &delStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(delStmt, 1, cutoffKey, -1, SQLITE_TRANSIENT_STATS)
                if sqlite3_step(delStmt) == SQLITE_DONE {
                    rolledRows = Int(sqlite3_changes(db))
                    sqlite3_exec(db, "COMMIT;", nil, nil, nil)
                } else {
                    sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                }
            } else {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            }
            sqlite3_finalize(delStmt)
        } else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        }
        return rolledRows
    }

    /// Clear all recorded daily and monthly statistics.
    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        pendingDeltas.removeAll()
        flushScheduled = false
        guard let db else { return }
        sqlite3_exec(db, "DELETE FROM daily_stats; DELETE FROM monthly_stats;", nil, nil, nil)
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    // MARK: - Queries

    /// Fast today-only totals for menu bar display.
    public func todayTotals(referenceDate: Date = Date()) -> (zhChars: Int, enWords: Int) {
        let todayKey = formatDay(calendar.startOfDay(for: referenceDate))
        lock.lock()
        defer { lock.unlock() }
        flushPendingLocked()
        guard let db else { return (0, 0) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "SELECT zh_chars, en_words FROM daily_stats WHERE day = ?1 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, todayKey, -1, SQLITE_TRANSIENT_STATS)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return (Int(sqlite3_column_int64(stmt, 0)), Int(sqlite3_column_int64(stmt, 1)))
            }
        }
        return (0, 0)
    }

    /// Build a complete report for the requested dimension (`day`, `week`, `month`, `year`).
    /// - Parameter limit: Number of buckets to return (`<= 0` means all available history for `month`/`year`).
    public func report(
        granularity: TypingStatsGranularity,
        limit: Int = 14,
        referenceDate: Date = Date()
    ) -> TypingStatsReport {
        rollupOldDailyStats(referenceDate: referenceDate)

        lock.lock()
        defer { lock.unlock() }
        flushPendingLocked()

        let dailyMap = loadAllDailyLocked()
        let monthlyArchive = loadAllMonthlyLocked()
        let todayStart = calendar.startOfDay(for: referenceDate)

        // Combine monthly archive + daily rows cleanly (disjoint by rollup invariant -> zero double-count)
        var combinedMonths: [String: (zh: Int, en: Int)] = monthlyArchive
        for (dayKey, val) in dailyMap {
            let monthKey = String(dayKey.prefix(7))
            let prev = combinedMonths[monthKey] ?? (0, 0)
            combinedMonths[monthKey] = (prev.zh + val.zh, prev.en + val.en)
        }

        // Compute summary KPIs
        let todayKey = formatDay(todayStart)
        let todayVal = dailyMap[todayKey] ?? (0, 0)

        let thisWeekStart = startOfWeek(for: todayStart)
        var thisWeekZh = 0, thisWeekEn = 0
        for offset in 0..<7 {
            if let d = calendar.date(byAdding: .day, value: offset, to: thisWeekStart),
               let v = dailyMap[formatDay(d)] {
                thisWeekZh += v.zh
                thisWeekEn += v.en
            }
        }

        let thisMonthKey = String(todayKey.prefix(7))
        let thisMonthVal = combinedMonths[thisMonthKey] ?? (0, 0)

        var allTimeZh = 0, allTimeEn = 0
        for v in combinedMonths.values {
            allTimeZh += v.zh
            allTimeEn += v.en
        }

        let summary = TypingStatsSummary(
            todayZh: todayVal.zh,
            todayEn: todayVal.en,
            thisWeekZh: thisWeekZh,
            thisWeekEn: thisWeekEn,
            thisMonthZh: thisMonthVal.zh,
            thisMonthEn: thisMonthVal.en,
            allTimeZh: allTimeZh,
            allTimeEn: allTimeEn,
            cachedDailyCount: dailyMap.count,
            archivedMonthCount: monthlyArchive.count
        )

        let buckets: [TypingStatsBucket]
        switch granularity {
        case .day:
            let count = max(1, min(retentionDays, limit > 0 ? limit : 14))
            buckets = buildDayBuckets(dailyMap: dailyMap, todayStart: todayStart, count: count)
        case .week:
            let count = max(1, min(53, limit > 0 ? limit : 12))
            buckets = buildWeekBuckets(dailyMap: dailyMap, todayStart: todayStart, count: count)
        case .month:
            buckets = buildMonthBuckets(combinedMonths: combinedMonths, todayStart: todayStart, limit: limit)
        case .year:
            buckets = buildYearBuckets(combinedMonths: combinedMonths, todayStart: todayStart)
        }

        return TypingStatsReport(granularity: granularity, summary: summary, buckets: buckets)
    }

    // MARK: - Bucket Builders

    private func buildDayBuckets(
        dailyMap: [String: (zh: Int, en: Int)],
        todayStart: Date,
        count: Int
    ) -> [TypingStatsBucket] {
        let weekdays = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        var out: [TypingStatsBucket] = []
        out.reserveCapacity(count)
        for offset in stride(from: -(count - 1), through: 0, by: 1) {
            guard let d = calendar.date(byAdding: .day, value: offset, to: todayStart) else { continue }
            let key = formatDay(d)
            let comps = calendar.dateComponents([.month, .day, .weekday], from: d)
            let m = comps.month ?? 1
            let day = comps.day ?? 1
            let wd = weekdays[min(max(comps.weekday ?? 1, 1), 7)]
            let val = dailyMap[key] ?? (0, 0)
            out.append(TypingStatsBucket(
                id: key,
                label: String(format: "%02d/%02d", m, day),
                detailLabel: "\(key)（\(wd)）",
                zhChars: val.zh,
                enWords: val.en
            ))
        }
        return out
    }

    private func buildWeekBuckets(
        dailyMap: [String: (zh: Int, en: Int)],
        todayStart: Date,
        count: Int
    ) -> [TypingStatsBucket] {
        let curWeekStart = startOfWeek(for: todayStart)
        var out: [TypingStatsBucket] = []
        out.reserveCapacity(count)
        for wOffset in stride(from: -(count - 1), through: 0, by: 1) {
            guard let wStart = calendar.date(byAdding: .day, value: wOffset * 7, to: curWeekStart),
                  let wEnd = calendar.date(byAdding: .day, value: 6, to: wStart) else { continue }
            var zh = 0, en = 0
            for dOffset in 0..<7 {
                if let d = calendar.date(byAdding: .day, value: dOffset, to: wStart),
                   let v = dailyMap[formatDay(d)] {
                    zh += v.zh
                    en += v.en
                }
            }
            let sComps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear, .month, .day], from: wStart)
            let eComps = calendar.dateComponents([.month, .day], from: wEnd)
            let yr = sComps.yearForWeekOfYear ?? (calendar.component(.year, from: wStart))
            let wk = sComps.weekOfYear ?? 1
            let id = String(format: "%04d-W%02d", yr, wk)
            let shortRange = String(format: "%02d/%02d", sComps.month ?? 1, sComps.day ?? 1)
            let fullRange = String(
                format: "%04d 第%02d周（%02d/%02d–%02d/%02d）",
                yr, wk, sComps.month ?? 1, sComps.day ?? 1, eComps.month ?? 1, eComps.day ?? 1
            )
            out.append(TypingStatsBucket(
                id: id,
                label: shortRange,
                detailLabel: fullRange,
                zhChars: zh,
                enWords: en
            ))
        }
        return out
    }

    private func buildMonthBuckets(
        combinedMonths: [String: (zh: Int, en: Int)],
        todayStart: Date,
        limit: Int
    ) -> [TypingStatsBucket] {
        let curComps = calendar.dateComponents([.year, .month], from: todayStart)
        let curY = curComps.year ?? 2026
        let curM = curComps.month ?? 1
        let curTotal = curY * 12 + (curM - 1)

        let startTotal: Int
        if limit > 0 {
            startTotal = curTotal - (limit - 1)
        } else if let earliestKey = combinedMonths.keys.min(),
                  let (ey, em) = parseMonthKey(earliestKey) {
            startTotal = min(curTotal - 11, ey * 12 + (em - 1))
        } else {
            startTotal = curTotal - 11
        }

        var out: [TypingStatsBucket] = []
        for idx in startTotal...curTotal {
            let y = idx / 12
            let m = (idx % 12) + 1
            let key = String(format: "%04d-%02d", y, m)
            let val = combinedMonths[key] ?? (0, 0)
            let label = (y == curY) ? "\(m)月" : String(format: "%02d/%02d", y % 100, m)
            out.append(TypingStatsBucket(
                id: key,
                label: label,
                detailLabel: String(format: "%04d年%02d月", y, m),
                zhChars: val.zh,
                enWords: val.en
            ))
        }
        return out
    }

    private func buildYearBuckets(
        combinedMonths: [String: (zh: Int, en: Int)],
        todayStart: Date
    ) -> [TypingStatsBucket] {
        var yearly: [Int: (zh: Int, en: Int)] = [:]
        for (monthKey, val) in combinedMonths {
            if let y = Int(monthKey.prefix(4)) {
                let prev = yearly[y] ?? (0, 0)
                yearly[y] = (prev.zh + val.zh, prev.en + val.en)
            }
        }
        let curYear = calendar.component(.year, from: todayStart)
        let minYear = min(curYear, yearly.keys.min() ?? curYear)

        var out: [TypingStatsBucket] = []
        for y in minYear...curYear {
            let val = yearly[y] ?? (0, 0)
            out.append(TypingStatsBucket(
                id: "\(y)",
                label: "\(y)",
                detailLabel: "\(y)年",
                zhChars: val.zh,
                enWords: val.en
            ))
        }
        return out
    }

    // MARK: - SQLite Internals

    private func openDB(path: String) {
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            let initSQL = """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS daily_stats (
                day TEXT PRIMARY KEY,
                zh_chars INTEGER NOT NULL DEFAULT 0,
                en_words INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS monthly_stats (
                month TEXT PRIMARY KEY,
                zh_chars INTEGER NOT NULL DEFAULT 0,
                en_words INTEGER NOT NULL DEFAULT 0
            );
            """
            sqlite3_exec(db, initSQL, nil, nil, nil)
            sqlite3_prepare_v2(
                db,
                """
                INSERT INTO daily_stats (day, zh_chars, en_words)
                VALUES (?1, ?2, ?3)
                ON CONFLICT(day) DO UPDATE SET
                    zh_chars = daily_stats.zh_chars + excluded.zh_chars,
                    en_words = daily_stats.en_words + excluded.en_words;
                """,
                -1,
                &stmtUpsertDay,
                nil
            )
        }
    }

    private func flushPendingLocked() {
        flushScheduled = false
        guard !pendingDeltas.isEmpty else { return }
        let batch = pendingDeltas
        pendingDeltas.removeAll(keepingCapacity: true)
        guard let db, let stmt = stmtUpsertDay else { return }

        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        for (dayKey, delta) in batch {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, dayKey, -1, SQLITE_TRANSIENT_STATS)
            sqlite3_bind_int64(stmt, 2, Int64(delta.zh))
            sqlite3_bind_int64(stmt, 3, Int64(delta.en))
            sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func loadAllDailyLocked() -> [String: (zh: Int, en: Int)] {
        var map: [String: (zh: Int, en: Int)] = [:]
        guard let db else { return map }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "SELECT day, zh_chars, en_words FROM daily_stats;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    map[String(cString: ptr)] = (
                        Int(sqlite3_column_int64(stmt, 1)),
                        Int(sqlite3_column_int64(stmt, 2))
                    )
                }
            }
        }
        return map
    }

    private func loadAllMonthlyLocked() -> [String: (zh: Int, en: Int)] {
        var map: [String: (zh: Int, en: Int)] = [:]
        guard let db else { return map }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "SELECT month, zh_chars, en_words FROM monthly_stats;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    map[String(cString: ptr)] = (
                        Int(sqlite3_column_int64(stmt, 1)),
                        Int(sqlite3_column_int64(stmt, 2))
                    )
                }
            }
        }
        return map
    }

    // MARK: - Date Formatting Helpers

    private func formatDay(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    private func startOfWeek(for dayStart: Date) -> Date {
        let wd = calendar.component(.weekday, from: dayStart) // 1=Sun, 2=Mon, ..., 7=Sat
        let daysSinceMonday = (wd + 5) % 7
        return calendar.date(byAdding: .day, value: -daysSinceMonday, to: dayStart) ?? dayStart
    }

    private func parseMonthKey(_ key: String) -> (Int, Int)? {
        let parts = key.split(separator: "-")
        guard parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]), (1...12).contains(m) else {
            return nil
        }
        return (y, m)
    }
}

private let SQLITE_TRANSIENT_STATS = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
