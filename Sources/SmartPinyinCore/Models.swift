import Foundation

/// Pinyin input scheme supported by SmartPinyin.
public enum PinyinScheme: String, Codable, CaseIterable, Sendable {
    case fullPinyin = "full"
    case xiaohe = "xiaohe"

    public var displayName: String {
        switch self {
        case .fullPinyin: return "全拼"
        case .xiaohe: return "小鹤双拼"
        }
    }

    public var shortBadge: String {
        switch self {
        case .fullPinyin: return "全拼"
        case .xiaohe: return "小鹤"
        }
    }
}

/// Visual theme for the Sogou-inspired candidate and status windows.
public enum SogouThemeStyle: String, Codable, CaseIterable, Sendable {
    case sogouBlue = "sogou_blue"
    case sogouOrange = "sogou_orange"
    case minimalDark = "minimal_dark"

    public var displayName: String {
        switch self {
        case .sogouBlue: return "搜狗经典蓝"
        case .sogouOrange: return "搜狗暖橙"
        case .minimalDark: return "极简暗夜"
        }
    }
}

/// Candidate layout orientation.
public enum CandidateLayout: String, Codable, CaseIterable, Sendable {
    case grid3x3 = "grid_3x3"
    case horizontal = "horizontal"
    case vertical = "vertical"

    public var displayName: String {
        switch self {
        case .grid3x3: return "3×3 九宫格（现代卡片）"
        case .horizontal: return "横排（经典搜狗）"
        case .vertical: return "竖排"
        }
    }
}

/// Positioning strategy to prevent the candidate panel from obstructing user content.
public enum CandidatePositionMode: String, Codable, CaseIterable, Sendable {
    case smartFollowCaret = "smart_follow"
    case avoidActiveWindow = "avoid_window"
    case bottomDocked = "bottom_docked"

    public var displayName: String {
        switch self {
        case .smartFollowCaret: return "智能跟随光标（自动上下避让）"
        case .avoidActiveWindow: return "自动避让用户窗口（停靠窗口外 / 底部退避）"
        case .bottomDocked: return "固定在屏幕底部居中（零遮挡）"
        }
    }

    public var shortName: String {
        switch self {
        case .smartFollowCaret: return "智能跟随"
        case .avoidActiveWindow: return "窗口外避让"
        case .bottomDocked: return "底部停靠"
        }
    }

    public func next() -> CandidatePositionMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .smartFollowCaret }
        return all[(idx + 1) % all.count]
    }
}

/// Configurable key used to accept the currently highlighted AI auto-recommendation.
public enum RecommendAcceptKey: String, Codable, CaseIterable, Sendable {
    case tab = "tab"
    case rightCommand = "right_command"
    case leftCommand = "left_command"
    case leftControl = "left_control"
    case rightOption = "right_option"
    case rightShift = "right_shift"
    case rightArrow = "right_arrow"
    case enter = "enter"
    case semicolon = "semicolon"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .tab: return "Tab 键"
        case .rightCommand: return "右 Command 键（右 ⌘）"
        case .leftCommand: return "左 Command 键（左 ⌘）"
        case .leftControl: return "左 Control 键（左 ⌃）"
        case .rightOption: return "右 Option 键（右 ⌥）"
        case .rightShift: return "右 Shift 键（右 ⇧）"
        case .rightArrow: return "右方向键（→）"
        case .enter: return "回车键（Return）"
        case .semicolon: return "分号键（;）"
        case .custom: return "自定义按键"
        }
    }

    public var shortBadge: String {
        switch self {
        case .tab: return "Tab"
        case .rightCommand: return "右⌘"
        case .leftCommand: return "左⌘"
        case .leftControl: return "左⌃"
        case .rightOption: return "右⌥"
        case .rightShift: return "右⇧"
        case .rightArrow: return "→"
        case .enter: return "↵"
        case .semicolon: return ";"
        case .custom: return "自定义"
        }
    }

    /// Standard macOS hardware keyCode (Carbon kVK_*), or nil for `.custom`.
    public var hardwareKeyCode: UInt16? {
        switch self {
        case .tab: return 0x30           // kVK_Tab (48)
        case .rightCommand: return 0x36  // kVK_RightCommand (54)
        case .leftCommand: return 0x37   // kVK_Command (55)
        case .leftControl: return 0x3B   // kVK_Control (59)
        case .rightOption: return 0x3D   // kVK_RightOption (61)
        case .rightShift: return 0x3C    // kVK_RightShift (60)
        case .rightArrow: return 0x7C    // kVK_RightArrow (124)
        case .enter: return 0x24         // kVK_Return (36)
        case .semicolon: return 0x29     // kVK_ANSI_Semicolon (41)
        case .custom: return nil
        }
    }

    public var isModifierKey: Bool {
        switch self {
        case .rightCommand, .leftCommand, .leftControl, .rightOption, .rightShift:
            return true
        default:
            return false
        }
    }

    /// Map a recorded hardware keyCode back to a built-in preset when possible.
    public static func preset(forKeyCode keyCode: UInt16) -> RecommendAcceptKey? {
        Self.allCases.first { $0 != .custom && $0.hardwareKeyCode == keyCode }
    }
}

/// Source provenance of a candidate word/phrase.
public enum CandidateSource: String, Codable, Sendable {
    case lexicon          // Local offline SQLite dictionary
    case sentence         // Local Viterbi sentence builder
    case llmReranked      // Lexicon candidate boosted by local LLM using task context
    case llmGenerated     // Generated directly via LLM pinyin-constrained decoding
    case llmNextPredict   // Zero-pinyin next-input prediction from retained task context
    case english          // Local offline English lexicon or task-context English identifier
    case llmEnglish       // English word predicted or context-boosted by local LLM
    case userHistory      // Frequently used by user
    case rawInput         // Literal ASCII fallback
}

/// A single selectable candidate item.
public struct Candidate: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let text: String
    public let pinyin: String
    /// How many characters of the current raw input buffer this candidate consumes.
    /// 0 for zero-pinyin next-input predictions.
    public let consumedInputLength: Int
    /// How many syllables this candidate spans (useful for partial selection).
    public let consumedSyllables: Int
    public let score: Double
    public let source: CandidateSource
    /// Optional short hint badge (e.g. "AI", "续写", "常用")
    public let annotation: String?

    public init(
        text: String,
        pinyin: String = "",
        consumedInputLength: Int = 0,
        consumedSyllables: Int = 0,
        score: Double = 0,
        source: CandidateSource = .lexicon,
        annotation: String? = nil
    ) {
        self.id = "\(text)|\(consumedInputLength)|\(source.rawValue)"
        self.text = text
        self.pinyin = pinyin
        self.consumedInputLength = consumedInputLength
        self.consumedSyllables = consumedSyllables
        self.score = score
        self.source = source
        self.annotation = annotation
    }

    public var isLLMEnhanced: Bool {
        switch source {
        case .llmReranked, .llmGenerated, .llmNextPredict, .llmEnglish:
            return true
        default:
            return false
        }
    }
}

/// Current mode of the floating candidate panel.
public enum PanelMode: String, Sendable {
    case hidden
    case composing      // User is actively typing pinyin / shuangpin
    case nextPredict    // Empty buffer right after commit; showing context-based next-input predictions
}

/// Live status of the local offline LLM daemon.
public struct LLMStatus: Equatable, Sendable {
    public var connected: Bool
    public var modelName: String
    public var availableModels: [String]
    public var isSwitchingModel: Bool
    public var isPredicting: Bool
    public var lastLatencyMs: Double?
    public var kvCacheHits: Int
    public var activeMemMB: Double?
    public var cacheMemMB: Double?
    public var cacheLimitMB: Int?
    public var errorMessage: String?

    public static let offline = LLMStatus(
        connected: false,
        modelName: "本地词库模式",
        isPredicting: false,
        lastLatencyMs: nil,
        kvCacheHits: 0,
        errorMessage: nil
    )

    public init(
        connected: Bool,
        modelName: String,
        availableModels: [String] = [],
        isSwitchingModel: Bool = false,
        isPredicting: Bool = false,
        lastLatencyMs: Double? = nil,
        kvCacheHits: Int = 0,
        errorMessage: String? = nil
    ) {
        self.connected = connected
        self.modelName = modelName
        self.availableModels = availableModels
        self.isSwitchingModel = isSwitchingModel
        self.isPredicting = isPredicting
        self.lastLatencyMs = lastLatencyMs
        self.kvCacheHits = kvCacheHits
        self.errorMessage = errorMessage
    }
}

/// Snapshot emitted to UI layers whenever IME state changes.
public struct InputStateSnapshot: Sendable {
    public var mode: PanelMode
    public var scheme: PinyinScheme
    public var isChineseMode: Bool
    public var isFullWidthPunctuation: Bool
    /// Raw ASCII keystrokes currently being composed (e.g. "nihcuijp" or "nihao").
    public var rawInput: String
    /// Formatted preedit text shown in top row of Sogou candidate bar (e.g. "ni'hao").
    public var preeditDisplay: String
    /// Secondary hint in Xiaohe mode showing decoded full pinyin (e.g. "ni hao shi jie").
    public var secondaryHint: String
    /// Committed prefix already selected during partial multi-word composition.
    public var committedPrefix: String
    public var candidates: [Candidate]
    public var selectedIndex: Int
    public var pageSize: Int
    public var currentPage: Int
    public var totalPages: Int
    public var activeTaskId: String
    public var taskContextTail: String
    public var taskContextLength: Int
    /// Exact character count of the combined context (`windowBackground` + typed text + `committedPrefix`)
    /// actually fed to the local LLM for inference (`0` inside secure/password fields).
    public var llmContextLength: Int = 0
    /// Exact combined text currently fed to the local LLM for inference (empty in secure/password fields),
    /// shown in Preferences so users can inspect what context the LLM actually sees.
    public var llmContextPreview: String = ""
    public var windowBackgroundTail: String
    public var llmStatus: LLMStatus
    /// Latest auto-recommendations for the current task context (used for inline ghost text & recommendation bar).
    public var autoRecommendations: [Candidate]

    public var visibleCandidates: [Candidate] {
        guard !candidates.isEmpty else { return [] }
        let start = currentPage * pageSize
        guard start < candidates.count else { return [] }
        let end = min(start + pageSize, candidates.count)
        return Array(candidates[start..<end])
    }

    public var selectedIndexInPage: Int {
        selectedIndex - currentPage * pageSize
    }

    public static let empty = InputStateSnapshot(
        mode: .hidden,
        scheme: .fullPinyin,
        isChineseMode: true,
        isFullWidthPunctuation: true,
        rawInput: "",
        preeditDisplay: "",
        secondaryHint: "",
        committedPrefix: "",
        candidates: [],
        selectedIndex: 0,
        pageSize: 9,
        currentPage: 0,
        totalPages: 0,
        activeTaskId: "default",
        taskContextTail: "",
        taskContextLength: 0,
        llmContextLength: 0,
        llmContextPreview: "",
        windowBackgroundTail: "",
        llmStatus: .offline,
        autoRecommendations: []
    )
}

/// Persistent user preferences stored in UserDefaults.
public struct SmartPinyinSettings: Codable, Equatable, Sendable {
    public var scheme: PinyinScheme = .fullPinyin
    public var theme: SogouThemeStyle = .sogouBlue
    public var layout: CandidateLayout = .grid3x3
    public var pageSize: Int = 9
    /// Schema version for one-time default layout migration (`1` = legacy horizontal 5-item bar, `2` = modern 3x3 grid).
    public var layoutVersion: Int = 2
    public var enableLLMPrediction: Bool = true
    public var enableNextInputPrediction: Bool = true
    public var showXiaoheFullPinyinHint: Bool = true
    public var showFloatingStatusBar: Bool = true
    public var showLatencyBadge: Bool = true
    public var isFullWidthPunctuation: Bool = true
    public var maxContextChars: Int = 512
    public var llmSocketPath: String = SmartPinyinPaths.defaultSocketPath

    // Anti-occlusion & translucency controls
    public var candidatePositionMode: CandidatePositionMode = .smartFollowCaret
    public var candidateOpacity: Double = 0.76
    public var useFrostedGlass: Bool = true
    public var compactCandidateBar: Bool = true
    /// Auto-fade & hide idle AI auto-recommendation bar after N seconds (`0` disables auto-hide).
    public var autoHideRecommendSeconds: Double = 4.0

    // Local Accessibility window & chat-area context reading (100% offline, password/secret protected)
    public var enableWindowContextReading: Bool = true
    public var includeChatAreaContext: Bool = true

    // Configurable accept key for AI auto-recommendations (default Left Command `左⌘`; supports Tab / Right ⌘ / Left ⌃ etc.)
    public var recommendAcceptKey: RecommendAcceptKey = .leftCommand
    public var customAcceptKeyCode: UInt16? = nil
    public var customAcceptKeyIsModifier: Bool = false
    public var customAcceptKeyLabel: String = ""

    /// Automatically insert a half-width space at Chinese ↔ English word boundaries (e.g. `使用 Swift 开发`).
    public var autoSpaceBetweenZhAndEn: Bool = true

    public var effectiveAcceptKeyBadge: String {
        if recommendAcceptKey == .custom && !customAcceptKeyLabel.isEmpty {
            return customAcceptKeyLabel
        }
        return recommendAcceptKey.shortBadge
    }

    public var effectiveAcceptKeyCode: UInt16? {
        recommendAcceptKey == .custom ? customAcceptKeyCode : recommendAcceptKey.hardwareKeyCode
    }

    public var effectiveAcceptKeyIsModifier: Bool {
        recommendAcceptKey == .custom ? customAcceptKeyIsModifier : recommendAcceptKey.isModifierKey
    }

    public init() {}

    // Backward-compatible decoder so existing saved UserDefaults seamlessly adopt new defaults
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SmartPinyinSettings()
        self.scheme = try c.decodeIfPresent(PinyinScheme.self, forKey: .scheme) ?? d.scheme
        self.theme = try c.decodeIfPresent(SogouThemeStyle.self, forKey: .theme) ?? d.theme
        let decodedVersion = try c.decodeIfPresent(Int.self, forKey: .layoutVersion) ?? 1
        let hadExplicitLayout = c.contains(.layout)
        let decodedLayout = try c.decodeIfPresent(CandidateLayout.self, forKey: .layout) ?? d.layout
        let decodedPageSize = try c.decodeIfPresent(Int.self, forKey: .pageSize) ?? d.pageSize
        // One-time upgrade for existing macOS UserDefaults saved with the legacy 5-item horizontal default.
        if decodedVersion < 2 && hadExplicitLayout && decodedLayout == .horizontal {
            self.layout = .grid3x3
            self.pageSize = 9
        } else {
            self.layout = decodedLayout
            self.pageSize = decodedPageSize
        }
        self.layoutVersion = max(2, decodedVersion)
        self.enableLLMPrediction = try c.decodeIfPresent(Bool.self, forKey: .enableLLMPrediction) ?? d.enableLLMPrediction
        self.enableNextInputPrediction = try c.decodeIfPresent(Bool.self, forKey: .enableNextInputPrediction) ?? d.enableNextInputPrediction
        self.showXiaoheFullPinyinHint = try c.decodeIfPresent(Bool.self, forKey: .showXiaoheFullPinyinHint) ?? d.showXiaoheFullPinyinHint
        self.showFloatingStatusBar = try c.decodeIfPresent(Bool.self, forKey: .showFloatingStatusBar) ?? d.showFloatingStatusBar
        self.showLatencyBadge = try c.decodeIfPresent(Bool.self, forKey: .showLatencyBadge) ?? d.showLatencyBadge
        self.isFullWidthPunctuation = try c.decodeIfPresent(Bool.self, forKey: .isFullWidthPunctuation) ?? d.isFullWidthPunctuation
        self.maxContextChars = try c.decodeIfPresent(Int.self, forKey: .maxContextChars) ?? d.maxContextChars
        self.llmSocketPath = try c.decodeIfPresent(String.self, forKey: .llmSocketPath) ?? d.llmSocketPath
        self.candidatePositionMode = try c.decodeIfPresent(CandidatePositionMode.self, forKey: .candidatePositionMode) ?? d.candidatePositionMode
        self.candidateOpacity = try c.decodeIfPresent(Double.self, forKey: .candidateOpacity) ?? d.candidateOpacity
        self.useFrostedGlass = try c.decodeIfPresent(Bool.self, forKey: .useFrostedGlass) ?? d.useFrostedGlass
        self.compactCandidateBar = try c.decodeIfPresent(Bool.self, forKey: .compactCandidateBar) ?? d.compactCandidateBar
        self.autoHideRecommendSeconds = try c.decodeIfPresent(Double.self, forKey: .autoHideRecommendSeconds) ?? d.autoHideRecommendSeconds
        self.enableWindowContextReading = try c.decodeIfPresent(Bool.self, forKey: .enableWindowContextReading) ?? d.enableWindowContextReading
        self.includeChatAreaContext = try c.decodeIfPresent(Bool.self, forKey: .includeChatAreaContext) ?? d.includeChatAreaContext
        self.recommendAcceptKey = try c.decodeIfPresent(RecommendAcceptKey.self, forKey: .recommendAcceptKey) ?? d.recommendAcceptKey
        self.customAcceptKeyCode = try c.decodeIfPresent(UInt16.self, forKey: .customAcceptKeyCode) ?? d.customAcceptKeyCode
        self.customAcceptKeyIsModifier = try c.decodeIfPresent(Bool.self, forKey: .customAcceptKeyIsModifier) ?? d.customAcceptKeyIsModifier
        self.customAcceptKeyLabel = try c.decodeIfPresent(String.self, forKey: .customAcceptKeyLabel) ?? d.customAcceptKeyLabel
        self.autoSpaceBetweenZhAndEn = try c.decodeIfPresent(Bool.self, forKey: .autoSpaceBetweenZhAndEn) ?? d.autoSpaceBetweenZhAndEn
    }
}

/// Well-known local paths (all local filesystem, zero network).
public enum SmartPinyinPaths {
    public static let appSupportDir: String = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SmartPinyin", isDirectory: true).path
    }()

    public static let defaultSocketPath: String = "/tmp/smart_pinyin_llm.sock"

    public static let defaultsSuiteName: String = "com.smartpinyin.inputmethod"

    /// Search order for bundled or workspace `lexicon.sqlite`.
    public static func resolveLexiconPath() -> String? {
        var candidates: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["SMART_PINYIN_LEXICON"] {
            candidates.append(envPath)
        }
        if let bundlePath = Bundle.main.path(forResource: "lexicon", ofType: "sqlite") {
            candidates.append(bundlePath)
        }
        let resourceDirect = (Bundle.main.resourcePath ?? "") + "/lexicon.sqlite"
        candidates.append(resourceDirect)
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append(cwd + "/data/lexicon.sqlite")
        // Walk up from executable path to find workspace data/lexicon.sqlite during development/tests
        var url = URL(fileURLWithPath: CommandLine.arguments.first ?? cwd).deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(url.appendingPathComponent("data/lexicon.sqlite").path)
            url.deleteLastPathComponent()
        }
        candidates.append(appSupportDir + "/lexicon.sqlite")
        for path in candidates {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// Persistent user-learned frequency SQLite database (always writable locally).
    public static func userDBPath() -> String {
        try? FileManager.default.createDirectory(atPath: appSupportDir, withIntermediateDirectories: true)
        return appSupportDir + "/user_history.sqlite"
    }

    /// Persistent local typing statistics SQLite database (daily cache <= 365 days + monthly rollup).
    public static func typingStatsDBPath() -> String {
        try? FileManager.default.createDirectory(atPath: appSupportDir, withIntermediateDirectories: true)
        return appSupportDir + "/typing_stats.sqlite"
    }
}
