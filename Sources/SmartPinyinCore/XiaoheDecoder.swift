import Foundation

/// A single decoded token in a Xiaohe Shuangpin sequence.
public struct XiaoheToken: Equatable, Hashable, Sendable {
    /// Raw 1- or 2-character Xiaohe code typed by the user (e.g. "hc", "ul", "n").
    public let rawCode: String
    /// Decoded full pinyin syllable if complete & valid (e.g. "hao", "shuang"), or initial prefix if partial (e.g. "sh", "n").
    public let pinyin: String
    /// True if this token is a complete valid Mandarin syllable; false if it's a trailing 1-char initial or unknown code.
    public let isComplete: Bool
    /// Character range in the raw input string (offset, length).
    public let offset: Int
    public let length: Int
}

/// Decoded result of a Xiaohe Shuangpin input string.
public struct XiaoheDecodeResult: Equatable, Sendable {
    public let tokens: [XiaoheToken]
    /// Complete decoded syllables plus optional partial trailing prefix.
    public var syllables: [String] { tokens.map(\.pinyin) }
    public var completeSyllables: [String] { tokens.filter(\.isComplete).map(\.pinyin) }
    public var hasTrailingPartial: Bool { tokens.last.map { !$0.isComplete } ?? false }
    public var trailingPartial: String? {
        guard let last = tokens.last, !last.isComplete else { return nil }
        return last.pinyin
    }
    /// Raw Xiaohe code segmented with spaces/apostrophes for display (e.g. "xn he ul pb").
    public var formattedRawCode: String {
        tokens.map(\.rawCode).joined(separator: " ")
    }
    /// Decoded full pinyin display hint (e.g. "xiao he shuang pin").
    public var decodedFullPinyinHint: String {
        tokens.map(\.pinyin).joined(separator: "'")
    }
}

/// Complete, spec-accurate **小鹤双拼 (Xiaohe Shuangpin)** encoder and decoder.
///
/// Key mapping reference (Official 小鹤双拼):
/// - Digraph initials: `u` -> `sh`, `i` -> `ch`, `v` -> `zh`
/// - Zero-initial rules:
///   - 1-letter: `a` -> `aa`, `e` -> `ee`, `o` -> `oo`
///   - 2-letter: `ai`->`ai`, `an`->`an`, `ao`->`ao`, `ei`->`ei`, `en`->`en`, `er`->`er`, `ou`->`ou`
///   - 3-letter: `ang` -> `ah`, `eng` -> `eg`
/// - Finals:
///   q=iu, w=ei, e=e, r=uan, t=ue/ve, y=un, u=u, i=i, o=o/uo, p=ie,
///   a=a, s=ong/iong, d=ai, f=en, g=eng, h=ang, j=an, k=ing/uai, l=iang/uang,
///   z=ou, x=ia/ua, c=ao, v=ui/v(ü), b=in, n=iao, m=ian
public enum XiaoheDecoder {

    /// Initial key -> Pinyin initial.
    public static let initialKeyMap: [Character: String] = [
        "b": "b", "p": "p", "m": "m", "f": "f",
        "d": "d", "t": "t", "n": "n", "l": "l",
        "g": "g", "k": "k", "h": "h",
        "j": "j", "q": "q", "x": "x",
        "r": "r", "z": "z", "c": "c", "s": "s",
        "y": "y", "w": "w",
        "u": "sh", "i": "ch", "v": "zh",
    ]

    /// Pinyin initial -> Xiaohe initial key.
    public static let initialToKey: [String: Character] = {
        var map: [String: Character] = [:]
        for (k, v) in initialKeyMap {
            map[v] = k
        }
        return map
    }()

    /// Final key -> possible Pinyin finals (disambiguated by valid Mandarin phonology).
    public static let finalKeyMap: [Character: [String]] = [
        "q": ["iu"],
        "w": ["ei"],
        "e": ["e"],
        "r": ["uan"],
        "t": ["ue", "ve"],
        "y": ["un"],
        "u": ["u"],
        "i": ["i"],
        "o": ["o", "uo"],
        "p": ["ie"],
        "a": ["a"],
        "s": ["ong", "iong"],
        "d": ["ai"],
        "f": ["en"],
        "g": ["eng"],
        "h": ["ang"],
        "j": ["an"],
        "k": ["ing", "uai"],
        "l": ["iang", "uang"],
        "z": ["ou"],
        "x": ["ia", "ua"],
        "c": ["ao"],
        "v": ["ui", "v"],
        "b": ["in"],
        "n": ["iao"],
        "m": ["ian"],
    ]

    /// Pinyin final -> Xiaohe final key.
    public static let finalToKey: [String: Character] = {
        var map: [String: Character] = [:]
        for (k, finals) in finalKeyMap {
            for f in finals {
                map[f] = k
            }
        }
        return map
    }()

    /// Exact official zero-initial Xiaohe two-letter codes.
    public static let zeroInitialCodeToSyllable: [String: String] = [
        "aa": "a",
        "ai": "ai",
        "an": "an",
        "ah": "ang",
        "ao": "ao",
        "ee": "e",
        "ei": "ei",
        "en": "en",
        "eg": "eng",
        "er": "er",
        "oo": "o",
        "ou": "ou",
    ]

    public static let zeroInitialSyllableToCode: [String: String] = {
        var map: [String: String] = [:]
        for (code, syl) in zeroInitialCodeToSyllable {
            map[syl] = code
        }
        return map
    }()

    /// Complete precomputed 2-letter Xiaohe code -> canonical Mandarin syllable lookup table.
    public static let codeToSyllable: [String: String] = {
        var table = zeroInitialCodeToSyllable
        for (iniKey, ini) in initialKeyMap {
            for (finKey, candidateFinals) in finalKeyMap {
                let code = "\(iniKey)\(finKey)"
                // Find the unique valid Mandarin syllable for (ini, candidateFinal).
                // Note: special care for `l` + `o`: in Xiaohe `lo` maps to `luo` (common) rather than dialect `lo`.
                var matched: String?
                if iniKey == "l" && finKey == "o" {
                    matched = "luo"
                } else {
                    for fin in candidateFinals {
                        let candidate = ini + fin
                        if PinyinTable.validSyllables.contains(candidate) {
                            matched = candidate
                            break
                        }
                    }
                }
                if let matched {
                    table[code] = matched
                }
            }
        }
        return table
    }()

    /// Complete precomputed Mandarin syllable -> 2-letter Xiaohe code lookup table.
    public static let syllableToCode: [String: String] = {
        var table: [String: String] = [:]
        for syl in PinyinTable.validSyllables {
            if let zero = zeroInitialSyllableToCode[syl] {
                table[syl] = zero
                continue
            }
            let (ini, fin) = PinyinTable.splitInitialFinal(syl)
            if let iniKey = initialToKey[ini], let finKey = finalToKey[fin] {
                table[syl] = "\(iniKey)\(finKey)"
            }
        }
        return table
    }()

    /// Decode a 2-letter Xiaohe code into a full Pinyin syllable (if valid).
    public static func decodePair(_ pair: String) -> String? {
        codeToSyllable[pair.lowercased()]
    }

    /// Decode a single leading Xiaohe key into its initial prefix (for partial/odd-length preview).
    public static func decodeSingleInitial(_ ch: Character) -> String {
        let lower = Character(ch.lowercased())
        if let ini = initialKeyMap[lower] {
            return ini
        }
        return String(lower)
    }

    /// Encode a single Mandarin syllable into its 2-letter Xiaohe code.
    public static func encodeSyllable(_ syllable: String) -> String? {
        syllableToCode[PinyinTable.normalizeSyllable(syllable)]
    }

    /// Encode a sequence of syllables into a Xiaohe Shuangpin string.
    public static func encodeSyllables(_ syllables: [String]) -> String {
        syllables.compactMap { encodeSyllable($0) }.joined()
    }

    /// Decode a full raw Xiaohe Shuangpin input stream into tokens.
    /// Supports apostrophe `'` separators (if user manually breaks), standard 2-char pairs,
    /// and a trailing 1-char initial preview when input length is odd.
    public static func decode(_ rawInput: String) -> XiaoheDecodeResult {
        let cleaned = rawInput.lowercased()
        let chars = Array(cleaned)
        var tokens: [XiaoheToken] = []
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                i += 1
                continue
            }
            if !ch.isASCII || !ch.isLetter {
                i += 1
                continue
            }

            if i + 1 < chars.count && chars[i + 1].isASCII && chars[i + 1].isLetter {
                let pair = String([ch, chars[i + 1]])
                if let syl = codeToSyllable[pair] {
                    tokens.append(XiaoheToken(
                        rawCode: pair,
                        pinyin: syl,
                        isComplete: true,
                        offset: i,
                        length: 2
                    ))
                    i += 2
                    continue
                } else {
                    // Invalid 2-char Xiaohe pair: treat first char as abbreviated initial (简拼)
                    // so typing initials like "xhsp" still degrades gracefully instead of dead-ending!
                    let ini = decodeSingleInitial(ch)
                    tokens.append(XiaoheToken(
                        rawCode: String(ch),
                        pinyin: ini,
                        isComplete: false,
                        offset: i,
                        length: 1
                    ))
                    i += 1
                    continue
                }
            } else {
                // Odd trailing character: partial initial preview
                let ini = decodeSingleInitial(ch)
                tokens.append(XiaoheToken(
                    rawCode: String(ch),
                    pinyin: ini,
                    isComplete: false,
                    offset: i,
                    length: 1
                ))
                i += 1
            }
        }

        return XiaoheDecodeResult(tokens: tokens)
    }

    /// Structured keyboard key info for rendering the interactive Xiaohe Shuangpin cheat sheet UI.
    public struct KeyHint: Identifiable, Sendable {
        public let id: String
        public let key: String
        public let initial: String?
        public let finals: [String]
        public let zeroInitialExample: String?
    }

    public static let keyboardRows: [[KeyHint]] = [
        // Row 1: Q W E R T Y U I O P
        [
            KeyHint(key: "Q", initial: nil, finals: ["iu"], zeroInitialExample: nil),
            KeyHint(key: "W", initial: nil, finals: ["ei"], zeroInitialExample: nil),
            KeyHint(key: "E", initial: nil, finals: ["e"], zeroInitialExample: "ee=e, ei, en, eg=eng, er"),
            KeyHint(key: "R", initial: nil, finals: ["uan"], zeroInitialExample: nil),
            KeyHint(key: "T", initial: nil, finals: ["ue", "üe"], zeroInitialExample: nil),
            KeyHint(key: "Y", initial: nil, finals: ["un"], zeroInitialExample: nil),
            KeyHint(key: "U", initial: "sh", finals: ["u"], zeroInitialExample: nil),
            KeyHint(key: "I", initial: "ch", finals: ["i"], zeroInitialExample: nil),
            KeyHint(key: "O", initial: nil, finals: ["o", "uo"], zeroInitialExample: "oo=o, ou"),
            KeyHint(key: "P", initial: nil, finals: ["ie"], zeroInitialExample: nil),
        ],
        // Row 2: A S D F G H J K L
        [
            KeyHint(key: "A", initial: nil, finals: ["a"], zeroInitialExample: "aa=a, ai, an, ah=ang, ao"),
            KeyHint(key: "S", initial: nil, finals: ["ong", "iong"], zeroInitialExample: nil),
            KeyHint(key: "D", initial: nil, finals: ["ai"], zeroInitialExample: nil),
            KeyHint(key: "F", initial: nil, finals: ["en"], zeroInitialExample: nil),
            KeyHint(key: "G", initial: nil, finals: ["eng"], zeroInitialExample: nil),
            KeyHint(key: "H", initial: nil, finals: ["ang"], zeroInitialExample: nil),
            KeyHint(key: "J", initial: nil, finals: ["an"], zeroInitialExample: nil),
            KeyHint(key: "K", initial: nil, finals: ["ing", "uai"], zeroInitialExample: nil),
            KeyHint(key: "L", initial: nil, finals: ["iang", "uang"], zeroInitialExample: nil),
        ],
        // Row 3: Z X C V B N M
        [
            KeyHint(key: "Z", initial: nil, finals: ["ou"], zeroInitialExample: nil),
            KeyHint(key: "X", initial: nil, finals: ["ia", "ua"], zeroInitialExample: nil),
            KeyHint(key: "C", initial: nil, finals: ["ao"], zeroInitialExample: nil),
            KeyHint(key: "V", initial: "zh", finals: ["ui", "ü"], zeroInitialExample: nil),
            KeyHint(key: "B", initial: nil, finals: ["in"], zeroInitialExample: nil),
            KeyHint(key: "N", initial: nil, finals: ["iao"], zeroInitialExample: nil),
            KeyHint(key: "M", initial: nil, finals: ["ian"], zeroInitialExample: nil),
        ],
    ]
}

extension XiaoheDecoder.KeyHint {
    init(key: String, initial: String?, finals: [String], zeroInitialExample: String?) {
        self.id = key
        self.key = key
        self.initial = initial
        self.finals = finals
        self.zeroInitialExample = zeroInitialExample
    }
}
