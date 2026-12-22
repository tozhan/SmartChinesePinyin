import AppKit
import Carbon
import SwiftUI
import SmartPinyinCore

@MainActor
final class PreferencesViewModel: ObservableObject {
    @Published var settings: SmartPinyinSettings
    @Published var snapshot: InputStateSnapshot
    @Published var selectedTab: Int = 0
    @Published var statsRefreshToken: UInt64 = 0
    @Published var userDBStats: LexiconStore.UserDBStats?
    @Published var userWords: [LexiconStore.UserWordRecord] = []
    @Published var accessibilityAuthorized: Bool = WindowContextReader.isAccessibilityAuthorized()

    var onSettingsChanged: ((SmartPinyinSettings) -> Void)?
    var onRefreshLLMStatus: (() -> Void)?
    var onSwitchLLMModel: ((String) -> Void)?
    var onTrimLLMMemory: (() -> Void)?
    var onCompactUserDB: (() -> LexiconStore.UserDBStats)?
    var onListUserWords: ((String) -> [LexiconStore.UserWordRecord])?
    var onDeleteUserWord: ((String, String) -> LexiconStore.UserDBStats)?
    var onPruneOneTimeWords: (() -> (Int, LexiconStore.UserDBStats))?
    var onRefreshAccessibility: (() -> Bool)?
    var onLoadTypingStats: ((TypingStatsGranularity, Int) -> TypingStatsReport)?
    var onClearTypingStats: (() -> Void)?

    init(settings: SmartPinyinSettings, snapshot: InputStateSnapshot) {
        self.settings = settings
        self.snapshot = snapshot
    }

    func update(_ mutate: (inout SmartPinyinSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        settings = copy
        onSettingsChanged?(copy)
    }
}

/// Lightweight native macOS Preferences & Xiaohe Shuangpin Cheat Sheet window
/// hosted directly inside `SmartPinyinIM` (accessible from the menu bar, status bar, or System Settings).
@MainActor
public final class PreferencesWindowController {
    private var window: NSWindow?
    private let viewModel: PreferencesViewModel

    public var onSettingsChanged: ((SmartPinyinSettings) -> Void)? {
        didSet { viewModel.onSettingsChanged = onSettingsChanged }
    }
    public var onRefreshLLMStatus: (() -> Void)? {
        didSet { viewModel.onRefreshLLMStatus = onRefreshLLMStatus }
    }
    public var onSwitchLLMModel: ((String) -> Void)? {
        didSet { viewModel.onSwitchLLMModel = onSwitchLLMModel }
    }
    public var onTrimLLMMemory: (() -> Void)? {
        didSet { viewModel.onTrimLLMMemory = onTrimLLMMemory }
    }
    public var onCompactUserDB: (() -> LexiconStore.UserDBStats)? {
        didSet { viewModel.onCompactUserDB = onCompactUserDB }
    }
    public var onListUserWords: ((String) -> [LexiconStore.UserWordRecord])? {
        didSet { viewModel.onListUserWords = onListUserWords }
    }
    public var onDeleteUserWord: ((String, String) -> LexiconStore.UserDBStats)? {
        didSet { viewModel.onDeleteUserWord = onDeleteUserWord }
    }
    public var onPruneOneTimeWords: (() -> (Int, LexiconStore.UserDBStats))? {
        didSet { viewModel.onPruneOneTimeWords = onPruneOneTimeWords }
    }
    public var onRefreshAccessibility: (() -> Bool)? {
        didSet { viewModel.onRefreshAccessibility = onRefreshAccessibility }
    }
    public var onLoadTypingStats: ((TypingStatsGranularity, Int) -> TypingStatsReport)? {
        didSet { viewModel.onLoadTypingStats = onLoadTypingStats }
    }
    public var onClearTypingStats: (() -> Void)? {
        didSet { viewModel.onClearTypingStats = onClearTypingStats }
    }

    public init(settings: SmartPinyinSettings, snapshot: InputStateSnapshot) {
        self.viewModel = PreferencesViewModel(settings: settings, snapshot: snapshot)
    }

    public var isVisible: Bool {
        window?.isVisible ?? false
    }

    public func sync(
        settings: SmartPinyinSettings,
        snapshot: InputStateSnapshot,
        userDBStats: LexiconStore.UserDBStats? = nil,
        accessibilityAuthorized: Bool? = nil
    ) {
        viewModel.settings = settings
        viewModel.snapshot = snapshot
        if let userDBStats {
            viewModel.userDBStats = userDBStats
        }
        if let accessibilityAuthorized {
            viewModel.accessibilityAuthorized = accessibilityAuthorized
        }
        if isVisible && viewModel.selectedTab == 1 {
            viewModel.statsRefreshToken &+= 1
        }
    }

    public func show(tab: Int? = nil) {
        if let tab {
            viewModel.selectedTab = tab
        }
        // Always bump refresh token so reopening an already-mounted window reloads fresh SQLite stats immediately.
        viewModel.statsRefreshToken &+= 1
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = PreferencesRootView(vm: viewModel)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 615),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "SmartChinesePinyin 偏好设置"
        win.contentViewController = hosting
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

private struct PreferencesRootView: View {
    @ObservedObject var vm: PreferencesViewModel
    @State private var isRecordingAcceptKey: Bool = false
    @State private var keyMonitor: Any? = nil
    @State private var userWordQuery: String = ""
    @State private var userWordBanner: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $vm.selectedTab) {
                Text("偏好与防遮挡设置").tag(0)
                Text("输入统计").tag(1)
                Text("个人词库管理").tag(2)
                Text("小鹤双拼键位图").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            if vm.selectedTab == 0 {
                settingsForm
            } else if vm.selectedTab == 1 {
                TypingStatsView(
                    refreshToken: vm.statsRefreshToken,
                    onLoadReport: { gran, limit in
                        vm.onLoadTypingStats?(gran, limit) ?? .empty
                    },
                    onClearAll: {
                        vm.onClearTypingStats?()
                    }
                )
            } else if vm.selectedTab == 2 {
                userDictionaryView
            } else {
                ScrollView {
                    XiaoheCheatSheetView()
                        .padding(20)
                }
            }
        }
        .frame(width: 740, height: 615)
        .onChange(of: vm.selectedTab) { _, newTab in
            if newTab == 1 {
                vm.statsRefreshToken &+= 1
            } else if newTab == 2 {
                reloadUserWords()
            }
        }
    }

    private func reloadUserWords() {
        vm.userWords = vm.onListUserWords?(userWordQuery) ?? []
    }

    private var userDictionaryView: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                TextField("搜索已学词条或拼音...", text: $userWordQuery)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: userWordQuery) { _, _ in
                        reloadUserWords()
                    }

                Button("刷新") {
                    reloadUserWords()
                }
                .controlSize(.small)

                Button("清理仅用 1 次的词") {
                    if let (removed, stats) = vm.onPruneOneTimeWords?() {
                        vm.userDBStats = stats
                        reloadUserWords()
                        userWordBanner = removed > 0 ? "已清理 \(removed) 条仅用 1 次的词条" : "没有需要清理的仅用 1 次词条"
                    }
                }
                .controlSize(.small)

                Button("压缩数据库") {
                    if let stats = vm.onCompactUserDB?() {
                        vm.userDBStats = stats
                        reloadUserWords()
                        userWordBanner = "个人词库已完成压缩清理"
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)

            HStack {
                Text("提示：打字时在候选栏上「右键点击」任意候选词可直接删除；上屏后 8 秒内退格删除会自动撤回误学。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if let banner = userWordBanner {
                    Text(banner)
                        .font(.caption)
                        .foregroundColor(.accentColor)
                } else if let dbStats = vm.userDBStats {
                    Text("共 \(dbStats.rowCount) 条")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 18)

            Divider()

            if vm.userWords.isEmpty {
                Spacer()
                Text(userWordQuery.isEmpty ? "个人词库暂无记录" : "未找到匹配的个人词条")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List(vm.userWords) { rec in
                    HStack(spacing: 10) {
                        Text(rec.isEnglish ? "EN" : "中")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(rec.isEnglish ? .blue : .orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill((rec.isEnglish ? Color.blue : Color.orange).opacity(0.14)))

                        Text(rec.word)
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 70, alignment: .leading)

                        Text(rec.pinyin.replacingOccurrences(of: "'", with: " "))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)

                        Spacer()

                        Text("用 \(rec.count) 次")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)

                        if rec.rejectCount > 0 {
                            Text("撤回 \(rec.rejectCount)")
                                .font(.caption2.monospaced())
                                .foregroundColor(.orange)
                        }

                        Button(role: .destructive) {
                            if let stats = vm.onDeleteUserWord?(rec.word, rec.pinyin) {
                                vm.userDBStats = stats
                            }
                            reloadUserWords()
                            userWordBanner = "已删除「\(rec.word)」"
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("从个人词库中删除「\(rec.word)」")
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    private var settingsForm: some View {
        Form {
            Section("输入方案") {
                Picker("拼音方案（Ctrl+Shift+S 切换）", selection: Binding(
                    get: { vm.settings.scheme },
                    set: { v in vm.update { $0.scheme = v } }
                )) {
                    ForEach(PinyinScheme.allCases, id: \.self) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                Toggle("小鹤双拼时显示实时全拼提示（如 xn he → xiao'he）", isOn: Binding(
                    get: { vm.settings.showXiaoheFullPinyinHint },
                    set: { v in vm.update { $0.showXiaoheFullPinyinHint = v } }
                ))
                Toggle("中文模式下自动转换中文全角标点（，。？！《》）", isOn: Binding(
                    get: { vm.settings.isFullWidthPunctuation },
                    set: { v in vm.update { $0.isFullWidthPunctuation = v } }
                ))
                Toggle("中英及英文单词间自动插入空格（如「使用 Docker build 镜像」）", isOn: Binding(
                    get: { vm.settings.autoSpaceBetweenZhAndEn },
                    set: { v in vm.update { $0.autoSpaceBetweenZhAndEn = v } }
                ))
            }

            Section("防遮挡与半透明设置") {
                Picker("候选窗定位模式（Ctrl+Shift+P 切换）", selection: Binding(
                    get: { vm.settings.candidatePositionMode },
                    set: { v in vm.update { $0.candidatePositionMode = v } }
                )) {
                    ForEach(CandidatePositionMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                Toggle("开启毛玻璃效果（关闭后为纯色不透明）", isOn: Binding(
                    get: { vm.settings.useFrostedGlass },
                    set: { v in vm.update { $0.useFrostedGlass = v } }
                ))
                if vm.settings.useFrostedGlass {
                    HStack {
                        Text("毛玻璃不透明率：\(Int(round(vm.settings.candidateOpacity * 100)))%")
                            .frame(width: 155, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { min(0.95, max(0.45, vm.settings.candidateOpacity)) },
                                set: { v in vm.update { $0.candidateOpacity = v } }
                            ),
                            in: 0.45...0.95,
                            step: 0.05
                        )
                    }
                }
                Toggle("精简候选框体积", isOn: Binding(
                    get: { vm.settings.compactCandidateBar },
                    set: { v in vm.update { $0.compactCandidateBar = v } }
                ))
                Picker("AI 自动推荐浮窗空闲自动淡出", selection: Binding(
                    get: { vm.settings.autoHideRecommendSeconds },
                    set: { v in vm.update { $0.autoHideRecommendSeconds = v } }
                )) {
                    Text("2.5 秒后自动隐藏").tag(2.5)
                    Text("4 秒后自动隐藏（推荐）").tag(4.0)
                    Text("6 秒后自动隐藏").tag(6.0)
                    Text("不自动隐藏").tag(0.0)
                }
            }

            Section("搜狗风格外观") {
                Picker("皮肤主题", selection: Binding(
                    get: { vm.settings.theme },
                    set: { v in vm.update { $0.theme = v } }
                )) {
                    ForEach(SogouThemeStyle.allCases, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                Picker("候选栏排列", selection: Binding(
                    get: { vm.settings.layout },
                    set: { v in
                        vm.update {
                            $0.layout = v
                            if v == .grid3x3 {
                                $0.pageSize = 9
                            }
                        }
                    }
                )) {
                    ForEach(CandidateLayout.allCases, id: \.self) { l in
                        Text(l.displayName).tag(l)
                    }
                }
                if vm.settings.layout == .grid3x3 {
                    HStack {
                        Text("每页候选词数量")
                        Spacer()
                        Text("9 个（3行 × 3列）")
                            .foregroundColor(.secondary)
                    }
                } else {
                    Stepper("每页候选词数量：\(vm.settings.pageSize) 个", value: Binding(
                        get: { vm.settings.pageSize },
                        set: { v in vm.update { $0.pageSize = v } }
                    ), in: 5...9)
                }
                Toggle("显示可拖拽桌面悬浮状态栏（Ctrl+Shift+H 切换）", isOn: Binding(
                    get: { vm.settings.showFloatingStatusBar },
                    set: { v in vm.update { $0.showFloatingStatusBar = v } }
                ))
            }

            Section("窗口与聊天区上下文阅读（100% 本地离线 · 隐私脱敏）") {
                HStack {
                    Text("macOS 辅助功能权限")
                    Spacer()
                    Circle()
                        .fill(vm.accessibilityAuthorized ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(vm.accessibilityAuthorized ? "已授权（聊天区阅读 + Tab/Enter 防穿透已启用）" : "未授权（Obsidian/Cursor 按 Tab 防缩进与聊天阅读需开启）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !vm.accessibilityAuthorized {
                        Button("前往授权") {
                            WindowContextReader.requestAccessibilityAuthorization()
                        }
                        .controlSize(.mini)
                    }
                    Button("刷新") {
                        vm.accessibilityAuthorized = vm.onRefreshAccessibility?() ?? WindowContextReader.isAccessibilityAuthorized()
                    }
                    .controlSize(.mini)
                }

                Toggle("读取当前窗口与输入框上下文（适配飞书 / 微信 / Cursor / Chrome）", isOn: Binding(
                    get: { vm.settings.enableWindowContextReading },
                    set: { v in vm.update { $0.enableWindowContextReading = v } }
                ))

                if vm.settings.enableWindowContextReading {
                    Toggle("同时读取聊天区最近消息作为对话背景", isOn: Binding(
                        get: { vm.settings.includeChatAreaContext },
                        set: { v in vm.update { $0.includeChatAreaContext = v } }
                    ))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("当前实际送入 LLM 的前文")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        let totalLen = vm.snapshot.llmContextLength
                        let typedLen = vm.snapshot.taskContextLength
                        let bgLen = max(0, totalLen - typedLen)
                        Text("共 \(totalLen) 字（输入框 \(typedLen) 字 · 窗口背景 \(bgLen) 字）")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    ScrollView {
                        Text(vm.snapshot.llmContextPreview.isEmpty
                             ? "（当前为空 — 将光标点入文档或对话即可自动加载前文）"
                             : vm.snapshot.llmContextPreview)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(vm.snapshot.llmContextPreview.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(minHeight: 54, maxHeight: 110)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.75)
                    )
                }

                Text("安全保护：自动跳过密码框、系统安全输入与密码管理器（1Password/钥匙串等）；自动脱敏过滤密码、API Key、Token、验证码、私钥、银行卡与身份证号；所有上下文仅保存在本地内存，绝不落盘、绝不联网。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Section("本地离线 LLM 预测引擎（Apple Silicon MLX）") {
                Toggle("启用本地离线 LLM 上下文重排与拼音约束预测", isOn: Binding(
                    get: { vm.settings.enableLLMPrediction },
                    set: { v in vm.update { $0.enableLLMPrediction = v } }
                ))
                Toggle("启用自动推荐与上屏后 AI 续写", isOn: Binding(
                    get: { vm.settings.enableNextInputPrediction },
                    set: { v in vm.update { $0.enableNextInputPrediction = v } }
                ))
                if vm.settings.enableNextInputPrediction {
                    HStack(spacing: 8) {
                        Picker("采纳推荐快捷键", selection: Binding(
                            get: { vm.settings.recommendAcceptKey },
                            set: { v in
                                stopRecordingAcceptKey()
                                vm.update { $0.recommendAcceptKey = v }
                            }
                        )) {
                            ForEach(RecommendAcceptKey.allCases, id: \.self) { k in
                                if k == .custom && !vm.settings.customAcceptKeyLabel.isEmpty {
                                    Text("自定义按键（\(vm.settings.customAcceptKeyLabel)）").tag(k)
                                } else {
                                    Text(k.displayName).tag(k)
                                }
                            }
                        }

                        Button(isRecordingAcceptKey ? "请按下目标键…" : "按键录制") {
                            if isRecordingAcceptKey {
                                stopRecordingAcceptKey()
                            } else {
                                startRecordingAcceptKey()
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                    Text("提示：选择「左 Command 键（左 ⌘）」「右 Command 键（右 ⌘）」「左 Control 键（左 ⌃）」或「右 Option 键（右 ⌥）」时，单击松开即可采纳 AI 续写，不影响 ⌘C / ⌘V / ⌘点击 等组合操作，且空格键与 Tab 键完全自由使用。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Stepper("当前任务上下文记忆上限：\(vm.settings.maxContextChars) 字", value: Binding(
                    get: { vm.settings.maxContextChars },
                    set: { v in vm.update { $0.maxContextChars = v } }
                ), in: 64...1024, step: 64)
                HStack {
                    Text("本地模型状态")
                    Spacer()
                    if vm.snapshot.llmStatus.isSwitchingModel {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                        Text("正在切换本地模型…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Circle()
                            .fill(vm.snapshot.llmStatus.connected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(vm.snapshot.llmStatus.connected ? "\(vm.snapshot.llmStatus.modelName)（100% 离线）" : "未连接（纯词库模式）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Button("刷新") {
                        vm.onRefreshLLMStatus?()
                    }
                    .controlSize(.mini)
                    .disabled(vm.snapshot.llmStatus.isSwitchingModel)
                }
                let installedModels = vm.snapshot.llmStatus.availableModels
                if vm.snapshot.llmStatus.connected && installedModels.count > 1 {
                    Picker("切换本地模型（即时热切换）", selection: Binding(
                        get: { vm.snapshot.llmStatus.modelName },
                        set: { newModel in
                            if newModel != vm.snapshot.llmStatus.modelName {
                                vm.onSwitchLLMModel?(newModel)
                            }
                        }
                    )) {
                        ForEach(installedModels, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }
                    .disabled(vm.snapshot.llmStatus.isSwitchingModel)
                }
                if let active = vm.snapshot.llmStatus.activeMemMB,
                   let cache = vm.snapshot.llmStatus.cacheMemMB {
                    HStack {
                        Text("MLX 显存 / 缓存占用")
                        Spacer()
                        Text(String(format: "模型 %.0f MB · 缓存 %.0f / %d MB", active, cache, vm.snapshot.llmStatus.cacheLimitMB ?? 64))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        Button("释放缓存") {
                            vm.onTrimLLMMemory?()
                        }
                        .controlSize(.mini)
                    }
                }
                if let dbStats = vm.userDBStats {
                    HStack {
                        Text("个人词库容量（上限 20 MB）")
                        Spacer()
                        let usedKB = Double(dbStats.totalDiskBytes) / 1024.0
                        let sizeStr = usedKB >= 1024.0
                            ? String(format: "%.2f MB", usedKB / 1024.0)
                            : String(format: "%.0f KB", usedKB)
                        Text("\(dbStats.rowCount) / \(dbStats.maxEntries) 词 · \(sizeStr)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        Button("管理词条") {
                            vm.selectedTab = 2
                        }
                        .controlSize(.mini)
                        Button("压缩清理") {
                            if let updated = vm.onCompactUserDB?() {
                                vm.userDBStats = updated
                            }
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            stopRecordingAcceptKey()
        }
    }

    private func startRecordingAcceptKey() {
        stopRecordingAcceptKey()
        isRecordingAcceptKey = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            if event.type == .keyDown && Int(event.keyCode) == kVK_Escape {
                stopRecordingAcceptKey()
                return nil
            }
            if event.type == .flagsChanged {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard !mods.isEmpty else { return event }
                let code = event.keyCode
                if let preset = RecommendAcceptKey.preset(forKeyCode: code) {
                    vm.update { $0.recommendAcceptKey = preset }
                } else {
                    let label = Self.readableKeyLabel(for: event, isModifier: true)
                    vm.update {
                        $0.recommendAcceptKey = .custom
                        $0.customAcceptKeyCode = code
                        $0.customAcceptKeyIsModifier = true
                        $0.customAcceptKeyLabel = label
                    }
                }
                stopRecordingAcceptKey()
                return nil
            }
            if event.type == .keyDown {
                let code = event.keyCode
                if let preset = RecommendAcceptKey.preset(forKeyCode: code) {
                    vm.update { $0.recommendAcceptKey = preset }
                } else {
                    let label = Self.readableKeyLabel(for: event, isModifier: false)
                    vm.update {
                        $0.recommendAcceptKey = .custom
                        $0.customAcceptKeyCode = code
                        $0.customAcceptKeyIsModifier = false
                        $0.customAcceptKeyLabel = label
                    }
                }
                stopRecordingAcceptKey()
                return nil
            }
            return event
        }
    }

    private func stopRecordingAcceptKey() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        isRecordingAcceptKey = false
    }

    private static func readableKeyLabel(for event: NSEvent, isModifier: Bool) -> String {
        switch Int(event.keyCode) {
        case kVK_RightCommand: return "右⌘"
        case kVK_Command: return "左⌘"
        case kVK_RightOption: return "右⌥"
        case kVK_Option: return "左⌥"
        case kVK_RightShift: return "右⇧"
        case kVK_Shift: return "左⇧"
        case kVK_Control: return "左⌃"
        case kVK_RightControl: return "右⌃"
        case kVK_Tab: return "Tab"
        case kVK_Return: return "↵"
        case kVK_RightArrow: return "→"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        default:
            if !isModifier, let chars = event.charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines), !chars.isEmpty {
                return chars.uppercased()
            }
            return "Key(\(event.keyCode))"
        }
    }
}
