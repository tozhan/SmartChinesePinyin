import Foundation

/// A single segmented syllable span in a Full Pinyin input string.
public struct PinyinSpan: Equatable, Hashable, Sendable {
    public let syllable: String
    /// True if `syllable` is a complete valid Mandarin syllable; false if it is a partial prefix/initial (e.g. `zh`, `n`, `xia`).
    public let isComplete: Bool
    /// Character offset and length in the original raw input string.
    public let start: Int
    public let length: Int

    public var end: Int { start + length }
}

/// One valid segmentation path over the raw full-pinyin string.
public struct PinyinSegmentation: Equatable, Sendable {
    public let spans: [PinyinSpan]
    public let cost: Double

    public var syllables: [String] { spans.map(\.syllable) }
    public var displayString: String { spans.map(\.syllable).joined(separator: "'") }
    public var isAllComplete: Bool { spans.allSatisfy(\.isComplete) }
}

/// Full Pinyin (全拼) segmenter supporting:
/// - Exact multi-way DP segmentation (e.g. `xian` -> `["xian"]` AND `["xi", "an"]`; `fangan` -> `["fang", "an"]` AND `["fan", "gan"]`)
/// - Manual apostrophe delimiters (`xi'an`, `fang'an`)
/// - Abbreviated initial-only input (简拼: `nh` -> `["n", "h"]`, `xhsp` -> `["x", "h", "s", "p"]`, `zrm` -> `["z", "r", "m"]`)
/// - Partial trailing syllable prefixes (`niha` -> `["ni", "ha"]`, `shuruf` -> `["shu", "ru", "f"]`)
public enum FullPinyinParser {

    /// Compute the top-K best segmentations of `rawInput` ordered by lowest cost.
    public static func segment(_ rawInput: String, maxPaths: Int = 4) -> [PinyinSegmentation] {
        let lower = rawInput.lowercased()
        guard !lower.isEmpty else { return [] }

        // Handle explicit apostrophe delimiters by segmenting chunks independently and combining top paths.
        if lower.contains("'") {
            return segmentWithApostrophes(lower, maxPaths: maxPaths)
        }

        return segmentChunk(lower, baseOffset: 0, maxPaths: maxPaths)
    }

    /// Convenience helper returning the single best segmentation.
    public static func bestSegmentation(_ rawInput: String) -> PinyinSegmentation? {
        segment(rawInput, maxPaths: 1).first
    }

    private static func segmentWithApostrophes(_ raw: String, maxPaths: Int) -> [PinyinSegmentation] {
        let chars = Array(raw)
        var chunks: [(String, Int)] = []
        var start = 0
        var i = 0
        while i < chars.count {
            if chars[i] == "'" {
                if i > start {
                    chunks.append((String(chars[start..<i]), start))
                }
                start = i + 1
            }
            i += 1
        }
        if start < chars.count {
            chunks.append((String(chars[start..<chars.count]), start))
        }
        guard !chunks.isEmpty else { return [] }

        var combined: [PinyinSegmentation] = [PinyinSegmentation(spans: [], cost: 0)]
        for (chunk, offset) in chunks {
            let chunkPaths = segmentChunk(chunk, baseOffset: offset, maxPaths: maxPaths)
            var next: [PinyinSegmentation] = []
            for base in combined {
                for cp in chunkPaths {
                    next.append(PinyinSegmentation(
                        spans: base.spans + cp.spans,
                        cost: base.cost + cp.cost
                    ))
                }
            }
            next.sort { $0.cost < $1.cost }
            combined = Array(next.prefix(maxPaths))
        }
        return combined
    }

    /// K-best shortest-path DP segmentation on a pure lowercase ASCII chunk without apostrophes.
    private static func segmentChunk(_ chunk: String, baseOffset: Int, maxPaths: Int) -> [PinyinSegmentation] {
        let chars = Array(chunk)
        let n = chars.count
        guard n > 0 else { return [] }

        // dp[pos] holds the best K paths reaching index `pos`.
        var dp: [[PinyinSegmentation]] = Array(repeating: [], count: n + 1)
        dp[0] = [PinyinSegmentation(spans: [], cost: 0)]

        for i in 0..<n {
            let prefixes = dp[i]
            guard !prefixes.isEmpty else { continue }

            let maxLen = min(6, n - i) // Longest Mandarin pinyin syllable is 6 chars (e.g. "zhuang", "shuang", "chuang")
            var emittedAny = false

            for len in 1...maxLen {
                let sub = String(chars[i..<(i + len)])
                let norm = PinyinTable.normalizeSyllable(sub)
                let isAtEnd = (i + len == n)

                if PinyinTable.validSyllables.contains(norm) {
                    // Complete valid syllable!
                    // Prefer longer valid syllables (e.g. "xian" slightly preferred over "xi'an", "fang'an" over "fan'gan",
                    // while still keeping both in top-K!).
                    // Cost formula: small per-syllable overhead (1.0) minus mild length bonus.
                    // Note: length-1 vowel syllables ("a", "e", "o") get slight penalty when non-initial to avoid over-splitting.
                    var edgeCost = 1.0 - Double(len) * 0.08
                    if len == 1 && i > 0 {
                        edgeCost += 0.35
                    }
                    let span = PinyinSpan(
                        syllable: norm,
                        isComplete: true,
                        start: baseOffset + i,
                        length: len
                    )
                    extend(dp: &dp, from: prefixes, to: i + len, span: span, edgeCost: edgeCost, maxPaths: maxPaths)
                    emittedAny = true
                } else if isAtEnd && PinyinTable.validPrefixes.contains(norm) {
                    // Trailing partial prefix (e.g., user is mid-syllable typing "shuruf" or "niha")
                    let edgeCost = 1.45 - Double(len) * 0.05
                    let span = PinyinSpan(
                        syllable: norm,
                        isComplete: false,
                        start: baseOffset + i,
                        length: len
                    )
                    extend(dp: &dp, from: prefixes, to: i + len, span: span, edgeCost: edgeCost, maxPaths: maxPaths)
                    emittedAny = true
                } else if len == 2 && (norm == "zh" || norm == "ch" || norm == "sh") {
                    // Mid-string digraph initial (简拼 like "zhr" -> zh + r)
                    let edgeCost = 2.1
                    let span = PinyinSpan(
                        syllable: norm,
                        isComplete: false,
                        start: baseOffset + i,
                        length: 2
                    )
                    extend(dp: &dp, from: prefixes, to: i + len, span: span, edgeCost: edgeCost, maxPaths: maxPaths)
                    emittedAny = true
                } else if len == 1 && PinyinTable.singleLetterInitials.contains(chars[i]) {
                    // Single-letter abbreviated initial (简拼 like "nh" -> n + h, "srf" -> s + r + f)
                    let edgeCost = 2.35
                    let span = PinyinSpan(
                        syllable: norm,
                        isComplete: false,
                        start: baseOffset + i,
                        length: 1
                    )
                    extend(dp: &dp, from: prefixes, to: i + len, span: span, edgeCost: edgeCost, maxPaths: maxPaths)
                    emittedAny = true
                }
            }

            // Fallback: if character is unrecognized (e.g. stray 'v' or 'u' or 'i' alone), consume 1 char with high penalty
            // so DP never produces an empty path.
            if !emittedAny {
                let sub = String(chars[i])
                let span = PinyinSpan(
                    syllable: sub,
                    isComplete: false,
                    start: baseOffset + i,
                    length: 1
                )
                extend(dp: &dp, from: prefixes, to: i + 1, span: span, edgeCost: 4.0, maxPaths: maxPaths)
            }
        }

        // Deduplicate by syllable sequence while preserving best cost
        var seen = Set<String>()
        var results: [PinyinSegmentation] = []
        for path in dp[n].sorted(by: { $0.cost < $1.cost }) {
            let key = path.displayString
            if seen.insert(key).inserted {
                results.append(path)
                if results.count >= maxPaths { break }
            }
        }
        return results
    }

    private static func extend(
        dp: inout [[PinyinSegmentation]],
        from prefixes: [PinyinSegmentation],
        to nextPos: Int,
        span: PinyinSpan,
        edgeCost: Double,
        maxPaths: Int
    ) {
        var bucket = dp[nextPos]
        for p in prefixes {
            bucket.append(PinyinSegmentation(
                spans: p.spans + [span],
                cost: p.cost + edgeCost
            ))
        }
        bucket.sort { $0.cost < $1.cost }
        if bucket.count > maxPaths * 2 {
            bucket = Array(bucket.prefix(maxPaths * 2))
        }
        dp[nextPos] = bucket
    }
}
