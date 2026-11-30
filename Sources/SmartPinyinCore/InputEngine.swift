import Foundation

/// High-level action produced by `InputEngine` in response to a keyboard event.
public enum KeyAction: Equatable, Sendable {
    /// Key was not handled by the IME; host app should process it normally.
    case passThrough
    /// Key was consumed internally by the IME (e.g. updated composition or candidate selection).
    case handled
    /// IME wants to commit `text` to the host application.
    case commit(String)
}

/// Abstract keyboard events (decoupled from NSEvent so `SmartPinyinCore` is cleanly testable).
public enum IMEKeyEvent: Equatable, Sendable {
    case character(String)
    case space
    case enter
    case escape
    case backspace
    case tab
    case arrowLeft
    case arrowRight
    case arrowUp
    case arrowDown
    case shiftTap
    /// Triggered when the user presses their configured auto-recommendation accept key (e.g. Right ⌘, Right ⌥, custom key).
    case acceptRecommend
}

/// Unified stateful IME controller coordinating:
/// - Full Pinyin (`FullPinyinParser`) & Xiaohe Shuangpin (`XiaoheDecoder`)
/// - Instant local SQLite lexicon + Viterbi sentence builder (`LexiconStore`)
/// - Per-task retained context memory (`TaskContextStore`)
/// - Asynchronous offline local MLX LLM prediction & next-input continuation (`LLMClient`)
public final class InputEngine: @unchecked Sendable {
    public let lexicon: LexiconStore
    public let contextStore: TaskContextStore
    public let llmClient: LLMClient

    public var settings: SmartPinyinSettings {
        didSet {
            contextStore.maxContextChars = settings.maxContextChars
            llmClient.socketPath = settings.llmSocketPath
            if persistSettings {
                saveSettings()
            }
            if !rawInput.isEmpty {
                recomputeBaseCandidates()
            } else if !settings.enableLLMPrediction || !settings.enableNextInputPrediction {
                hideNextPredictions()
            } else {
                emitState()
            }
        }
    }

    /// Invoked whenever UI state changes (always dispatched on caller/MainActor via callback wrapper).
    public var onStateChanged: ((InputStateSnapshot) -> Void)?

    // MARK: - Internal Composition State
    private let persistSettings: Bool
    private var isChineseMode: Bool = true
    /// When the user explicitly presses `Esc` or clicks `×`, remember the exact task context so
    /// focus changes, mouse clicks, or in-flight LLM responses never re-pop the panel until new input occurs.
    private var dismissedContextForAutoRec: String? = nil
    private var rawInput: String = ""
    private var committedPrefix: String = ""
    private var committedPinyinPrefix: [String] = []
    private var committedRawHistory: [(text: String, rawChunk: String, pinyin: String)] = []
    private var baseCandidates: [Candidate] = []
    private var mergedCandidates: [Candidate] = []
    private var nextPredictions: [Candidate] = []
    private var selectedIndex: Int = 0
    private var panelMode: PanelMode = .hidden
    private var currentSegmentations: [PinyinSegmentation] = []
    private var secondaryHint: String = ""
    private var preeditDisplay: String = ""
    private var isEnglishForced: Bool = false
    private var preferEnglishInCurrentInput: Bool = false
    /// True when the active input field is a password / secure field — disables all context retention & LLM calls!
    public private(set) var isInSecureField: Bool = false

    private var llmStatus: LLMStatus = .offline
    private var predictionGeneration: UInt64 = 0
    private var pendingLLMTask: Task<Void, Never>?
    private var doubleQuoteOpen: Bool = true
    private var singleQuoteOpen: Bool = true
    /// Tracks ONLY the verified contiguous text immediately preceding the caret on the CURRENT line
    /// (decoupled from multi-line `TaskContextStore` so line-start English input NEVER gets a stray leading space!).
    private var immediateAutoSpaceTail: String = ""

    public init(
        lexicon: LexiconStore = LexiconStore(),
        contextStore: TaskContextStore = TaskContextStore(),
        llmClient: LLMClient = LLMClient(),
        settings: SmartPinyinSettings? = nil,
        persistSettings: Bool = true
    ) {
        self.lexicon = lexicon
        self.contextStore = contextStore
        self.llmClient = llmClient
        self.persistSettings = persistSettings
        self.settings = settings ?? Self.loadSettings()
        self.contextStore.maxContextChars = self.settings.maxContextChars
        self.llmClient.socketPath = self.settings.llmSocketPath
    }

    // MARK: - Public Controls

    public var isComposing: Bool {
        !rawInput.isEmpty || !committedPrefix.isEmpty
    }

    public var currentSnapshot: InputStateSnapshot {
        let activeList: [Candidate]
        switch panelMode {
        case .hidden:
            activeList = []
        case .composing:
            activeList = mergedCandidates
        case .nextPredict:
            activeList = nextPredictions
        }
        let pageSize = max(1, min(9, settings.pageSize))
        let totalPages = activeList.isEmpty ? 0 : ((activeList.count - 1) / pageSize + 1)
        let safeIndex = activeList.isEmpty ? 0 : min(selectedIndex, activeList.count - 1)
        let currentPage = activeList.isEmpty ? 0 : (safeIndex / pageSize)

        return InputStateSnapshot(
            mode: panelMode,
            scheme: settings.scheme,
            isChineseMode: isChineseMode,
            isFullWidthPunctuation: settings.isFullWidthPunctuation,
            rawInput: rawInput,
            preeditDisplay: preeditDisplay,
            secondaryHint: secondaryHint,
            committedPrefix: committedPrefix,
            candidates: activeList,
            selectedIndex: safeIndex,
            pageSize: pageSize,
            currentPage: currentPage,
            totalPages: totalPages,
            activeTaskId: contextStore.currentTaskId,
            taskContextTail: contextStore.currentContextTail(),
            taskContextLength: contextStore.currentContextText().count,
            windowBackgroundTail: contextStore.currentWindowBackgroundTail(),
            llmStatus: llmStatus,
            autoRecommendations: nextPredictions
        )
    }

    public func refreshLLMStatus() {
        Task { [weak self] in
            guard let self else { return }
            if let pong = await self.llmClient.ping() {
                await MainActor.run {
                    self.llmStatus.connected = pong.ok
                    self.llmStatus.modelName = pong.modelName
                    self.llmStatus.activeMemMB = pong.activeMemMB
                    self.llmStatus.cacheMemMB = pong.cacheMemMB
                    self.llmStatus.cacheLimitMB = pong.cacheLimitMB
                    self.llmStatus.errorMessage = nil
                    self.emitState()
                }
            } else {
                await MainActor.run {
                    self.llmStatus.connected = false
                    self.llmStatus.modelName = "本地词库模式（LLM未启动）"
                    self.llmStatus.activeMemMB = nil
                    self.llmStatus.cacheMemMB = nil
                    self.emitState()
                }
            }
        }
    }

    public func trimLLMMemory() {
        Task { [weak self] in
            guard let self else { return }
            if let res = await self.llmClient.trimMemory(evictAll: true), res.ok {
                await MainActor.run {
                    self.llmStatus.activeMemMB = res.activeMemMB
                    self.llmStatus.cacheMemMB = res.cacheMemMB
                    self.emitState()
                }
            }
        }
    }

    public func setScheme(_ scheme: PinyinScheme) {
        guard settings.scheme != scheme else { return }
        settings.scheme = scheme
    }

    public func toggleScheme() {
        setScheme(settings.scheme == .fullPinyin ? .xiaohe : .fullPinyin)
    }

    public func toggleChineseMode() {
        isChineseMode.toggle()
        if !isChineseMode {
            cancelComposition()
        } else {
            emitState()
        }
    }

    public func setChineseMode(_ enabled: Bool) {
        guard isChineseMode != enabled else { return }
        isChineseMode = enabled
        if !enabled { cancelComposition() } else { emitState() }
    }

    public func togglePunctuationMode() {
        settings.isFullWidthPunctuation.toggle()
    }

    public func activateTask(id: String, title: String? = nil, initialContext: String? = nil) {
        let isSameTask = (contextStore.currentTaskId == id)
        cancelComposition()
        isInSecureField = WindowContextReader.isSystemSecureInputActive()
            || SensitiveTextRedactor.isBlockedApplication(bundleId: id)
        contextStore.activateTask(id: id, title: title)
        if isInSecureField {
            contextStore.clearWindowBackground()
            emitState()
            return
        }
        if let initialContext {
            contextStore.syncSurroundingPrefix(initialContext)
            updateImmediateAutoSpaceTail(from: initialContext)
        } else {
            resetImmediateAutoSpaceBoundary()
        }
        let text = contextStore.combinedLLMContext()
        if !isSameTask {
            dismissedContextForAutoRec = nil
        }
        // Silently warm KV cache in the background without ever popping up the UI on focus/cursor placement!
        if !text.isEmpty && settings.enableLLMPrediction {
            llmClient.warmContext(taskId: id, context: text)
        }
        emitState()
    }

    /// Apply asynchronously read macOS Accessibility window/chat context (always silent, never pops up UI).
    /// Immediately locks down context & LLM if the focused element is a password/secure field.
    public func applyWindowContext(_ snap: WindowContextSnapshot, hasIMKitSurroundingText: Bool = false) {
        guard snap.bundleId == contextStore.currentTaskId else { return }

        if snap.isSecureInput {
            isInSecureField = true
            pendingLLMTask?.cancel()
            llmClient.cancelQueuedPredictions()
            contextStore.clearWindowBackground()
            hideNextPredictions()
            return
        }

        isInSecureField = false

        if settings.includeChatAreaContext {
            contextStore.setWindowBackground(
                snap.chatBackgroundContext,
                windowTitle: snap.windowTitle,
                resetTypedIfTitleChanged: (snap.focusedInputPrefix == nil && !hasIMKitSurroundingText)
            )
        } else {
            contextStore.clearWindowBackground()
        }

        // Use AX focused input prefix as fallback when host app (e.g. Electron/Chrome/Lark) didn't provide IMKit text
        if !hasIMKitSurroundingText, !isComposing, let axPrefix = snap.focusedInputPrefix {
            contextStore.syncSurroundingPrefix(axPrefix)
            updateImmediateAutoSpaceTail(from: axPrefix)
        }

        let combined = contextStore.combinedLLMContext()
        if !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.enableLLMPrediction {
            llmClient.warmContext(taskId: snap.bundleId, context: combined)
        }
        emitState()
    }

    public func setSecureFieldActive(_ active: Bool) {
        if active && !isInSecureField {
            isInSecureField = true
            pendingLLMTask?.cancel()
            llmClient.cancelQueuedPredictions()
            contextStore.clearWindowBackground()
            hideNextPredictions()
        } else if !active && isInSecureField {
            isInSecureField = false
        }
    }

    /// Synchronize surrounding text before the caret silently (never pops up the recommendation dialog
    /// on mouse clicks or cursor movements — recommendations only appear while actively typing).
    public func syncSurroundingPrefix(_ text: String, triggerAutoRecommend: Bool = false) {
        let oldText = contextStore.currentContextText()
        contextStore.syncSurroundingPrefix(text)
        updateImmediateAutoSpaceTail(from: text)
        let newText = contextStore.currentContextText()
        if newText != oldText && newText != dismissedContextForAutoRec {
            dismissedContextForAutoRec = nil
        }
        if triggerAutoRecommend && !isComposing && isChineseMode && settings.enableLLMPrediction && settings.enableNextInputPrediction {
            if !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if dismissedContextForAutoRec != newText && (newText != oldText || nextPredictions.isEmpty) {
                    requestAutoRecommendation(debounceMs: 140)
                }
            } else {
                hideNextPredictions()
            }
        } else {
            emitState()
        }
    }

    /// Explicitly request context-aware automatic recommendations for the current task's retained text.
    public func requestAutoRecommendation(debounceMs: UInt64 = 0, force: Bool = false) {
        guard !isComposing, isChineseMode, settings.enableLLMPrediction, settings.enableNextInputPrediction else {
            return
        }
        if force {
            dismissedContextForAutoRec = nil
        }
        scheduleLLMNextPrediction(debounceMs: debounceMs, force: force)
    }

    /// Called by the UI panel when an idle `.nextPredict` strip automatically fades out,
    /// ensuring number keys / accept key never commit an invisible recommendation!
    public func markPanelAutoHidden() {
        guard panelMode == .nextPredict else { return }
        dismissedContextForAutoRec = contextStore.currentContextText()
        hideNextPredictions()
    }

    /// Explicitly dismiss the candidate/recommendation panel (e.g., pressing Esc, clicking `×`,
    /// or moving the cursor away from its original position) and suppress automatic re-popup
    /// until the context actually changes.
    public func dismissPanel() {
        dismissedContextForAutoRec = contextStore.currentContextText()
        cancelComposition()
    }

    /// Commit the current composing candidate when the host application forces composition to end
    /// (e.g., clicking away or focus transfer via `commitComposition`), WITHOUT triggering an idle
    /// AI recommendation popup at the old cursor position.
    public func commitCurrentCompositionWithoutNextPredict() -> KeyAction {
        guard panelMode == .composing else {
            dismissPanel()
            return .passThrough
        }
        let rawWord = currentTopCommitText()
        let spacedWord = applyAutoSpacingIfNeeded(rawWord)
        let finalPinyin: String?
        if let top = mergedCandidates.first, !top.pinyin.isEmpty {
            finalPinyin = (committedPinyinPrefix + [top.pinyin]).joined(separator: "'")
        } else {
            finalPinyin = nil
        }
        finalizeCommit(
            text: spacedWord,
            pinyin: finalPinyin,
            triggerNextPrediction: false,
            rawWordForHistory: rawWord
        )
        dismissedContextForAutoRec = contextStore.currentContextText()
        return .commit(spacedWord)
    }

    /// Accept one of the current auto-recommendations by index (for UI pill clicks or shortcuts).
    public func acceptAutoRecommendation(at index: Int) -> KeyAction {
        guard index >= 0 && index < nextPredictions.count else { return .handled }
        let picked = nextPredictions[index]
        finalizeCommit(text: picked.text, pinyin: picked.pinyin.isEmpty ? nil : picked.pinyin)
        return .commit(picked.text)
    }

    public func clearCurrentTaskContext() {
        let taskId = contextStore.currentTaskId
        contextStore.clearActiveTask()
        resetImmediateAutoSpaceBoundary()
        llmClient.clearContext(taskId: taskId)
        if panelMode == .nextPredict {
            hideNextPredictions()
        } else {
            emitState()
        }
    }

    public func cancelComposition() {
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        predictionGeneration &+= 1
        rawInput = ""
        committedPrefix = ""
        committedPinyinPrefix = []
        committedRawHistory = []
        baseCandidates = []
        mergedCandidates = []
        nextPredictions = []
        currentSegmentations = []
        preeditDisplay = ""
        secondaryHint = ""
        isEnglishForced = false
        preferEnglishInCurrentInput = false
        selectedIndex = 0
        panelMode = .hidden
        llmStatus.isPredicting = false
        emitState()
    }

    /// Select a candidate by its 0-based index within the currently visible page (for mouse clicks or number keys).
    public func selectCandidateOnCurrentPage(pageOffset: Int) -> KeyAction {
        let snap = currentSnapshot
        let globalIdx = snap.currentPage * snap.pageSize + pageOffset
        guard globalIdx >= 0 && globalIdx < snap.candidates.count else {
            return .handled
        }
        return commitCandidate(at: globalIdx)
    }

    public func nextPage() {
        let snap = currentSnapshot
        guard snap.totalPages > 1 else { return }
        let nextPg = min(snap.totalPages - 1, snap.currentPage + 1)
        selectedIndex = nextPg * snap.pageSize
        emitState()
    }

    public func previousPage() {
        let snap = currentSnapshot
        guard snap.totalPages > 1 else { return }
        let prevPg = max(0, snap.currentPage - 1)
        selectedIndex = prevPg * snap.pageSize
        emitState()
    }

    // MARK: - Core Keyboard Event Handling

    public func handle(_ event: IMEKeyEvent) -> KeyAction {
        if case .shiftTap = event {
            if isComposing {
                let raw = committedPrefix + rawInput
                cancelComposition()
                contextStore.appendCommitted(raw)
                appendImmediateAutoSpaceTail(raw)
                return .commit(raw)
            }
            toggleChineseMode()
            return .handled
        }

        guard isChineseMode else {
            // In English mode, still track plain text edits for task context — UNLESS in a password/secure field!
            guard !isInSecureField && !WindowContextReader.isSystemSecureInputActive() else {
                return .passThrough
            }
            switch event {
            case .character(let ch):
                // If user just switched from Chinese to English and types an English letter right after CJK
                // on the SAME line, automatically insert a clean half-width space (e.g. "使用" + Shift + "Swift" -> "使用 Swift")!
                if settings.autoSpaceBetweenZhAndEn, shouldInsertAutoSpace(before: ch, betweenEnglishWords: false) {
                    let spaced = " " + ch
                    contextStore.appendCommitted(spaced)
                    appendImmediateAutoSpaceTail(spaced)
                    emitState()
                    return .commit(spaced)
                }
                contextStore.appendCommitted(ch)
                appendImmediateAutoSpaceTail(ch)
                emitState()
            case .space:
                contextStore.appendCommitted(" ")
                appendImmediateAutoSpaceTail(" ")
                emitState()
            case .enter:
                contextStore.appendCommitted("\n")
                resetImmediateAutoSpaceBoundary()
                emitState()
            case .backspace:
                contextStore.handleBackspace()
                if !immediateAutoSpaceTail.isEmpty { immediateAutoSpaceTail.removeLast() }
                emitState()
            case .arrowLeft, .arrowRight, .arrowUp, .arrowDown, .tab:
                resetImmediateAutoSpaceBoundary()
            default:
                break
            }
            return .passThrough
        }

        switch event {
        case .character(let str):
            return handleCharacter(str)
        case .space:
            return handleSpace()
        case .enter:
            return handleEnter()
        case .escape:
            let wasVisibleOrBusy = (panelMode != .hidden) || isComposing || llmStatus.isPredicting || !nextPredictions.isEmpty
            dismissPanel()
            return wasVisibleOrBusy ? .handled : .passThrough
        case .backspace:
            return handleBackspace()
        case .tab:
            return handleTab()
        case .arrowLeft:
            return handleArrowLeft()
        case .arrowRight:
            return handleArrowRight()
        case .arrowUp:
            if panelMode == .composing {
                previousPage()
                return .handled
            }
            resetImmediateAutoSpaceBoundary()
            if panelMode == .nextPredict {
                dismissPanel()
            }
            return .passThrough
        case .arrowDown:
            if panelMode == .composing {
                nextPage()
                return .handled
            }
            resetImmediateAutoSpaceBoundary()
            if panelMode == .nextPredict {
                dismissPanel()
            }
            return .passThrough
        case .shiftTap:
            return .handled
        case .acceptRecommend:
            if panelMode == .nextPredict && !nextPredictions.isEmpty {
                return commitCandidate(at: selectedIndex)
            }
            return .passThrough
        }
    }

    private func handleCharacter(_ str: String) -> KeyAction {
        guard str.count == 1, let ch = str.first else {
            return .passThrough
        }

        // 1. Lowercase ASCII letters `a-z`: enter or continue Pinyin / Shuangpin / mixed English composition
        if ch >= "a" && ch <= "z" {
            dismissedContextForAutoRec = nil
            if panelMode == .nextPredict {
                nextPredictions = []
            }
            rawInput.append(ch)
            recomputeAndScheduleLLM()
            return .handled
        }

        // 1b. Uppercase ASCII letters `A-Z`: enter English word composition (e.g. Cache, Swift, GitHub, API, macOS)
        if ch >= "A" && ch <= "Z" {
            dismissedContextForAutoRec = nil
            if panelMode == .nextPredict {
                nextPredictions = []
            }
            if rawInput.isEmpty || isEnglishForced {
                isEnglishForced = true
                rawInput.append(ch)
                recomputeAndScheduleLLM()
                return .handled
            }
            // Support CamelCase started with lowercase (e.g. `mac` + `O` -> `macOS`, `i` + `P` -> `iPhone`)
            let candidatePrefix = rawInput + String(ch)
            let ctxText = contextStore.currentContextText()
            if lexicon.hasEnglishPrefix(candidatePrefix) ||
                !LexiconStore.extractContextEnglishWords(from: ctxText, prefix: candidatePrefix, limit: 1).isEmpty {
                isEnglishForced = true
                rawInput.append(ch)
                recomputeAndScheduleLLM()
                return .handled
            }
            // Otherwise commit current Chinese composition and start fresh English composition?
            // Commit Chinese + uppercase letter cleanly to match standard IME expectations.
            let prefixText = currentTopCommitText()
            let fullCommit = prefixText + str
            finalizeCommit(text: fullCommit, pinyin: nil)
            return .commit(fullCommit)
        }

        // 1c. Underscore `_` or hyphen `-` inside active English identifier composition (e.g. `lldb-rpc-server`, `use_cache`)
        if !rawInput.isEmpty && (ch == "_" || (ch == "-" && (isEnglishForced || preferEnglishInCurrentInput || rawInput.contains("-") || rawInput.contains("_")))) {
            isEnglishForced = true
            rawInput.append(ch)
            recomputeAndScheduleLLM()
            return .handled
        }

        // 2. Apostrophe `'` during composition acts as explicit syllable separator (Full Pinyin)
        if ch == "'" && !rawInput.isEmpty && settings.scheme == .fullPinyin {
            if rawInput.last != "'" {
                rawInput.append("'")
                recomputeAndScheduleLLM()
            }
            return .handled
        }

        // 3. Number keys 1-9 select candidates on the current page (both composing & next-predict)
        if ch >= "1" && ch <= "9", panelMode != .hidden {
            let offset = Int(String(ch))! - 1
            if offset < settings.pageSize {
                let snap = currentSnapshot
                let targetIdx = snap.currentPage * snap.pageSize + offset
                if targetIdx < snap.candidates.count {
                    return commitCandidate(at: targetIdx)
                }
            }
        }

        // 4. Page navigation shortcuts while composing (`-` / `=` and `,` / `.` like Sogou!)
        if panelMode == .composing {
            if ch == "-" || ch == "[" {
                previousPage()
                return .handled
            }
            if ch == "=" || ch == "]" {
                nextPage()
                return .handled
            }
            // Note: `,` and `.` commit + punctuate if on page 0? No, classic Sogou uses `-`/`=` always,
            // and `,`/`.` for punctuation unless user turns on comma/period paging. Keep `,`/`.` as smart punctuation!
        }

        // 5. Chinese Punctuation (commits top candidate + punctuation if composing; always hides candidate bar without continuing recommendations!)
        if ch == ";" && panelMode == .nextPredict && !nextPredictions.isEmpty && settings.recommendAcceptKey == .semicolon {
            return commitCandidate(at: selectedIndex)
        }
        if settings.isFullWidthPunctuation, let mapped = mapChinesePunctuation(ch) {
            if panelMode == .composing {
                let prefixText = applyAutoSpacingIfNeeded(currentTopCommitText())
                let fullCommit = prefixText + mapped
                finalizeCommit(text: fullCommit, pinyin: nil, triggerNextPrediction: false)
                return .commit(fullCommit)
            } else {
                cancelPendingAndHidePredictions()
                appendImmediateAutoSpaceTail(mapped)
                if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
                    contextStore.appendCommitted(mapped)
                    dismissedContextForAutoRec = contextStore.currentContextText()
                }
                emitState()
                return .commit(mapped)
            }
        }

        // 6. Other punctuation / symbols / digits / special characters: commit composition (if any) and hide without recommending!
        if panelMode == .composing {
            let prefixText = applyAutoSpacingIfNeeded(currentTopCommitText())
            let fullCommit = prefixText + str
            finalizeCommit(text: fullCommit, pinyin: nil, triggerNextPrediction: false)
            return .commit(fullCommit)
        }

        cancelPendingAndHidePredictions()
        appendImmediateAutoSpaceTail(str)
        if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
            contextStore.appendCommitted(str)
            dismissedContextForAutoRec = contextStore.currentContextText()
        }
        emitState()
        return .passThrough
    }

    private func handleSpace() -> KeyAction {
        if panelMode == .composing {
            return commitCandidate(at: selectedIndex)
        }
        cancelPendingAndHidePredictions()
        appendImmediateAutoSpaceTail(" ")
        if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
            contextStore.appendCommitted(" ")
            dismissedContextForAutoRec = contextStore.currentContextText()
        }
        emitState()
        return .passThrough
    }

    private func handleEnter() -> KeyAction {
        if panelMode == .composing {
            // Sogou classic behavior: Enter commits the raw English/ASCII input directly
            let raw = committedPrefix + rawInput
            let spaced = applyAutoSpacingIfNeeded(raw)
            finalizeCommit(text: spaced, pinyin: nil, triggerNextPrediction: false, rawWordForHistory: raw)
            return .commit(spaced)
        }
        if panelMode == .nextPredict && !nextPredictions.isEmpty && settings.recommendAcceptKey == .enter {
            return commitCandidate(at: selectedIndex)
        }
        cancelPendingAndHidePredictions()
        resetImmediateAutoSpaceBoundary()
        if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
            contextStore.appendCommitted("\n")
            dismissedContextForAutoRec = contextStore.currentContextText()
        }
        emitState()
        return .passThrough
    }

    /// Immediately cancels any in-flight LLM recommendation task and hides the candidate bar.
    private func cancelPendingAndHidePredictions() {
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        predictionGeneration &+= 1
        nextPredictions = []
        panelMode = .hidden
        selectedIndex = 0
        llmStatus.isPredicting = false
    }

    private func handleBackspace() -> KeyAction {
        if panelMode == .composing {
            if !rawInput.isEmpty {
                rawInput.removeLast()
                isEnglishForced = rawInput.contains(where: { $0.isUppercase || $0 == "_" || $0 == "-" })
                if rawInput.isEmpty && !committedRawHistory.isEmpty {
                    // Undo last partial selection!
                    let prev = committedRawHistory.removeLast()
                    rawInput = prev.rawChunk
                    committedPrefix.removeLast(prev.text.count)
                    if !committedPinyinPrefix.isEmpty { committedPinyinPrefix.removeLast() }
                }
                if rawInput.isEmpty && committedPrefix.isEmpty {
                    cancelComposition()
                } else {
                    recomputeAndScheduleLLM()
                }
            } else if !committedRawHistory.isEmpty {
                let prev = committedRawHistory.removeLast()
                rawInput = prev.rawChunk
                committedPrefix.removeLast(prev.text.count)
                if !committedPinyinPrefix.isEmpty { committedPinyinPrefix.removeLast() }
                recomputeAndScheduleLLM()
            } else {
                cancelComposition()
            }
            return .handled
        }

        if panelMode == .nextPredict {
            hideNextPredictions()
        }
        contextStore.handleBackspace()
        if !immediateAutoSpaceTail.isEmpty { immediateAutoSpaceTail.removeLast() }
        emitState()
        return .passThrough
    }

    private func handleTab() -> KeyAction {
        if panelMode == .nextPredict && !nextPredictions.isEmpty {
            if settings.recommendAcceptKey == .tab {
                return commitCandidate(at: selectedIndex)
            }
            // When the user customized a different accept key (e.g. Right Command), free up Tab completely
            // for code indentation / IDE autocomplete by dismissing recommendations and passing Tab through!
            cancelPendingAndHidePredictions()
            resetImmediateAutoSpaceBoundary()
            emitState()
            return .passThrough
        }
        if panelMode == .composing && !mergedCandidates.isEmpty {
            selectedIndex = (selectedIndex + 1) % mergedCandidates.count
            emitState()
            return .handled
        }
        resetImmediateAutoSpaceBoundary()
        return .passThrough
    }

    private func handleArrowLeft() -> KeyAction {
        if panelMode == .composing {
            if selectedIndex > 0 {
                selectedIndex -= 1
                emitState()
            }
            return .handled
        }
        resetImmediateAutoSpaceBoundary()
        if panelMode == .nextPredict {
            // Cursor is leaving its original position — dismiss recommendation bar and let host move caret!
            dismissPanel()
        }
        return .passThrough
    }

    private func handleArrowRight() -> KeyAction {
        if panelMode == .nextPredict && !nextPredictions.isEmpty {
            if settings.recommendAcceptKey == .rightArrow {
                return commitCandidate(at: selectedIndex)
            }
            // Cursor is leaving its original position — dismiss recommendation bar and let host move caret!
            resetImmediateAutoSpaceBoundary()
            dismissPanel()
            return .passThrough
        }
        guard panelMode == .composing, !mergedCandidates.isEmpty else {
            resetImmediateAutoSpaceBoundary()
            return .passThrough
        }
        if selectedIndex + 1 < mergedCandidates.count {
            selectedIndex += 1
            emitState()
        }
        return .handled
    }

    // MARK: - Candidate Computation (Layer 1: Instant Local Engine)

    /// Recomputes Layer 1 candidates and schedules Layer 2 LLM refinement while emitting
    /// only ONE state update per keystroke (eliminates double SwiftUI layout & XPC overhead!).
    private func recomputeAndScheduleLLM() {
        recomputeBaseCandidates(emit: false)
        if panelMode == .composing {
            scheduleLLMPinyinPrediction(emitStatus: false)
            emitState()
        }
    }

    private func recomputeBaseCandidates(emit: Bool = true) {
        guard !rawInput.isEmpty else {
            cancelComposition()
            return
        }

        selectedIndex = 0
        panelMode = .composing

        let contextText = isInSecureField ? "" : contextStore.combinedLLMContext(extraSuffix: committedPrefix)
        let englishCandidates = buildEnglishBaseCandidates(for: rawInput, context: contextText)

        // Branch 1: Explicit English composition (started with Uppercase A-Z, CamelCase, or identifier with `-`/`_`)
        if isEnglishForced {
            currentSegmentations = []
            preferEnglishInCurrentInput = true
            preeditDisplay = committedPrefix.isEmpty ? rawInput : (committedPrefix + " " + rawInput)
            secondaryHint = "英文"
            baseCandidates = englishCandidates.isEmpty
                ? [Candidate(text: rawInput, pinyin: rawInput.lowercased(), consumedInputLength: rawInput.count, consumedSyllables: 1, score: 8.0, source: .english, annotation: "EN")]
                : englishCandidates
            mergedCandidates = baseCandidates
            if emit { emitState() }
            return
        }

        // Branch 2: Standard lowercase input -> compute Chinese (Full Pinyin / Xiaohe) + blend English seamlessly
        var zhCandidates: [Candidate] = []
        var isCleanChinese = false

        switch settings.scheme {
        case .fullPinyin:
            let segs = FullPinyinParser.segment(rawInput, maxPaths: 4)
            currentSegmentations = segs
            let bestDisplay = segs.first?.displayString ?? rawInput
            preeditDisplay = committedPrefix.isEmpty ? bestDisplay : (committedPrefix + " " + bestDisplay)
            secondaryHint = ""

            zhCandidates = lexicon.generateCandidates(
                segmentations: segs,
                rawInputLength: rawInput.count,
                maxCandidates: 240
            )
            if let primary = segs.first {
                let allNonLastComplete = primary.spans.dropLast().allSatisfy(\.isComplete)
                let hasRealFullMatch = zhCandidates.contains { $0.consumedInputLength == rawInput.count && $0.source != .rawInput }
                isCleanChinese = (primary.isAllComplete && hasRealFullMatch) ||
                    (allNonLastComplete && hasRealFullMatch && rawInput.count <= 4)
            }

        case .xiaohe:
            let decoded = XiaoheDecoder.decode(rawInput)
            let spans = decoded.tokens.map { tok in
                PinyinSpan(
                    syllable: tok.pinyin,
                    isComplete: tok.isComplete,
                    start: tok.offset,
                    length: tok.length
                )
            }
            let primarySeg = PinyinSegmentation(spans: spans, cost: 0)
            currentSegmentations = [primarySeg]

            let codeDisplay = decoded.formattedRawCode
            preeditDisplay = committedPrefix.isEmpty ? codeDisplay : (committedPrefix + " " + codeDisplay)
            secondaryHint = settings.showXiaoheFullPinyinHint ? decoded.decodedFullPinyinHint : ""

            zhCandidates = lexicon.generateCandidates(
                segmentations: [primarySeg],
                rawInputLength: rawInput.count,
                maxCandidates: 240
            )
            let allNonLastValid = decoded.tokens.dropLast().allSatisfy(\.isComplete)
            let validPairStructure = allNonLastValid && (rawInput.count % 2 == 1 || (decoded.tokens.last?.isComplete ?? false))
            let hasRealFullMatch = zhCandidates.contains { $0.consumedInputLength == rawInput.count && $0.source != .rawInput }
            isCleanChinese = validPairStructure && (hasRealFullMatch || rawInput.count <= 2)
        }

        let isAllCompleteChinese = currentSegmentations.first?.isAllComplete ?? false
        let lowRaw = rawInput.lowercased()
        let hasExactContextEnglish = englishCandidates.contains {
            $0.annotation == "任务词" && $0.text.lowercased() == lowRaw
        }
        let hasLongIdentifierContextHit = rawInput.count >= 3 && englishCandidates.contains {
            $0.annotation == "任务词" && ($0.text.contains("-") || $0.text.contains("_") || $0.text.count >= 6)
        }
        let topChineseCandidate = zhCandidates.first
        let topChineseIsFrequent = (topChineseCandidate?.source == .userHistory) || ((topChineseCandidate?.score ?? 0) >= 11.0)
        let hasExactEnglishWord = englishCandidates.contains { $0.text.lowercased() == lowRaw && $0.source != .rawInput }

        // Never let a short/partial English task word (`DES` on `de`, `Data` on `da`, `Python` on `py`)
        // hijack valid Chinese syllables (`的`, `大`, `平`)! Prefer English automatically only when:
        // - input is not clean Chinese (`des`, `swift`, `docker`, `python`), OR
        // - 3+ letter exact match to a context word and top Chinese isn't a dominant/user-preferred word, OR
        // - 3+ letter incomplete-Chinese prefix matching a long code identifier (`lld` -> `lldb-rpc-server`).
        preferEnglishInCurrentInput =
            (rawInput.count >= 2 && !isCleanChinese && !englishCandidates.isEmpty) ||
            (rawInput.count >= 3 && hasExactContextEnglish && !topChineseIsFrequent) ||
            (hasLongIdentifierContextHit && !isAllCompleteChinese) ||
            (rawInput.count >= 4 && hasExactEnglishWord && !isCleanChinese)

        if preferEnglishInCurrentInput {
            // Surface English first (e.g. `python`, `docker`, `swift`, `debug`, `github`, `lldb`, `des`)
            var combined: [Candidate] = []
            var seen = Set<String>()
            for ec in englishCandidates.prefix(4) where seen.insert(ec.text).inserted {
                combined.append(ec)
            }
            for zc in zhCandidates where seen.insert(zc.text).inserted {
                combined.append(zc)
            }
            baseCandidates = combined
            if secondaryHint.isEmpty {
                secondaryHint = "中/英"
            }
        } else if rawInput.count >= 2 && !englishCandidates.isEmpty {
            // Keep Chinese Page 1 clean for valid syllables (don't let `DES` crowd out `的/得/地` on `de`!):
            // place eligible English / task words cleanly AFTER the top 3 Chinese candidates!
            let eligibleEn = englishCandidates.filter { cand in
                guard cand.source != .rawInput else { return false }
                if cand.annotation == "任务词" {
                    // For 2-letter valid Chinese syllables (`de`, `da`, `wo`), only surface an exact 2-letter
                    // task word or keep partial prefixes like `DES` politely behind top 3 Chinese chars
                    return true
                }
                if rawInput.count >= 3 { return true }
                return cand.text.lowercased() == lowRaw && ["ok", "ai", "pr", "ui", "ux", "pm", "qa", "rd", "fe", "be", "db", "os", "io", "id", "ip", "go", "js", "ts", "ci", "cd", "mr", "cr"].contains(lowRaw)
            }
            if !eligibleEn.isEmpty {
                var combined: [Candidate] = []
                var seen = Set<String>()
                let leadingChineseCount = (rawInput.count <= 2) ? 3 : 2
                for zc in zhCandidates.prefix(leadingChineseCount) where seen.insert(zc.text).inserted {
                    combined.append(zc)
                }
                for ec in eligibleEn.prefix(1) where seen.insert(ec.text).inserted {
                    combined.append(ec)
                }
                for zc in zhCandidates.dropFirst(leadingChineseCount) where seen.insert(zc.text).inserted {
                    combined.append(zc)
                }
                baseCandidates = combined
            } else {
                baseCandidates = zhCandidates
            }
        } else {
            baseCandidates = zhCandidates
        }

        if baseCandidates.isEmpty {
            baseCandidates = [
                Candidate(
                    text: rawInput,
                    pinyin: rawInput.lowercased(),
                    consumedInputLength: rawInput.count,
                    consumedSyllables: currentSegmentations.first?.spans.count ?? 1,
                    score: 0,
                    source: .rawInput
                )
            ]
        }

        mergedCandidates = baseCandidates
        if emit { emitState() }
    }

    private func buildEnglishBaseCandidates(for raw: String, context: String) -> [Candidate] {
        guard !raw.isEmpty else { return [] }
        let sylCount = max(1, currentSegmentations.first?.spans.count ?? 1)
        var results: [Candidate] = []
        var seenLower = Set<String>()

        func applyUserCasing(_ word: String) -> String {
            if raw.count >= 2 && raw == raw.uppercased() && raw.contains(where: \.isLetter) {
                return word.uppercased()
            }
            if let first = raw.first, first.isUppercase, let wf = word.first, wf.isLowercase {
                return String(wf).uppercased() + word.dropFirst()
            }
            return word
        }

        // For 1-letter uppercase (e.g. "A", "I"), keep literal letter #1 so typing "A " works smoothly
        if isEnglishForced && raw.count == 1 {
            seenLower.insert(raw.lowercased())
            results.append(Candidate(
                text: raw,
                pinyin: raw.lowercased(),
                consumedInputLength: raw.count,
                consumedSyllables: sylCount,
                score: 10.0,
                source: .english,
                annotation: "EN"
            ))
        }

        // 1. Task-context English words/identifiers (e.g. `lldb-rpc-server`, `SmartPinyinIM`, `KVCache`)
        // Keep base score calibrated below high-frequency Chinese characters (`的` ~ 12.0) and user-learned
        // words so normal Chinese typing & user frequency ALWAYS beat accidental lowercase prefix collisions!
        let lowRaw = raw.lowercased()
        for cw in LexiconStore.extractContextEnglishWords(from: context, prefix: raw, limit: 4) {
            let low = cw.lowercased()
            if seenLower.insert(low).inserted {
                let isExact = (low == lowRaw)
                let taskScore: Double
                if isEnglishForced {
                    taskScore = isExact ? 11.2 : 10.2
                } else {
                    taskScore = isExact ? 9.2 : 8.2
                }
                results.append(Candidate(
                    text: cw,
                    pinyin: low,
                    consumedInputLength: raw.count,
                    consumedSyllables: sylCount,
                    score: taskScore,
                    source: .english,
                    annotation: "任务词"
                ))
            }
        }

        // 2. Offline English lexicon + user history
        let entries = lexicon.lookupEnglish(prefix: raw, limit: 8)
        for e in entries {
            let cased = applyUserCasing(e.word)
            let low = cased.lowercased()
            if seenLower.insert(low).inserted {
                let exactBonus = (low == raw.lowercased()) ? 2.0 : 0.0
                let score = log10(max(1.0, e.freq)) + 4.5 + exactBonus + (e.isUserWord ? 1.5 : 0.0)
                results.append(Candidate(
                    text: cased,
                    pinyin: low,
                    consumedInputLength: raw.count,
                    consumedSyllables: sylCount,
                    score: score,
                    source: e.isUserWord ? .userHistory : .english,
                    annotation: e.isUserWord ? "常用" : "EN"
                ))
            }
        }

        // 3. In forced English mode, always include user's exact typed literal so custom identifiers commit easily
        if isEnglishForced && seenLower.insert(raw.lowercased()).inserted {
            let insertAt = min(1, results.count)
            results.insert(Candidate(
                text: raw,
                pinyin: raw.lowercased(),
                consumedInputLength: raw.count,
                consumedSyllables: sylCount,
                score: 8.5,
                source: .english,
                annotation: "EN"
            ), at: insertAt)
        }

        return results
    }

    private func currentTopCommitText() -> String {
        if let top = mergedCandidates.first {
            return committedPrefix + top.text
        }
        return committedPrefix + rawInput
    }

    /// Resets the immediate same-line auto-space boundary without clearing multi-line AI `TaskContextStore`.
    /// Call whenever the caret moves to a new line, new input field, or jumps via mouse/arrows/shortcuts.
    public func resetImmediateAutoSpaceBoundary() {
        immediateAutoSpaceTail = ""
    }

    private func updateImmediateAutoSpaceTail(from surroundingText: String) {
        if let lastNL = surroundingText.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let after = surroundingText[surroundingText.index(after: lastNL)...]
            immediateAutoSpaceTail = String(after.suffix(32))
        } else {
            immediateAutoSpaceTail = String(surroundingText.suffix(32))
        }
    }

    private func appendImmediateAutoSpaceTail(_ text: String) {
        if let lastNL = text.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let after = text[text.index(after: lastNL)...]
            immediateAutoSpaceTail = String(after.suffix(32))
        } else {
            immediateAutoSpaceTail += text
            if immediateAutoSpaceTail.count > 32 {
                immediateAutoSpaceTail = String(immediateAutoSpaceTail.suffix(32))
            }
        }
    }

    /// Determine whether a single half-width space should be inserted between the preceding same-line text
    /// and `nextText`.
    /// Rules:
    /// - Start of line / empty field / after newline, click, focus change, or cursor jump: NEVER
    /// - CJK → English letter (`使用` + `Swift` / `Qwen2.5`): YES (`使用 Swift`, `支持 Qwen2.5`)
    /// - English word (including mixed alphanumeric like `GPT4` / `Qwen2.5`) → CJK: YES (`Swift 开发`, `Qwen2.5 模型`)
    /// - English word → English word (when committing whole words in Chinese mode, e.g. `Docker` + `build`): YES (`Docker build`)
    /// - Pure digits ↔ CJK (`2026年`, `下午3点`, `第1章`): NO
    /// - Existing whitespace, punctuation (`/` `.` `-` `_` `(`), or secure/password field: NO
    private func shouldInsertAutoSpace(before nextText: String, betweenEnglishWords: Bool = true) -> Bool {
        guard settings.autoSpaceBetweenZhAndEn,
              !isInSecureField,
              !WindowContextReader.isSystemSecureInputActive(),
              let firstScalar = nextText.unicodeScalars.first else {
            return false
        }
        let prev = immediateAutoSpaceTail
        guard let lastScalar = prev.unicodeScalars.last else {
            return false
        }
        if CharacterSet.whitespacesAndNewlines.contains(lastScalar) {
            return false
        }

        let prevIsEnglishWordEnd = Self.isASCIILetter(lastScalar)
            || (Self.isASCIIDigit(lastScalar) && Self.trailingTokenHasASCIILetter(in: prev))

        // Case 1: Preceded by CJK, followed by an English letter (A-Z / a-z)
        if Self.isCJKUnified(lastScalar) && Self.isASCIILetter(firstScalar) {
            return true
        }

        // Case 2: Preceded by an English word, followed by CJK
        if prevIsEnglishWordEnd && Self.isCJKUnified(firstScalar) {
            return true
        }

        // Case 3: Preceded by an English word, followed by another committed English word (e.g. `Docker` + `build`)
        if betweenEnglishWords && prevIsEnglishWordEnd && Self.isASCIILetter(firstScalar) {
            return true
        }

        return false
    }

    private func applyAutoSpacingIfNeeded(_ text: String) -> String {
        shouldInsertAutoSpace(before: text, betweenEnglishWords: true) ? (" " + text) : text
    }

    private static func isCJKUnified(_ s: UnicodeScalar) -> Bool {
        (s.value >= 0x4E00 && s.value <= 0x9FFF) || (s.value >= 0x3400 && s.value <= 0x4DBF)
    }

    private static func isASCIILetter(_ s: UnicodeScalar) -> Bool {
        (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    /// Returns true if the trailing contiguous ASCII identifier (e.g. `Qwen2.5`, `GPT4`) contains at least one letter,
    /// distinguishing `Qwen2.5 模型` (space) from `2026年` (no space).
    private static func trailingTokenHasASCIILetter(in text: String) -> Bool {
        var foundLetter = false
        for scalar in text.unicodeScalars.reversed() {
            if isASCIILetter(scalar) {
                foundLetter = true
            } else if isASCIIDigit(scalar) || scalar == "." || scalar == "_" || scalar == "-" {
                continue
            } else {
                break
            }
        }
        return foundLetter
    }

    private func commitCandidate(at index: Int) -> KeyAction {
        if panelMode == .nextPredict {
            guard index >= 0 && index < nextPredictions.count else { return .handled }
            let picked = nextPredictions[index]
            let spaced = applyAutoSpacingIfNeeded(picked.text)
            finalizeCommit(text: spaced, pinyin: picked.pinyin.isEmpty ? nil : picked.pinyin, rawWordForHistory: picked.text)
            return .commit(spaced)
        }

        guard panelMode == .composing, index >= 0 && index < mergedCandidates.count else {
            return .handled
        }
        let picked = mergedCandidates[index]
        let consumeLen = min(max(0, picked.consumedInputLength), rawInput.count)

        if consumeLen < rawInput.count && consumeLen > 0 {
            // Partial selection: keep composing the remaining suffix!
            let consumedRaw = String(rawInput.prefix(consumeLen))
            let remaining = String(rawInput.dropFirst(consumeLen))
                .trimmingCharacters(in: CharacterSet(charactersIn: "'"))

            committedPrefix += picked.text
            if !picked.pinyin.isEmpty {
                committedPinyinPrefix.append(picked.pinyin)
                lexicon.recordUsage(word: picked.text, pinyin: picked.pinyin)
            }
            committedRawHistory.append((picked.text, consumedRaw, picked.pinyin))
            rawInput = remaining

            if rawInput.isEmpty {
                let rawWord = committedPrefix
                let spacedWord = applyAutoSpacingIfNeeded(rawWord)
                let finalPinyin = committedPinyinPrefix.joined(separator: "'")
                finalizeCommit(text: spacedWord, pinyin: finalPinyin.isEmpty ? nil : finalPinyin, rawWordForHistory: rawWord)
                return .commit(spacedWord)
            } else {
                recomputeAndScheduleLLM()
                return .handled
            }
        } else {
            // Full commit
            let rawWord = committedPrefix + picked.text
            let spacedWord = applyAutoSpacingIfNeeded(rawWord)
            let finalPinyin: String?
            if !picked.pinyin.isEmpty {
                let allPinyin = (committedPinyinPrefix + [picked.pinyin]).joined(separator: "'")
                finalPinyin = allPinyin
            } else {
                finalPinyin = nil
            }
            finalizeCommit(text: spacedWord, pinyin: finalPinyin, rawWordForHistory: rawWord)
            return .commit(spacedWord)
        }
    }

    private func finalizeCommit(
        text: String,
        pinyin: String?,
        triggerNextPrediction: Bool = true,
        rawWordForHistory: String? = nil
    ) {
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        predictionGeneration &+= 1

        let secureNow = isInSecureField || WindowContextReader.isSystemSecureInputActive()
        if !secureNow {
            let wordToLearn = rawWordForHistory ?? text.trimmingCharacters(in: .whitespaces)
            if let pinyin, !pinyin.isEmpty, !wordToLearn.isEmpty, wordToLearn.count <= 32 {
                lexicon.recordUsage(word: wordToLearn, pinyin: pinyin)
            }
            // Scrub any accidental secret patterns before retaining in task context memory,
            // preserving leading/trailing whitespace boundaries cleanly!
            let safeText = SensitiveTextRedactor.redactPreservingBoundary(text)
            if !safeText.isEmpty {
                contextStore.appendCommitted(safeText)
            }
            appendImmediateAutoSpaceTail(text)
        } else {
            resetImmediateAutoSpaceBoundary()
        }
        dismissedContextForAutoRec = nil
        let taskId = contextStore.currentTaskId
        let fullContext = secureNow ? "" : contextStore.combinedLLMContext()

        // Clear composition buffers
        rawInput = ""
        committedPrefix = ""
        committedPinyinPrefix = []
        committedRawHistory = []
        baseCandidates = []
        mergedCandidates = []
        currentSegmentations = []
        preeditDisplay = ""
        secondaryHint = ""
        isEnglishForced = false
        preferEnglishInCurrentInput = false
        selectedIndex = 0
        nextPredictions = []
        panelMode = .hidden
        llmStatus.isPredicting = false
        emitState()

        // Immediately trigger offline LLM next-input prediction (or warm KV cache) — NEVER in secure/password fields!
        if !secureNow && settings.enableLLMPrediction {
            if triggerNextPrediction && settings.enableNextInputPrediction && shouldTriggerNextPrediction(after: text) {
                scheduleLLMNextPrediction()
            } else if !fullContext.isEmpty {
                llmClient.warmContext(taskId: taskId, context: fullContext)
            }
        }
    }

    private func shouldTriggerNextPrediction(after committed: String) -> Bool {
        guard !committed.isEmpty else { return false }
        let trimmed = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let lastScalar = committed.unicodeScalars.last else { return false }
        // Never trigger next-input recommendations after punctuation, symbols, spaces, or newlines
        if CharacterSet.whitespacesAndNewlines.contains(lastScalar)
            || CharacterSet.punctuationCharacters.contains(lastScalar)
            || CharacterSet.symbols.contains(lastScalar) {
            return false
        }
        return true
    }

    private func hideNextPredictions() {
        pendingLLMTask?.cancel()
        nextPredictions = []
        if panelMode == .nextPredict {
            panelMode = .hidden
            selectedIndex = 0
            llmStatus.isPredicting = false
            emitState()
        }
    }

    // MARK: - Layer 2: Local Offline MLX LLM Prediction

    private func scheduleLLMPinyinPrediction(emitStatus: Bool = true) {
        guard settings.enableLLMPrediction, !isInSecureField, !WindowContextReader.isSystemSecureInputActive() else { return }
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        predictionGeneration &+= 1
        let gen = predictionGeneration

        let taskId = contextStore.currentTaskId
        let contextText = contextStore.combinedLLMContext(extraSuffix: committedPrefix)
        let scheme = settings.scheme
        let raw = rawInput
        let segs = currentSegmentations
        let base = baseCandidates
        let rawLen = raw.count
        let enMode = isEnglishForced
        let prefEn = preferEnglishInCurrentInput

        llmStatus.isPredicting = true
        if emitStatus { emitState() }

        pendingLLMTask = Task { [weak self] in
            // 65ms burst debounce coalesces rapid touch-typing (8-12 keys/sec) so MLX runs once per pause
            // while Layer 1 updates the candidate bar instantaneously (< 1ms) on every single keystroke!
            try? await Task.sleep(nanoseconds: 65_000_000)
            guard !Task.isCancelled, let self else { return }

            let segSyllables = segs.prefix(3).map { $0.spans.map(\.syllable) }
            let segFlags = segs.prefix(3).map { $0.spans.map(\.isComplete) }

            let resp = await self.llmClient.predictPinyin(
                taskId: taskId,
                context: contextText,
                scheme: scheme,
                rawInput: raw,
                segmentations: segSyllables,
                isCompleteFlags: segFlags,
                baseCandidates: base,
                maxResults: 10,
                englishMode: enMode,
                preferEnglish: prefEn
            )

            await MainActor.run {
                guard self.predictionGeneration == gen, self.panelMode == .composing else { return }
                self.llmStatus.isPredicting = false

                guard let resp, resp.ok else {
                    self.llmStatus.connected = false
                    self.emitState()
                    return
                }

                self.llmStatus.connected = true
                self.llmStatus.lastLatencyMs = resp.latencyMs
                if resp.kvCacheHit {
                    self.llmStatus.kvCacheHits += 1
                }

                self.mergeLLMCandidates(resp.candidates, rawInputLength: rawLen, primarySpans: segs.first?.spans ?? [])
                self.emitState()
            }
        }
    }

    private func mergeLLMCandidates(
        _ llmItems: [LLMClient.PredictedItem],
        rawInputLength: Int,
        primarySpans: [PinyinSpan]
    ) {
        guard !llmItems.isEmpty else { return }

        var byText: [String: Candidate] = [:]
        for c in baseCandidates {
            byText[c.text] = c
        }

        var promoted: [Candidate] = []
        var seen = Set<String>()

        for item in llmItems {
            guard !item.text.isEmpty, seen.insert(item.text).inserted else { continue }
            let existing = byText[item.text]
            let consumedLen: Int
            let consumedSyls: Int
            if let existing {
                consumedLen = existing.consumedInputLength
                consumedSyls = existing.consumedSyllables
            } else if let sylCount = item.consumedSyllables, sylCount > 0, sylCount <= primarySpans.count {
                consumedSyls = sylCount
                consumedLen = primarySpans[sylCount - 1].end
            } else {
                consumedLen = rawInputLength
                consumedSyls = primarySpans.count
            }

            let source: CandidateSource
            if item.source == "llm_english" {
                source = .llmEnglish
            } else if item.source == "llm_generated" {
                source = .llmGenerated
            } else {
                source = .llmReranked
            }
            let defaultBadge: String
            switch source {
            case .llmEnglish: defaultBadge = "AI·EN"
            case .llmGenerated: defaultBadge = "AI预测"
            default: defaultBadge = "AI"
            }
            let badge = item.annotation ?? defaultBadge

            let finalConsumedLen = (source == .llmEnglish) ? rawInputLength : consumedLen

            promoted.append(Candidate(
                text: item.text,
                pinyin: item.pinyin.isEmpty ? (existing?.pinyin ?? "") : item.pinyin,
                consumedInputLength: finalConsumedLen,
                consumedSyllables: consumedSyls,
                score: item.score,
                source: source,
                annotation: badge
            ))
        }

        var merged = promoted
        for c in baseCandidates where seen.insert(c.text).inserted {
            merged.append(c)
        }
        mergedCandidates = merged
    }

    private func scheduleLLMNextPrediction(debounceMs: UInt64 = 0, force: Bool = false) {
        guard settings.enableLLMPrediction && settings.enableNextInputPrediction else { return }
        guard !isInSecureField && !WindowContextReader.isSystemSecureInputActive() else { return }
        let typedCheck = contextStore.currentContextText()
        let contextText = contextStore.combinedLLMContext()
        guard !contextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if !force && dismissedContextForAutoRec == typedCheck {
            return
        }

        pendingLLMTask?.cancel()
        predictionGeneration &+= 1
        let gen = predictionGeneration

        let taskId = contextStore.currentTaskId

        llmStatus.isPredicting = true
        emitState()

        pendingLLMTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
                guard !Task.isCancelled else { return }
            }
            guard let self else { return }
            let resp = await self.llmClient.predictNext(
                taskId: taskId,
                context: contextText,
                maxResults: self.settings.pageSize
            )

            await MainActor.run {
                guard self.predictionGeneration == gen,
                      self.rawInput.isEmpty,
                      self.committedPrefix.isEmpty,
                      !self.isInSecureField,
                      (force || self.dismissedContextForAutoRec != typedCheck) else { return }
                self.llmStatus.isPredicting = false
                guard let resp, resp.ok, !resp.predictions.isEmpty else {
                    if resp == nil {
                        self.llmStatus.connected = false
                    }
                    self.emitState()
                    return
                }

                self.llmStatus.connected = true
                self.llmStatus.lastLatencyMs = resp.latencyMs
                if resp.kvCacheHit {
                    self.llmStatus.kvCacheHits += 1
                }

                self.nextPredictions = resp.predictions.map { item in
                    let src: CandidateSource = (item.source == "llm_english") ? .llmEnglish : .llmNextPredict
                    return Candidate(
                        text: item.text,
                        pinyin: item.pinyin,
                        consumedInputLength: 0,
                        consumedSyllables: 0,
                        score: item.score,
                        source: src,
                        annotation: item.annotation ?? (src == .llmEnglish ? "AI·EN" : "AI推荐")
                    )
                }
                self.selectedIndex = 0
                self.panelMode = .nextPredict
                let acceptBadge = self.settings.effectiveAcceptKeyBadge
                self.preeditDisplay = "✨ AI 自动推荐（\(acceptBadge) 采纳 / 数字键选择 / 直接打字继续）"
                self.secondaryHint = ""
                self.emitState()
            }
        }
    }

    // MARK: - Smart Chinese Punctuation

    private func mapChinesePunctuation(_ ch: Character) -> String? {
        switch ch {
        case ",": return "，"
        case ".": return "。"
        case "?": return "？"
        case "!": return "！"
        case ";": return "；"
        case ":": return "："
        case "(": return "（"
        case ")": return "）"
        case "<": return "《"
        case ">": return "》"
        case "[": return "【"
        case "]": return "】"
        case "\\": return "、"
        case "^": return "……"
        case "_": return "——"
        case "$": return "￥"
        case "\"":
            let out = doubleQuoteOpen ? "“" : "”"
            doubleQuoteOpen.toggle()
            return out
        case "'":
            let out = singleQuoteOpen ? "‘" : "’"
            singleQuoteOpen.toggle()
            return out
        default:
            return nil
        }
    }

    // MARK: - Persistence & Notifications

    public static let settingsDidChangeNotification = Notification.Name("com.smartpinyin.settingsChanged")
    private var suppressSettingsSave: Bool = false

    /// Reload settings from shared UserDefaults without re-broadcasting a change notification.
    public func reloadSettingsFromDisk() {
        let loaded = Self.loadSettings()
        guard loaded != settings else { return }
        suppressSettingsSave = true
        settings = loaded
        suppressSettingsSave = false
    }

    private func emitState() {
        onStateChanged?(currentSnapshot)
    }

    private func saveSettings() {
        guard !suppressSettingsSave else { return }
        guard let defaults = UserDefaults(suiteName: SmartPinyinPaths.defaultsSuiteName),
              let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: "settings_v1")
        defaults.synchronize()
        DistributedNotificationCenter.default().postNotificationName(
            Self.settingsDidChangeNotification,
            object: Bundle.main.bundleIdentifier,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    public static func loadSettings() -> SmartPinyinSettings {
        guard let defaults = UserDefaults(suiteName: SmartPinyinPaths.defaultsSuiteName),
              let data = defaults.data(forKey: "settings_v1"),
              let decoded = try? JSONDecoder().decode(SmartPinyinSettings.self, from: data) else {
            return SmartPinyinSettings()
        }
        return decoded
    }
}
