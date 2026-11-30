import Foundation

/// Complete inventory of valid standard Mandarin Pinyin syllables (without tones).
/// Note on `ü`: canonical storage uses `v` for `lv`, `nv`, `lve`, `nve`,
/// and standard `u`/`ue` for `ju/qu/xu/yu` and `jue/que/xue/yue`.
public enum PinyinTable {
    /// Complete set of ~412 valid Mandarin Pinyin syllables.
    public static let validSyllables: Set<String> = [
        // Zero-initial (12)
        "a", "ai", "an", "ang", "ao",
        "e", "ei", "en", "eng", "er",
        "o", "ou",
        // b (16)
        "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng",
        "bi", "bian", "biao", "bie", "bin", "bing", "bo", "bu",
        // p (17)
        "pa", "pai", "pan", "pang", "pao", "pei", "pen", "peng",
        "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu",
        // m (19)
        "ma", "mai", "man", "mang", "mao", "me", "mei", "men", "meng",
        "mi", "mian", "miao", "mie", "min", "ming", "miu", "mo", "mou", "mu",
        // f (9)
        "fa", "fan", "fang", "fei", "fen", "feng", "fo", "fou", "fu",
        // d (21)
        "da", "dai", "dan", "dang", "dao", "de", "dei", "den", "deng",
        "di", "dia", "dian", "diao", "die", "ding", "diu", "dong", "dou",
        "du", "duan", "dui", "dun", "duo",
        // t (19)
        "ta", "tai", "tan", "tang", "tao", "te", "teng",
        "ti", "tian", "tiao", "tie", "ting", "tong", "tou",
        "tu", "tuan", "tui", "tun", "tuo",
        // n (25)
        "na", "nai", "nan", "nang", "nao", "ne", "nei", "nen", "neng",
        "ni", "nian", "niang", "niao", "nie", "nin", "ning", "niu",
        "nong", "nou", "nu", "nuan", "nun", "nuo", "nv", "nve",
        // l (26)
        "la", "lai", "lan", "lang", "lao", "le", "lei", "leng",
        "li", "lia", "lian", "liang", "liao", "lie", "lin", "ling", "liu",
        "lo", "long", "lou", "lu", "luan", "lun", "luo", "lv", "lve",
        // g (19)
        "ga", "gai", "gan", "gang", "gao", "ge", "gei", "gen", "geng",
        "gong", "gou", "gu", "gua", "guai", "guan", "guang", "gui", "gun", "guo",
        // k (18)
        "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng",
        "kong", "kou", "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo",
        // h (19)
        "ha", "hai", "han", "hang", "hao", "he", "hei", "hen", "heng",
        "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui", "hun", "huo",
        // j (14)
        "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong",
        "jiu", "ju", "juan", "jue", "jun",
        // q (14)
        "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong",
        "qiu", "qu", "quan", "que", "qun",
        // x (14)
        "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing", "xiong",
        "xiu", "xu", "xuan", "xue", "xun",
        // zh (20)
        "zha", "zhai", "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng",
        "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai", "zhuan", "zhuang", "zhui", "zhun", "zhuo",
        // ch (19)
        "cha", "chai", "chan", "chang", "chao", "che", "chen", "cheng",
        "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo",
        // sh (19)
        "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng",
        "shi", "shou", "shu", "shua", "shuai", "shuan", "shuang", "shui", "shun", "shuo",
        // r (14)
        "ran", "rang", "rao", "re", "ren", "reng", "ri", "rong", "rou",
        "ru", "rua", "ruan", "rui", "run", "ruo",
        // z (18)
        "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen", "zeng",
        "zi", "zong", "zou", "zu", "zuan", "zui", "zun", "zuo",
        // c (16)
        "ca", "cai", "can", "cang", "cao", "ce", "cen", "ceng",
        "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo",
        // s (16)
        "sa", "sai", "san", "sang", "sao", "se", "sen", "seng",
        "si", "song", "sou", "su", "suan", "sui", "sun", "suo",
        // y (15)
        "ya", "yan", "yang", "yao", "ye", "yi", "yin", "ying",
        "yo", "yong", "you", "yu", "yuan", "yue", "yun",
        // w (9)
        "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu",
    ]

    /// All prefixes of valid syllables (for fast prefix pruning during DP segmentation).
    public static let validPrefixes: Set<String> = {
        var set = Set<String>()
        for syl in validSyllables {
            var prefix = ""
            for ch in syl {
                prefix.append(ch)
                set.insert(prefix)
            }
        }
        // Also accept `lue`/`nue` aliases for `lve`/`nve`
        for alias in ["lue", "nue"] {
            var prefix = ""
            for ch in alias {
                prefix.append(ch)
                set.insert(prefix)
            }
        }
        return set
    }()

    /// Standard Mandarin initials (ordered longest first for prefix extraction).
    public static let initials: [String] = [
        "zh", "ch", "sh",
        "b", "p", "m", "f", "d", "t", "n", "l",
        "g", "k", "h", "j", "q", "x",
        "r", "z", "c", "s", "y", "w"
    ]

    /// Single-letter initials accepted for abbreviated 简拼 queries.
    public static let singleLetterInitials: Set<Character> = Set("bpmfdtnlgkhjqxrzcsyw")

    /// Normalize user-entered syllable aliases (e.g. `lue` -> `lve`, `nue` -> `nve`, `ü` -> `v`).
    public static func normalizeSyllable(_ raw: String) -> String {
        let lower = raw.lowercased().replacingOccurrences(of: "ü", with: "v")
        if lower == "lue" { return "lve" }
        if lower == "nue" { return "nve" }
        return lower
    }

    public static func isValidSyllable(_ raw: String) -> Bool {
        validSyllables.contains(normalizeSyllable(raw))
    }

    /// Split a valid syllable into `(initial, final)`. Zero-initial syllables return `("", syllable)`.
    public static func splitInitialFinal(_ syllable: String) -> (initial: String, final: String) {
        let s = normalizeSyllable(syllable)
        for ini in initials {
            if s.hasPrefix(ini) {
                let fin = String(s.dropFirst(ini.count))
                if !fin.isEmpty {
                    return (ini, fin)
                }
            }
        }
        return ("", s)
    }

    /// Return the single-letter initial key used for 简拼 (first letter of syllable).
    public static func initialLetter(of syllable: String) -> String {
        guard let first = syllable.first else { return "" }
        return String(first)
    }
}
