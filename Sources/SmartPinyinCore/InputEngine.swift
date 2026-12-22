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

/// Destructive edit shortcuts observed in the host application (used to cancel/verify pending word learning).
public enum DestructiveEditKind: Equatable, Sendable {
    case undo              // Cmd+Z
    case wordOrLineDelete  // Opt+Backspace, Cmd+Backspace, ForwardDelete
    case cut               // Cmd+X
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
    public let typingStats: TypingStatsStore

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
    public private(set) var isChineseMode: Bool = true
    /// When the user explicitly presses `Esc` or clicks `×`, remember the exact task context so
    /// focus changes, mouse clicks, or in-flight LLM responses never re-pop the panel until new input occurs.
    var dismissedContextForAutoRec: String? = nil
    var rawInput: String = ""
    var committedPrefix: String = ""
    private var committedPinyinPrefix: [String] = []
    private var committedRawHistory: [(text: String, rawChunk: String, pinyin: String)] = []
    var baseCandidates: [Candidate] = []
    var mergedCandidates: [Candidate] = []
    var nextPredictions: [Candidate] = []
    var selectedIndex: Int = 0
    var panelMode: PanelMode = .hidden
    var currentSegmentations: [PinyinSegmentation] = []
    var secondaryHint: String = ""
    var preeditDisplay: String = ""
    var isEnglishForced: Bool = false
    var preferEnglishInCurrentInput: Bool = false
    /// True when the active input field is a password / secure field — disables all context retention & LLM calls!
    public private(set) var isInSecureField: Bool = false

    var llmStatus: LLMStatus = .offline
    var predictionGeneration: UInt64 = 0
    var pendingLLMTask: Task<Void, Never>?
    private var doubleQuoteOpen: Bool = true
    private var singleQuoteOpen: Bool = true
    /// Tracks ONLY the verified contiguous text immediately preceding the caret on the CURRENT line
    /// (decoupled from multi-line `TaskContextStore` so line-start English input NEVER gets a stray leading space!).
    var immediateAutoSpaceTail: String = ""
    /// Monotonic counter bumped on every local keystroke/commit/backspace so a late-arriving async
    /// Accessibility snapshot captured BEFORE a keystroke (e.g. typing `2` then `.`) can NEVER
    /// overwrite `immediateAutoSpaceTail` or `contextStore.text` with stale pre-keystroke text!
    public private(set) var userEditGeneration: UInt64 = 0
    /// Set when the user backspaces into an existing English token on the current line (e.g. `Testing` -> `Test`),
    /// preventing an unwanted space before the replacement suffix (`ed` -> `Tested`).
    private var didBackspaceIntoEnglishToken: Bool = false
    /// Tracks whether the user is mid-word while typing directly in English mode (`!isChineseMode`).
    private var englishModeWordHasLetter: Bool = false
    /// Wall-clock date hook for typing statistics (injectable for deterministic unit tests).
    public var statsDateProvider: () -> Date = { Date() }

    // MARK: - Delayed Survival-Confirmed Learning & Typo Rollback State

    /// Configurable confirmation delay (seconds) before a committed word is persisted into `user_words`.
    public var learningConfirmDelaySeconds: TimeInterval = 4.0
    /// Time window (seconds) within which backspacing a freshly committed word cancels/demotes learning.
    public var rollbackWindowSeconds: TimeInterval = 8.0
    /// Cooldown (seconds) during which a backspaced word loses extra user/AI priority and reverts to its
    /// default base-lexicon rank (without extra positional punishment). Right-click deletes remain hidden for the session.
    public var sessionSuppressionTTLSeconds: TimeInterval = 30.0
    /// Clock hook (defaults to monotonic system uptime; injectable for deterministic unit tests).
    public var nowProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Monotonic uptime of the most recent composing keystroke (used to prevent late LLM responses from
    /// bait-and-switching candidates that the user has already visually scanned and is about to select!).
    var lastComposingKeystrokeUptime: TimeInterval = 0

    struct PendingCommit {
        let id: UInt64
        let word: String
        let insertedText: String
        let pinyin: String
        let committedAt: TimeInterval
        var backspacedChars: Int = 0
        var needsHostVerification: Bool = false
        var cursorMovedAway: Bool = false
    }

    struct SuppressedEntry {
        let word: String
        let pinyin: String
        let suppressedAt: TimeInterval
        let permanentInSession: Bool
    }

    var pendingCommits: [PendingCommit] = []
    var pendingCommitSeq: UInt64 = 0
    var pendingConfirmWorkItem: DispatchWorkItem? = nil
    var suppressedEntries: [SuppressedEntry] = []

    /// Number of committed words currently waiting in the survival-confirmation buffer (useful for diagnostics/tests).
    public var pendingLearningCount: Int { pendingCommits.count }

    public init(
        lexicon: LexiconStore = LexiconStore(),
        contextStore: TaskContextStore = TaskContextStore(),
        llmClient: LLMClient = LLMClient(),
        typingStats: TypingStatsStore? = nil,
        settings: SmartPinyinSettings? = nil,
        persistSettings: Bool = true
    ) {
        self.lexicon = lexicon
        self.contextStore = contextStore
        self.llmClient = llmClient
        self.typingStats = typingStats ?? TypingStatsStore(dbPath: persistSettings ? SmartPinyinPaths.typingStatsDBPath() : nil)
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

        let llmContextText = isInSecureField
            ? ""
            : contextStore.combinedLLMContext(extraSuffix: committedPrefix)
        let llmContextLen = llmContextText.count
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
            llmContextLength: llmContextLen,
            llmContextPreview: llmContextText,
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
                    self.llmStatus.availableModels = pong.availableModels ?? [pong.modelName]
                    self.llmStatus.isSwitchingModel = false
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
                    self.llmStatus.isSwitchingModel = false
                    self.llmStatus.activeMemMB = nil
                    self.llmStatus.cacheMemMB = nil
                    self.emitState()
                }
            }
        }
    }

    /// Hot-swap the active local MLX model (e.g. `Qwen3-1.7B-Base-4bit` <-> `Qwen2.5-0.5B-4bit`).
    public func switchLLMModel(to modelName: String) {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != llmStatus.modelName, !llmStatus.isSwitchingModel else { return }
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        llmStatus.isSwitchingModel = true
        llmStatus.errorMessage = nil
        emitState()

        Task { [weak self] in
            guard let self else { return }
            let res = await self.llmClient.switchModel(modelName: trimmed)
            await MainActor.run {
                self.llmStatus.isSwitchingModel = false
                if let res, res.ok {
                    self.llmStatus.connected = true
                    self.llmStatus.modelName = res.modelName
                    self.llmStatus.availableModels = res.availableModels ?? [res.modelName]
                    self.llmStatus.activeMemMB = res.activeMemMB
                    self.llmStatus.cacheMemMB = res.cacheMemMB
                    self.llmStatus.cacheLimitMB = res.cacheLimitMB
                    self.llmStatus.errorMessage = nil
                } else {
                    self.llmStatus.errorMessage = "切换模型失败"
                }
                self.emitState()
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
        if !isChineseMode { flushEnglishModeWordIfNeeded() }
        isChineseMode.toggle()
        if !isChineseMode {
            if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
                dismissedContextForAutoRec = contextStore.currentContextText()
            }
            cancelComposition()
        } else {
            emitState()
        }
    }

    public func setChineseMode(_ enabled: Bool) {
        guard isChineseMode != enabled else { return }
        if !isChineseMode { flushEnglishModeWordIfNeeded() }
        isChineseMode = enabled
        if !enabled {
            if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
                dismissedContextForAutoRec = contextStore.currentContextText()
            }
            cancelComposition()
        } else {
            emitState()
        }
    }

    public func togglePunctuationMode() {
        settings.isFullWidthPunctuation.toggle()
    }

    public func activateTask(id: String, title: String? = nil, initialContext: String? = nil) {
        let isSameTask = (contextStore.currentTaskId == id)
        if !isSameTask {
            flushPendingLearningsIfSurvived()
        }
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
    public func applyWindowContext(
        _ snap: WindowContextSnapshot,
        hasIMKitSurroundingText: Bool = false,
        expectedEditGeneration: UInt64? = nil
    ) {
        guard snap.bundleId == contextStore.currentTaskId else { return }

        if snap.isSecureInput {
            isInSecureField = true
            englishModeWordHasLetter = false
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
        // Only overwrite live caret tail if no newer local keystroke occurred while AX was reading in the background!
        // IMPORTANT: AX reads exist strictly for LLM context (`TaskContextStore`) — NEVER populate
        // `immediateAutoSpaceTail` from external AX buffers, because Electron/Chromium editors (e.g. Obsidian
        // CodeMirror 6 headers) omit `\n` across `<div>` lines and misreport Live Preview widget offsets!
        let editGenerationMatches = (expectedEditGeneration == nil || expectedEditGeneration == userEditGeneration)
        if !hasIMKitSurroundingText, !isComposing, editGenerationMatches, let axPrefix = snap.focusedInputPrefix {
            let prevText = contextStore.currentContextText()
            reconcilePendingCommitsWithHostText(oldText: prevText, newText: axPrefix)
            contextStore.syncSurroundingPrefix(axPrefix)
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
            englishModeWordHasLetter = false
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
    /// Pass `updateAutoSpaceBoundary: false` on focus change / mouse click / cursor move so host-reported
    /// Electron/Obsidian DOM text feeds the LLM without injecting phantom leading spaces on the next word!
    public func syncSurroundingPrefix(
        _ text: String,
        triggerAutoRecommend: Bool = false,
        updateAutoSpaceBoundary: Bool = true
    ) {
        let oldText = contextStore.currentContextText()
        reconcilePendingCommitsWithHostText(oldText: oldText, newText: text)
        contextStore.syncSurroundingPrefix(text)
        if updateAutoSpaceBoundary {
            updateImmediateAutoSpaceTail(from: text)
        }
        let newText = contextStore.currentContextText()
        if newText != oldText && newText != dismissedContextForAutoRec {
            dismissedContextForAutoRec = nil
        }
        if triggerAutoRecommend && !isComposing && settings.enableLLMPrediction && settings.enableNextInputPrediction {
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

    /// Permanently remove a candidate from the personal dictionary (`user_words`) and suppress it
    /// in the current session (invoked by right-clicking a candidate chip on the candidate panel).
    /// Returns the deleted candidate text if found, or `nil` if the index was out of range.
    @discardableResult
    public func deleteCandidateOnCurrentPage(pageOffset: Int) -> String? {
        let snap = currentSnapshot
        let globalIdx = snap.currentPage * snap.pageSize + pageOffset
        guard globalIdx >= 0 && globalIdx < snap.candidates.count else {
            return nil
        }
        let target = snap.candidates[globalIdx]
        let targetWord = target.text
        let targetPinyin = target.pinyin
        let previousSelectedIndex = selectedIndex

        // 1. Cancel any pending learning for this word so it cannot later flush to `user_words`
        pendingCommits.removeAll { $0.word.caseInsensitiveCompare(targetWord) == .orderedSame }

        // 2. Delete permanently from writable personal SQLite dictionary
        lexicon.deleteUserWord(word: targetWord, pinyin: targetPinyin.isEmpty ? nil : targetPinyin)

        // 3. Suppress for the rest of this session so LLM/context/base dict won't immediately pop it back
        addSuppression(word: targetWord, pinyin: targetPinyin, permanentInSession: true)

        // 4. Refresh visible candidates immediately in place (preserving current page when possible)
        if panelMode == .composing {
            recomputeBaseCandidates(emit: false)
            if !mergedCandidates.isEmpty {
                selectedIndex = min(previousSelectedIndex, mergedCandidates.count - 1)
            } else {
                selectedIndex = 0
            }
            scheduleLLMPinyinPrediction(emitStatus: false)
            emitState()
        } else if panelMode == .nextPredict {
            nextPredictions.removeAll { $0.text == targetWord }
            if nextPredictions.isEmpty {
                panelMode = .hidden
                selectedIndex = 0
            } else {
                selectedIndex = min(previousSelectedIndex, nextPredictions.count - 1)
            }
            emitState()
        }
        return targetWord
    }

    /// Notify the engine that the host app received a destructive editing shortcut (`⌘Z`, `⌥⌫`, `⌘⌫`, `⌘X`, `ForwardDelete`).
    /// Prevents recently committed words from auto-confirming into `user_words` until verified against host text,
    /// and trims stale trailing text from `TaskContextStore` when undoing/deleting the just-committed word.
    public func noteHostDestructiveEdit(_ kind: DestructiveEditKind) {
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
        resetImmediateAutoSpaceBoundary()

        let now = nowProvider()
        var didFlagRecent = false
        for i in pendingCommits.indices {
            if (now - pendingCommits[i].committedAt) <= rollbackWindowSeconds {
                pendingCommits[i].needsHostVerification = true
                didFlagRecent = true
            }
        }

        // For undo / word-or-line-delete immediately after a commit, trim the just-committed tail from
        // `TaskContextStore` right away so Electron/Chrome apps that don't expose `attributedSubstring`
        // won't keep feeding the deleted typo to the LLM.
        if didFlagRecent,
           (kind == .undo || kind == .wordOrLineDelete),
           let last = pendingCommits.last,
           (now - last.committedAt) <= 4.0,
           !last.cursorMovedAway {
            let currentCtx = contextStore.currentContextText()
            if currentCtx.hasSuffix(last.insertedText) {
                contextStore.handleBackspace(count: last.insertedText.count)
            } else if currentCtx.hasSuffix(last.word) {
                contextStore.handleBackspace(count: last.word.count)
            }
        }
    }

    /// Notify the engine that the user moved the caret away (mouse click elsewhere, arrow keys, shortcuts, focus change).
    /// Marks pending commits so unrelated future backspaces elsewhere in the document won't falsely demote them.
    public func noteHostCursorMoved() {
        for i in pendingCommits.indices {
            pendingCommits[i].cursorMovedAway = true
        }
    }

    /// Flush all unedited, unflagged pending commits into `user_words` immediately (and roll back any backspaced ones).
    /// Called on focus departure (`deactivateServer`), task switch, and mature timer firing.
    public func flushPendingLearningsIfSurvived() {
        flushEnglishModeWordIfNeeded()
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
        confirmAllUneditedPendingCommits()
    }

    /// Explicitly request context-aware automatic recommendations for the current task's retained text.
    public func requestAutoRecommendation(debounceMs: UInt64 = 0, force: Bool = false) {
        guard !isComposing, settings.enableLLMPrediction, settings.enableNextInputPrediction else {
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
        let activeCand = (selectedIndex >= 0 && selectedIndex < mergedCandidates.count)
            ? mergedCandidates[selectedIndex]
            : mergedCandidates.first
        let rawWord: String
        if let activeCand {
            rawWord = committedPrefix + activeCand.text
        } else {
            rawWord = committedPrefix + rawInput
        }
        let spacedWord = applyAutoSpacingIfNeeded(rawWord)
        let finalPinyin: String?
        if let activeCand, !activeCand.pinyin.isEmpty {
            finalPinyin = (committedPinyinPrefix + [activeCand.pinyin]).joined(separator: "'")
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
                let spaced = applyAutoSpacingIfNeeded(raw, betweenEnglishWords: !isChineseMode)
                let secureNow = isInSecureField || WindowContextReader.isSystemSecureInputActive()
                let prevEndsWithAscii = immediateAutoSpaceTail.unicodeScalars.last.map(Self.isASCIILetter) ?? false
                confirmAllUneditedPendingCommits()
                if !isChineseMode { flushEnglishModeWordIfNeeded() }
                isChineseMode.toggle()
                if !secureNow {
                    recordTypedText(spaced, continuingEnglishWord: prevEndsWithAscii)
                    let safeText = SensitiveTextRedactor.redactPreservingBoundary(spaced)
                    if !safeText.isEmpty {
                        contextStore.appendCommitted(safeText)
                    }
                    appendImmediateAutoSpaceTail(spaced)
                    dismissedContextForAutoRec = contextStore.currentContextText()
                } else {
                    resetImmediateAutoSpaceBoundary()
                }
                didBackspaceIntoEnglishToken = false
                cancelComposition()
                return .commit(spaced)
            }
            toggleChineseMode()
            return .handled
        }

        // Never compose, show candidates, or retain context inside password/secure fields in English mode!
        if !isChineseMode && (isInSecureField || WindowContextReader.isSystemSecureInputActive()) {
            englishModeWordHasLetter = false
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
                handleArrowUp()
                return .handled
            }
            noteHostCursorMoved()
            resetImmediateAutoSpaceBoundary()
            if panelMode == .nextPredict {
                dismissPanel()
            }
            return .passThrough
        case .arrowDown:
            if panelMode == .composing {
                handleArrowDown()
                return .handled
            }
            noteHostCursorMoved()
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
            if panelMode == .composing && !mergedCandidates.isEmpty {
                return commitCandidate(at: selectedIndex)
            }
            return .passThrough
        }
    }

    private func handleCharacter(_ str: String) -> KeyAction {
        guard str.count == 1, let ch = str.first else {
            return .passThrough
        }

        // English mode: dedicated English candidate composition (common words + personal history + AI·EN)
        if !isChineseMode {
            return handleEnglishModeCharacter(ch, rawStr: str)
        }

        // Chinese mode (Chinese primary + basic inline English input & AI inference):
        // 1. ASCII letters `a-z` / `A-Z`:
        //    - Lowercase `a-z` enters/continues Pinyin/Shuangpin (or stays in forced English if already composing uppercase/identifier)
        //    - Uppercase `A-Z` enters/continues forced English composition (e.g. `Cac` -> `Cache`, `macO` -> `macOS`, `API`)
        if (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") {
            if rawInput.isEmpty && committedPrefix.isEmpty {
                rollbackPartiallyDeletedPendingIfNeeded()
            }
            dismissedContextForAutoRec = nil
            if panelMode == .nextPredict {
                nextPredictions = []
            }
            if ch >= "A" && ch <= "Z" {
                isEnglishForced = true
            } else if rawInput.isEmpty {
                isEnglishForced = false
            }
            lastComposingKeystrokeUptime = nowProvider()
            rawInput.append(ch)
            recomputeAndScheduleLLM()
            return .handled
        }

        // 1b. English identifier connectors inside active composition (`use_cache`, or `lldb-rpc-server` when English-forced;
        //     keep `-` available for page-up during normal lowercase Chinese composition)
        if !rawInput.isEmpty && (ch == "_" || (ch == "-" && isEnglishForced)) {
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
        // 3. Plain number keys 1-9 select candidates ONLY while actively composing;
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
                // If `.` follows a candidate ending with an ASCII digit (e.g. `Qwen2` + `.`), emit ASCII `.` instead of `。`.
                let effectivePunct = (ch == "." && (prefixText.unicodeScalars.last.map(Self.isASCIIDigit) ?? false))
                    ? "."
                    : mapped
                let fullCommit = prefixText + effectivePunct
                finalizeCommit(text: fullCommit, pinyin: nil, triggerNextPrediction: false)
                return .commit(fullCommit)
            } else {
                // When `.` directly follows an ASCII digit (e.g. `2.3`, `1. `, `192.168.1.1`), emit ASCII `.` instead of `。`.
                let effectivePunct = (ch == "." && !trailingASCIIDigitsBeforeCaret().isEmpty) ? "." : mapped
                confirmAllUneditedPendingCommits()
                cancelPendingAndHidePredictions()
                userEditGeneration &+= 1
                appendImmediateAutoSpaceTail(effectivePunct)
                if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
                    contextStore.appendCommitted(effectivePunct)
                    dismissedContextForAutoRec = contextStore.currentContextText()
                }
                emitState()
                return .commit(effectivePunct)
            }
        }

        // 6. Other punctuation / symbols / digits / special characters: commit composition (if any) and hide without recommending!
        if panelMode == .composing {
            let prefixText = applyAutoSpacingIfNeeded(currentTopCommitText())
            let fullCommit = prefixText + str
            finalizeCommit(text: fullCommit, pinyin: nil, triggerNextPrediction: false)
            return .commit(fullCommit)
        }

        confirmAllUneditedPendingCommits()
        cancelPendingAndHidePredictions()
        userEditGeneration &+= 1
        appendImmediateAutoSpaceTail(str)
        if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
            contextStore.appendCommitted(str)
            dismissedContextForAutoRec = contextStore.currentContextText()
        }
        emitState()
        return .passThrough
    }

    private func handleEnglishModeCharacter(_ ch: Character, rawStr: String) -> KeyAction {
        // 1. ASCII letters `a-z` / `A-Z`: enter or continue English candidate composition
        if (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") {
            if rawInput.isEmpty && committedPrefix.isEmpty {
                rollbackPartiallyDeletedPendingIfNeeded()
            }
            dismissedContextForAutoRec = nil
            if panelMode == .nextPredict {
                nextPredictions = []
            }
            isEnglishForced = true
            lastComposingKeystrokeUptime = nowProvider()
            rawInput.append(ch)
            recomputeAndScheduleLLM()
            return .handled
        }

        // 2. Identifier/contraction connectors inside active English composition (`use_cache`, `lldb-rpc-server`, `don't`)
        if !rawInput.isEmpty && (ch == "_" || ch == "-" || ch == "'") {
            isEnglishForced = true
            rawInput.append(ch)
            recomputeAndScheduleLLM()
            return .handled
        }

        // 3. Number keys 1-9 select candidates on the current page when candidate/recommendation bar is visible
        // 3. Plain number keys 1-9 select candidates ONLY while actively composing;
        // 3. Number keys 1-9 select candidates on the current page when candidate/recommendation bar is visible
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

        // 4. Semicolon accept key for `.nextPredict` if configured
        if ch == ";" && panelMode == .nextPredict && !nextPredictions.isEmpty && settings.recommendAcceptKey == .semicolon {
            return commitCandidate(at: selectedIndex)
        }

        // 5. Bracket paging while composing (`[` / `]`, leaving `-` and `=` free for identifiers & code!)
        if panelMode == .composing {
            if ch == "[" {
                previousPage()
                return .handled
            }
            if ch == "]" {
                nextPage()
                return .handled
            }
        }

        // 6. Half-width ASCII punctuation / symbols / digits:
        //    When composing, commit the user's exact typed literal + symbol (never corrupt `foo.` or `x=1`!).
        if panelMode == .composing {
            let raw = committedPrefix + rawInput
            let spacedRaw = applyAutoSpacingIfNeeded(raw, betweenEnglishWords: true)
            let fullCommit = spacedRaw + rawStr
            finalizeCommit(text: fullCommit, pinyin: nil, triggerNextPrediction: false, rawWordForHistory: raw)
            return .commit(fullCommit)
        }

        confirmAllUneditedPendingCommits()
        cancelPendingAndHidePredictions()
        appendImmediateAutoSpaceTail(rawStr)
        if !isInSecureField && !WindowContextReader.isSystemSecureInputActive() {
            contextStore.appendCommitted(rawStr)
            dismissedContextForAutoRec = contextStore.currentContextText()
        }
        didBackspaceIntoEnglishToken = false
        emitState()
        return .passThrough
    }

    private func handleSpace() -> KeyAction {
        if panelMode == .composing {
            return commitCandidate(at: selectedIndex, appendTrailingSpace: !isChineseMode)
        }
        confirmAllUneditedPendingCommits()
        cancelPendingAndHidePredictions()
        userEditGeneration &+= 1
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
            // Sogou classic behavior: Enter commits the raw English/ASCII input directly.
            // Still auto-space CJK ↔ English boundaries (`运行` + `mytool` -> `运行 mytool`),
            // but NEVER insert a space between preceding English letters and raw Enter text (`T` + `est` -> `Test`)!
            let raw = committedPrefix + rawInput
            let spaced = applyAutoSpacingIfNeeded(raw, betweenEnglishWords: false)
            finalizeCommit(text: spaced, pinyin: nil, triggerNextPrediction: false, rawWordForHistory: raw)
            return .commit(spaced)
        }
        if panelMode == .nextPredict && !nextPredictions.isEmpty && settings.recommendAcceptKey == .enter {
            return commitCandidate(at: selectedIndex)
        }
        confirmAllUneditedPendingCommits()
        cancelPendingAndHidePredictions()
        userEditGeneration &+= 1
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
                lastComposingKeystrokeUptime = nowProvider()
                rawInput.removeLast()
                isEnglishForced = !isChineseMode
                    || rawInput.contains(where: { $0.isUppercase || $0 == "_" })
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
        handlePendingCommitBackspace()
        contextStore.handleBackspace()
        userEditGeneration &+= 1
        noteImmediateAutoSpaceBackspace()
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
            // In both Chinese and English composing modes, Tab commits the selected/#1 candidate
            // (English mode appends a trailing space; Chinese mode commits directly without extra space).
            return commitCandidate(at: selectedIndex, appendTrailingSpace: !isChineseMode)
        }
        noteHostCursorMoved()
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
        noteHostCursorMoved()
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
            noteHostCursorMoved()
            resetImmediateAutoSpaceBoundary()
            dismissPanel()
            return .passThrough
        }
        guard panelMode == .composing, !mergedCandidates.isEmpty else {
            noteHostCursorMoved()
            resetImmediateAutoSpaceBoundary()
            return .passThrough
        }
        if selectedIndex + 1 < mergedCandidates.count {
            selectedIndex += 1
            emitState()
        }
        return .handled
    }

    private func handleArrowUp() {
        guard panelMode == .composing, !mergedCandidates.isEmpty else { return }
        if settings.layout == .grid3x3 {
            let pageSize = max(1, min(9, settings.pageSize))
            let pageStart = (selectedIndex / pageSize) * pageSize
            let inPage = selectedIndex - pageStart
            let cols = 3
            if inPage >= cols {
                selectedIndex -= cols
                emitState()
                return
            }
            if pageStart >= pageSize {
                let prevPageStart = pageStart - pageSize
                let targetRowOffset = max(0, ((pageSize - 1) / cols) * cols)
                selectedIndex = min(prevPageStart + targetRowOffset + (inPage % cols), pageStart - 1)
                emitState()
                return
            }
            return
        }
        previousPage()
    }

    private func handleArrowDown() {
        guard panelMode == .composing, !mergedCandidates.isEmpty else { return }
        if settings.layout == .grid3x3 {
            let pageSize = max(1, min(9, settings.pageSize))
            let pageStart = (selectedIndex / pageSize) * pageSize
            let inPage = selectedIndex - pageStart
            let pageEnd = min(pageStart + pageSize, mergedCandidates.count)
            let cols = 3
            if selectedIndex + cols < pageEnd {
                selectedIndex += cols
                emitState()
                return
            }
            if pageStart + pageSize < mergedCandidates.count {
                let nextPageStart = pageStart + pageSize
                selectedIndex = min(nextPageStart + (inPage % cols), mergedCandidates.count - 1)
                emitState()
                return
            }
            if selectedIndex < pageEnd - 1 {
                selectedIndex = pageEnd - 1
                emitState()
            }
            return
        }
        nextPage()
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
        let unprioritized = activeUnprioritizedWords()

        // Branch 1: English input mode (`!isChineseMode`) — pure English candidates (common words + user history + AI·EN)
        if !isChineseMode {
            isEnglishForced = true
            currentSegmentations = []
            preferEnglishInCurrentInput = true
            preeditDisplay = committedPrefix.isEmpty ? rawInput : (committedPrefix + " " + rawInput)
            secondaryHint = ""
            let englishCandidates = buildEnglishBaseCandidates(
                for: rawInput,
                context: contextText,
                unprioritizedWords: unprioritized
            )
            let rawEn = englishCandidates.isEmpty
                ? [Candidate(text: rawInput, pinyin: rawInput.lowercased(), consumedInputLength: rawInput.count, consumedSyllables: 1, score: 8.0, source: .english, annotation: "EN")]
                : englishCandidates
            baseCandidates = applySessionSuppression(to: rawEn)
            mergedCandidates = baseCandidates
            if emit { emitState() }
            return
        }

        // Branch 2a: Forced English inline composition inside Chinese mode (uppercase `Cac`/`macO`/`API` or `_` identifier)
        if isEnglishForced {
            currentSegmentations = []
            preferEnglishInCurrentInput = true
            preeditDisplay = committedPrefix.isEmpty ? rawInput : (committedPrefix + " " + rawInput)
            secondaryHint = "英文"
            let englishCandidates = buildEnglishBaseCandidates(
                for: rawInput,
                context: contextText,
                unprioritizedWords: unprioritized
            )
            let rawEn = englishCandidates.isEmpty
                ? [Candidate(text: rawInput, pinyin: rawInput.lowercased(), consumedInputLength: rawInput.count, consumedSyllables: 1, score: 8.0, source: .english, annotation: "EN")]
                : englishCandidates
            baseCandidates = applySessionSuppression(to: rawEn)
            mergedCandidates = baseCandidates
            if emit { emitState() }
            return
        }

        // Branch 2b: Chinese input mode (`isChineseMode`) — Chinese primary + basic inline English candidates & AI·EN inference
        preferEnglishInCurrentInput = false
        var zhCandidates: [Candidate] = []

        switch settings.scheme {
        case .fullPinyin:
            let segs = FullPinyinParser.segment(rawInput, maxPaths: 4)
            currentSegmentations = segs
            let bestDisplay = segs.first?.displayString ?? rawInput
            preeditDisplay = committedPrefix.isEmpty ? bestDisplay : (committedPrefix + " " + bestDisplay)
            secondaryHint = ""

            let singleSyl = (segs.first?.spans.count == 1)
            zhCandidates = lexicon.generateCandidates(
                segmentations: segs,
                rawInputLength: rawInput.count,
                maxCandidates: singleSyl ? 800 : 280,
                pageSize: settings.pageSize,
                unprioritizedWords: unprioritized
            )
            if let primary = segs.first {
                _ = primary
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

            let codeDisplay = decoded.formattedRawCode
            preeditDisplay = committedPrefix.isEmpty ? codeDisplay : (committedPrefix + " " + codeDisplay)
            secondaryHint = settings.showXiaoheFullPinyinHint ? decoded.decodedFullPinyinHint : ""

            let xhSingleSyl = (primarySeg.spans.count == 1)
            var xhCandidates = lexicon.generateCandidates(
                segmentations: [primarySeg],
                rawInputLength: rawInput.count,
                maxCandidates: xhSingleSyl ? 800 : 280,
                pageSize: settings.pageSize,
                unprioritizedWords: unprioritized
            )

            // Safety net: users often type full-pinyin letter sequences while Xiaohe is active
            // (e.g. `woxiwanwanhou` intending wo'xi'wan'wan'hou). Xiaohe then mis-decodes as
            // wa/nei/an/huo… and yields garbage 整句 like `我希瓦内按火山`, burying the real phrase.
            // When the same raw string is also a clean full-pinyin segmentation, blend those
            // candidates in and prefer the higher-quality path for ranking / LLM context.
            let fpSegs = FullPinyinParser.segment(rawInput, maxPaths: 3)
            let fpPrimary = fpSegs.first
            let fpDiffersFromXiaohe = (fpPrimary?.spans.map(\.syllable) != primarySeg.spans.map(\.syllable))
            let fpLooksClean = (fpPrimary?.isAllComplete == true)
                && (fpPrimary?.spans.count ?? 0) >= 2
                && rawInput.count >= 4
                && fpDiffersFromXiaohe
            var usedFullPinyinFallback = false
            if fpLooksClean, let fpPrimary {
                let fpSingle = (fpPrimary.spans.count == 1)
                let fpCandidates = lexicon.generateCandidates(
                    segmentations: fpSegs,
                    rawInputLength: rawInput.count,
                    maxCandidates: fpSingle ? 800 : 280,
                    pageSize: settings.pageSize,
                    unprioritizedWords: unprioritized
                )
                let xhTop = xhCandidates.first { $0.consumedInputLength == rawInput.count && $0.source != .rawInput }
                let fpTop = fpCandidates.first { $0.consumedInputLength == rawInput.count && $0.source != .rawInput }
                let xhHasIncomplete = decoded.hasTrailingPartial
                    || decoded.tokens.contains { !$0.isComplete }
                let preferFullPinyin = xhHasIncomplete
                    || ((fpTop?.score ?? -99) > (xhTop?.score ?? -99) + 0.35)
                    || (xhTop == nil && fpTop != nil)

                if preferFullPinyin {
                    usedFullPinyinFallback = true
                    currentSegmentations = fpSegs
                    // Recovered full-pinyin reading becomes the visible preedit; keep Xiaohe codes as hint
                    // so power users still see what the shuangpin decoder thought.
                    preeditDisplay = committedPrefix.isEmpty
                        ? fpPrimary.displayString
                        : (committedPrefix + " " + fpPrimary.displayString)
                    secondaryHint = "小鹤原文 " + codeDisplay
                    var merged: [Candidate] = []
                    var seen = Set<String>()
                    for c in fpCandidates where seen.insert(c.text).inserted { merged.append(c) }
                    for c in xhCandidates where seen.insert(c.text).inserted { merged.append(c) }
                    xhCandidates = merged
                } else if let fpTop, (fpTop.score + 0.15) >= (xhTop?.score ?? -99) {
                    // Paths are close: keep Xiaohe primary segmentation but surface FP phrases early.
                    var merged: [Candidate] = []
                    var seen = Set<String>()
                    let xhLead = xhCandidates.prefix(2)
                    for c in xhLead where seen.insert(c.text).inserted { merged.append(c) }
                    for c in fpCandidates.prefix(6) where seen.insert(c.text).inserted { merged.append(c) }
                    for c in xhCandidates.dropFirst(xhLead.count) where seen.insert(c.text).inserted {
                        merged.append(c)
                    }
                    for c in fpCandidates.dropFirst(6) where seen.insert(c.text).inserted {
                        merged.append(c)
                    }
                    xhCandidates = merged
                    if secondaryHint.isEmpty || secondaryHint == decoded.decodedFullPinyinHint {
                        secondaryHint = decoded.decodedFullPinyinHint + " · 全拼"
                    }
                }
            }

            if !usedFullPinyinFallback {
                currentSegmentations = [primarySeg]
            }
            zhCandidates = xhCandidates
        }

        // Blend basic inline English candidates (offline lexicon + personal history + task-context identifiers)
        // so Chinese mode seamlessly supports everyday English words (`python`, `swift`, `cache`, `lldb-rpc-server`)
        // without disrupting high-frequency Chinese pinyin (`de` -> `的`, `ybww` -> `因为`, `buyciifj` -> `不要吃饭`).
        let enCandidates: [Candidate]
        if rawInput.count >= 2 {
            enCandidates = buildEnglishBaseCandidates(
                for: rawInput,
                context: contextText,
                unprioritizedWords: unprioritized
            )
        } else {
            enCandidates = []
        }

        let lowRaw = rawInput.lowercased()
        let primarySegAllComplete = currentSegmentations.first?.isAllComplete ?? false
        let zhFullMatch = zhCandidates.first {
            $0.consumedInputLength == rawInput.count && $0.source != .rawInput
        }
        let zhHasValidFullPinyin = primarySegAllComplete && zhFullMatch != nil
        let zhHasStrongLexiconPhrase = zhCandidates.contains {
            $0.consumedInputLength == rawInput.count
                && $0.source != .rawInput
                && $0.source != .sentence
                && $0.score >= 7.5
        }
        let enHasExactWord = enCandidates.contains { $0.text.lowercased() == lowRaw }
        let enHasTaskWord = enCandidates.contains { $0.annotation == "任务词" }
        let isTwoLetterPinyinInitial = (settings.scheme == .fullPinyin)
            && (lowRaw == "zh" || lowRaw == "ch" || lowRaw == "sh")

        preferEnglishInCurrentInput = !enCandidates.isEmpty && !isTwoLetterPinyinInitial && (
            (!zhHasValidFullPinyin && (enHasExactWord || enHasTaskWord || rawInput.count >= 3))
            || (rawInput.count >= 3 && (enHasExactWord || enHasTaskWord) && !zhHasStrongLexiconPhrase)
        )

        var combinedCandidates: [Candidate] = []
        var seenCombined = Set<String>()
        if preferEnglishInCurrentInput {
            for c in enCandidates.prefix(4) where seenCombined.insert(c.text).inserted {
                combinedCandidates.append(c)
            }
            for c in zhCandidates where seenCombined.insert(c.text).inserted {
                combinedCandidates.append(c)
            }
            for c in enCandidates.dropFirst(4) where seenCombined.insert(c.text).inserted {
                combinedCandidates.append(c)
            }
        } else if !enCandidates.isEmpty {
            // Keep Chinese #1-#3 untouched; surface only high-signal English candidates (exact/task/3+ char)
            // in the auxiliary slots so normal Chinese typing stays crisp and uncluttered.
            let inlineEn: [Candidate] = enCandidates.filter { cand in
                cand.annotation == "任务词"
                    || cand.text.lowercased() == lowRaw
                    || cand.source == .userHistory
                    || rawInput.count >= 3
            }
            let cappedEn = Array(inlineEn.prefix(3))
            if cappedEn.isEmpty {
                combinedCandidates = zhCandidates
            } else {
                let window = max(settings.pageSize, min(27, settings.pageSize * 3))
                combinedCandidates = Self.interleaveFrequencyChinese(
                    withAuxiliary: cappedEn,
                    chinese: zhCandidates,
                    windowSize: window
                )
            }
        } else {
            combinedCandidates = zhCandidates
        }

        baseCandidates = applySessionSuppression(to: combinedCandidates)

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

    private func buildEnglishBaseCandidates(
        for raw: String,
        context: String,
        unprioritizedWords: Set<String> = []
    ) -> [Candidate] {
        guard !raw.isEmpty else { return [] }
        let sylCount = max(1, currentSegmentations.first?.spans.count ?? 1)
        var results: [Candidate] = []
        var seenLower = Set<String>()

        // For 1-letter input (e.g. "i" -> "I", "a" -> "a", "c" -> "c"), keep canonicalized literal at #1.
        if isEnglishForced && raw.count == 1 {
            let casedSingle = Self.applyEnglishCasing(raw, rawInput: raw)
            seenLower.insert(raw.lowercased())
            results.append(Candidate(
                text: casedSingle,
                pinyin: raw.lowercased(),
                consumedInputLength: raw.count,
                consumedSyllables: sylCount,
                score: 10.0,
                source: .english,
                annotation: nil
            ))
        }

        // 1. Task-context English words/identifiers (e.g. `lldb-rpc-server`, `SmartPinyinIM`, `KVCache`)
        // Keep base score calibrated below high-frequency Chinese characters (`的` ~ 12.0) and user-learned
        // words so normal Chinese typing & user frequency ALWAYS beat accidental lowercase prefix collisions!
        // Skip any word that was recently rolled back or explicitly deleted by the user in this session.
        let lowRaw = raw.lowercased()
        for cw in LexiconStore.extractContextEnglishWords(from: context, prefix: raw, limit: 6) {
            let low = cw.lowercased()
            guard !isSuppressed(word: cw) else { continue }
            // Only promote genuine technical identifiers / acronyms / CamelCase / project terms as `任务词`.
            // Never let ordinary dictionary words that happened to start an earlier sentence (e.g. `The`, `This`,
            // `When`, `Please`) hijack lowercase mid-sentence typing (`the`) with forced TitleCase!
            guard Self.isSpecialContextIdentifier(cw, lexicon: lexicon) else { continue }
            if seenLower.insert(low).inserted {
                let isExact = (low == lowRaw)
                let casedTaskWord = Self.applyEnglishCasing(cw, rawInput: raw)
                let taskScore: Double
                if isEnglishForced {
                    taskScore = isExact ? 11.2 : 10.2
                } else {
                    taskScore = isExact ? 9.2 : 8.2
                }
                results.append(Candidate(
                    text: casedTaskWord,
                    pinyin: low,
                    consumedInputLength: raw.count,
                    consumedSyllables: sylCount,
                    score: taskScore,
                    source: .english,
                    annotation: "任务词"
                ))
                if results.count >= 5 { break }
            }
        }

        // 2. Offline English lexicon + calibrated user history
        let entries = lexicon.lookupEnglish(prefix: raw, limit: 15, unprioritizedWords: unprioritizedWords)
        for e in entries {
            let cased = Self.applyEnglishCasing(e.word, rawInput: raw)
            let low = cased.lowercased()
            if seenLower.insert(low).inserted {
                let extraChars = Double(max(0, low.count - raw.count))
                let exactBonus = (low == raw.lowercased() && !e.isNovelProbationary) ? 2.0 : 0.0
                let probPenalty = e.isNovelProbationary ? -2.2 : 0.0
                let score = log10(max(1.0, e.freq)) + 4.5 + exactBonus + (e.isUserWord ? 1.0 : 0.0) + probPenalty - extraChars * 0.32
                results.append(Candidate(
                    text: cased,
                    pinyin: low,
                    consumedInputLength: raw.count,
                    consumedSyllables: sylCount,
                    score: score,
                    source: e.isUserWord ? .userHistory : .english,
                    annotation: e.isUserWord ? "常用" : nil
                ))
            }
        }

        // 3. In forced English mode, always include user's exact typed literal so custom identifiers commit easily
        if isEnglishForced && seenLower.insert(raw.lowercased()).inserted {
            let insertAt = min(1, results.count)
            let casedRaw = Self.applyEnglishCasing(raw, rawInput: raw)
            results.insert(Candidate(
                text: casedRaw,
                pinyin: raw.lowercased(),
                consumedInputLength: raw.count,
                consumedSyllables: sylCount,
                score: 8.5,
                source: .english,
                annotation: nil
            ), at: insertAt)
        }

        // 4. Hard guarantee: whenever the user has typed a complete valid word (`be`, `in`, `code`, `test`),
        //    keep that exact match at Position #1 (never let a longer prefix completion like `before` steal #1!).
        //    Preserve explicit CamelCase completions (`macO` -> `macOS`) over ultra-obscure lower-freq matches (`maco`).
        let hasInternalCamelCase = raw.dropFirst().contains(where: \.isUppercase)
        if let exactIdx = results.firstIndex(where: { $0.text.lowercased() == lowRaw }),
           exactIdx > 0 {
            let exactCand = results[exactIdx]
            let topIsExactCamelPrefix = hasInternalCamelCase && results[0].text.hasPrefix(raw)
            let vastlyOutrankedObscure = exactCand.annotation != "任务词"
                && exactCand.source != .userHistory
                && (results[0].score - exactCand.score) >= 2.2
            let isKnownWord = raw.count == 1
                || exactCand.annotation == "任务词"
                || exactCand.source == .userHistory
                || lexicon.hasExactEnglishWord(lowRaw)
            if isKnownWord && !topIsExactCamelPrefix && !vastlyOutrankedObscure {
                results.remove(at: exactIdx)
                results.insert(exactCand, at: 0)
            }
        }

        return results
    }

    // MARK: - English Candidate Casing & Context Identifier Filtering

    /// Returns `true` if `word` is a genuine technical identifier, acronym, CamelCase symbol, or custom/project
    /// term not in the standard English dictionary (e.g. `lldb-rpc-server`, `SmartPinyinIM`, `DES`, `Qwen2.5`),
    /// and `false` for ordinary dictionary words that merely started an earlier sentence (`The`, `This`, `Please`).
    static func isSpecialContextIdentifier(_ word: String, lexicon: LexiconStore) -> Bool {
        guard word.count >= 2 else { return false }
        if word.contains("-") || word.contains("_") || word.contains(".") || word.contains("+") {
            return true
        }
        if word.contains(where: \.isNumber) {
            return true
        }
        if Self.isAllCapsAcronym(word) {
            return true
        }
        if word.dropFirst().contains(where: \.isUppercase) {
            return true
        }
        return !lexicon.hasExactEnglishWord(word.lowercased())
    }

    /// Curated dictionary of unambiguous English proper nouns & grammatical words that are ALWAYS
    /// capitalized regardless of sentence position (days of week, unambiguous months excluding `may`/`march`,
    /// first-person pronoun `I` & contractions, major holidays, languages/nationalities, continents/countries/cities,
    /// and canonical proper-noun tech brands).
    static let alwaysCapitalizedEnglishWords: [String: String] = {
        let words: [String] = [
            // Pronoun I & contractions
            "I", "I'm", "I've", "I'll", "I'd",
            // Days of the week (+ plurals)
            "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
            "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays", "Sundays",
            // Unambiguous months (intentionally excluding `may` and `march`)
            "January", "February", "April", "June", "July", "August",
            "September", "October", "November", "December",
            // Major holidays
            "Christmas", "Thanksgiving", "Halloween", "Easter",
            // Unambiguous languages & nationalities (excluding `polish`, `turkey`)
            "English", "Chinese", "Japanese", "Korean", "French", "German", "Spanish",
            "Italian", "Russian", "Portuguese", "Arabic", "Hindi", "Mandarin", "Cantonese",
            "American", "British", "European", "Asian", "African", "Australian", "Canadian",
            "Indian", "Mexican", "Brazilian", "Vietnamese", "Thai", "Dutch", "Swedish",
            "Norwegian", "Danish", "Finnish", "Greek", "Hebrew", "Latin", "Irish", "Scottish", "Welsh",
            // Continents, unambiguous countries & regions
            "Asia", "Europe", "Africa", "America", "Americas", "Antarctica", "Oceania",
            "China", "Japan", "Korea", "England", "Britain", "France", "Germany", "Spain",
            "Italy", "Russia", "India", "Australia", "Canada", "Mexico", "Brazil", "Singapore",
            "Vietnam", "Thailand", "Indonesia", "Malaysia", "Philippines", "Switzerland",
            "Netherlands", "Sweden", "Norway", "Denmark", "Finland", "Belgium", "Austria",
            "Portugal", "Ireland", "Scotland", "Israel", "Egypt", "Greece", "Ukraine",
            "Argentina", "Taiwan", "Macau",
            // Major cities & states
            "Beijing", "Shanghai", "Shenzhen", "Guangzhou", "Hangzhou", "Chengdu", "Nanjing",
            "Wuhan", "Suzhou", "Tianjin", "Chongqing", "Xiamen", "Tokyo", "Osaka", "Seoul",
            "London", "Paris", "Berlin", "Munich", "Sydney", "Melbourne", "Toronto", "Vancouver",
            "California", "Seattle", "Boston", "Chicago", "Texas", "Florida", "Manhattan",
            "Brooklyn", "Hollywood",
            // Unambiguous proper-noun tech brands (generic words like apple/python/swift/docker stay lowercase)
            "Google", "Microsoft", "GitHub", "MacBook", "macOS", "iPhone", "iPad", "iOS",
            "OpenAI", "ChatGPT", "Claude", "Anthropic", "NVIDIA", "Android", "Linux", "Windows",
            "YouTube", "LinkedIn", "WhatsApp", "WeChat", "TikTok", "Alibaba", "Tencent",
            "ByteDance", "Kubernetes", "PostgreSQL", "MySQL", "TypeScript", "JavaScript",
            "PyTorch", "TensorFlow", "Xcode", "Safari", "Firefox"
        ]
        var map: [String: String] = [:]
        map.reserveCapacity(words.count)
        for w in words {
            map[w.lowercased()] = w
        }
        return map
    }()

    /// Lowercase ordinary English candidates by default unless the user explicitly typed uppercase in `rawInput`,
    /// while preserving canonical capitalization for unambiguous always-capitalized proper nouns (`Friday`, `Monday`,
    /// `January`, `English`, `China`, `I`, `I'm`, `Google`, `MacBook`, `macOS`, etc.):
    /// - No uppercase in `rawInput` (including empty `rawInput` for next-word recommendations) ->
    ///   canonical form if in `alwaysCapitalizedEnglishWords`, otherwise `word.lowercased()`.
    /// - ALL-CAPS `rawInput` (`API`, `BE`, `TODO`, `FRIDAY`) -> `word.uppercased()`.
    /// - Internal CamelCase `rawInput` (`macO`, `gitH`) -> preserve CamelCase (`macOS`, `GitHub`).
    /// - Leading uppercase `rawInput` (`The`, `Cac`, `Swi`, `De`) -> preserve leading uppercase (and internal CamelCase/acronym).
    static func applyEnglishCasing(_ word: String, rawInput: String) -> String {
        guard !word.isEmpty else { return word }
        guard rawInput.contains(where: \.isUppercase) else {
            let low = word.lowercased()
            return Self.alwaysCapitalizedEnglishWords[low] ?? low
        }
        // 1. Explicit ALL-CAPS typed by user (`API`, `BE`, `TODO`, `HTTP`)
        if rawInput.count >= 2 && rawInput == rawInput.uppercased() && rawInput.contains(where: \.isLetter) {
            return word.uppercased()
        }
        // 2. Explicit internal CamelCase typed by user (`macO` -> `macOS`, `myV` -> `myVar`)
        if rawInput.dropFirst().contains(where: \.isUppercase) {
            if word.dropFirst().contains(where: \.isUppercase) {
                if let first = rawInput.first, first.isUppercase, let wf = word.first, wf.isLowercase {
                    return String(wf).uppercased() + word.dropFirst()
                }
                return word
            }
            let lowWord = word.lowercased()
            let lowRaw = rawInput.lowercased()
            if lowWord.hasPrefix(lowRaw) {
                return rawInput + String(lowWord.dropFirst(rawInput.count))
            }
            return word
        }
        // 3. Explicit leading uppercase typed by user (`The`, `Cac` -> `Cache`, `De` -> `DES`, `Swi` -> `SwiftUI`)
        if let first = rawInput.first, first.isUppercase {
            if Self.isAllCapsAcronym(word) || word.dropFirst().contains(where: \.isUppercase) {
                if let wf = word.first, wf.isLowercase {
                    return String(wf).uppercased() + word.dropFirst()
                }
                return word
            }
            let low = word.lowercased()
            return String(low.prefix(1)).uppercased() + low.dropFirst()
        }
        return word.lowercased()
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
        didBackspaceIntoEnglishToken = false
    }

    private func noteImmediateAutoSpaceBackspace() {
        if !immediateAutoSpaceTail.isEmpty {
            immediateAutoSpaceTail.removeLast()
        }
        if let last = immediateAutoSpaceTail.unicodeScalars.last,
           Self.isASCIILetter(last) || Self.isASCIIDigit(last) {
            didBackspaceIntoEnglishToken = true
        } else {
            didBackspaceIntoEnglishToken = false
        }
    }

    private func updateImmediateAutoSpaceTail(from surroundingText: String) {
        let newTail: String
        if let lastNL = surroundingText.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let after = surroundingText[surroundingText.index(after: lastNL)...]
            newTail = String(after.suffix(32))
        } else {
            newTail = String(surroundingText.suffix(32))
        }
        // Preserve `didBackspaceIntoEnglishToken` when routine pre-keystroke host sync echoes the same tail.
        if newTail != immediateAutoSpaceTail {
            immediateAutoSpaceTail = newTail
            didBackspaceIntoEnglishToken = false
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

    /// Common 2-letter standalone English words (lowercase or capitalized).
    private static let standaloneTwoLetterWords: Set<String> = [
        "am", "an", "as", "at", "be", "by", "do", "go", "he", "hi",
        "if", "in", "is", "it", "me", "my", "no", "of", "oh", "ok",
        "on", "or", "so", "to", "up", "us", "we"
    ]

    /// Pure English inflectional/derivational suffixes that must never be split off from a preceding English stem
    /// when lowercase (e.g. `Test` + `ing` -> `Testing`, `Te` + `st` -> `Test`, `Docker` + `ed` -> `Dockered`).
    private static let englishSuffixFragments: Set<String> = [
        "ed", "er", "es", "ly", "st", "th", "ing", "est", "ext", "tion", "sion", "ment", "ness"
    ]

    /// Determine whether a single half-width space should be inserted between the preceding same-line text
    /// and `nextText`.
    /// Rules:
    /// - Start of line / empty field / after newline, click, focus change, or cursor jump: NEVER
    /// - CJK → English letter (`使用` + `Swift` / `Qwen2.5`): YES (`使用 Swift`, `支持 Qwen2.5`)
    /// - English word (including mixed alphanumeric like `GPT4` / `Qwen2.5`) → CJK: YES (`Swift 开发`, `Qwen2.5 模型`)
    /// - English → English (ONLY on candidate-box selection, never on Enter):
    ///   - Never after Backspace into an English token (`Testing` -> Backspace×3 -> `Test` + `ed` -> `Tested`)
    ///   - Never for 1-letter prefixes (`T` + `est` -> `Test`) or pure lowercase suffixes (`Test` + `ing` -> `Testing`)
    ///   - Never when a 2-letter non-acronym prefix combines with `next` into a known word (`Te` + `st` -> `Test`, `in` + `put` -> `input`)
    ///   - YES for TitleCase / Acronym boundaries (`Test` + `Case` -> `Test Case`, `API` + `Server` -> `API Server`)
    ///   - YES when both sides are standalone English words committed from separate candidate boxes (`Docker` + `build`, `code` + `base`)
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

        // Case 3: English word → English word (candidate selection only; never raw Enter)
        if betweenEnglishWords && prevIsEnglishWordEnd && Self.isASCIILetter(firstScalar) {
            let prevToken = Self.trailingASCIIToken(in: prev)
            return shouldInsertSpaceBetweenEnglish(prevToken: prevToken, nextWord: nextText)
        }

        return false
    }

    private func shouldInsertSpaceBetweenEnglish(prevToken: String, nextWord: String) -> Bool {
        // 0. Never split when user just backspaced into the preceding English token
        if didBackspaceIntoEnglishToken { return false }

        // 1. 1-letter prefix (`T`, `A`, `I`) or 1-letter suffix (`s`) -> never split
        if prevToken.count < 2 || nextWord.count < 2 {
            // In English mode, standalone 1-letter words (`I`, `a`) DO get a space around adjacent English words
            // (e.g. `I` + `am` -> `I am`, `have` + `a` -> `have a`, `a` + `cat` -> `a cat`).
            if !isChineseMode {
                let prevIsStandalone1 = (prevToken == "I" || prevToken == "a" || prevToken == "A")
                let nextIsStandalone1 = (nextWord == "I" || nextWord == "a" || nextWord == "A")
                if (prevIsStandalone1 && (nextWord.count >= 2 || nextIsStandalone1))
                    || (nextIsStandalone1 && prevToken.count >= 2 && isStandaloneEnglishWord(prevToken)) {
                    return true
                }
            }
            return false
        }

        // 2. Pure lowercase inflectional/BPE suffix fragments (`ing`, `ed`, `st`, `est`, `ext`, ...) -> never split
        let nextLow = nextWord.lowercased()
        if nextWord == nextLow && Self.englishSuffixFragments.contains(nextLow) {
            return false
        }

        let prevIsAllCaps = Self.isAllCapsAcronym(prevToken)

        // 3. 2-letter non-acronym prefix that combines with `next` into a real dictionary word
        //    (e.g. `Te` + `st` = `test`, `in` + `put` = `input`, `to` + `day` = `today`) -> single word
        if prevToken.count == 2 && !prevIsAllCaps && lexicon.hasExactEnglishWord(prevToken + nextWord) {
            return false
        }

        // 4. TitleCase / Acronym word boundary across two separate candidate commits
        //    (e.g. `Test` + `Case` -> `Test Case`, `API` + `Server` -> `API Server`, `use` + `Swift` -> `use Swift`)
        let prevStartsUpper = prevToken.first?.isUppercase == true
        let nextStartsUpper = nextWord.first?.isUppercase == true
        if nextStartsUpper && ((prevStartsUpper && prevToken.count >= 3) || prevIsAllCaps || isStandaloneEnglishWord(prevToken)) {
            return true
        }

        // 5. Two independent standalone English words across separate candidate boxes
        //    (e.g. `Docker` + `build`, `git` + `push`, `code` + `base` when committed separately)
        if isStandaloneEnglishWord(prevToken) && isStandaloneEnglishWord(nextWord) {
            return true
        }

        return false
    }

    private func isStandaloneEnglishWord(_ token: String) -> Bool {
        guard token.count >= 2, token.allSatisfy(\.isASCII) else { return false }
        if Self.isAllCapsAcronym(token) { return true }
        let low = token.lowercased()
        if token.count == 2 {
            return Self.standaloneTwoLetterWords.contains(low)
        }
        // Alphanumeric version/model identifiers (`Qwen2.5`, `GPT4`, `Swift6`) count as complete words
        if token.contains(where: \.isLetter) && token.contains(where: \.isNumber) {
            return true
        }
        if token == low && Self.englishSuffixFragments.contains(low) {
            return false
        }
        return lexicon.hasExactEnglishWord(low)
    }

    private static func isAllCapsAcronym(_ token: String) -> Bool {
        guard token.count >= 2 else { return false }
        return token.contains(where: \.isUppercase)
            && token.allSatisfy { $0.isUppercase || $0.isNumber }
    }

    private func applyAutoSpacingIfNeeded(_ text: String, betweenEnglishWords: Bool = true) -> String {
        shouldInsertAutoSpace(before: text, betweenEnglishWords: betweenEnglishWords) ? (" " + text) : text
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

    /// Returns contiguous trailing ASCII digits immediately preceding the caret on the current line (e.g. `"2"` or `"192"`).
    private func trailingASCIIDigitsBeforeCaret() -> String {
        let scalars = immediateAutoSpaceTail.unicodeScalars
        guard let last = scalars.last, Self.isASCIIDigit(last) else { return "" }
        var rev: [UnicodeScalar] = []
        for s in scalars.reversed() {
            guard Self.isASCIIDigit(s), rev.count < 16 else { break }
            rev.append(s)
        }
        return String(String.UnicodeScalarView(rev.reversed()))
    }

    /// Extract the trailing contiguous ASCII word/identifier token (e.g. `使用 Docker` -> `Docker`, `Qwen2.5` -> `Qwen2.5`).
    private static func trailingASCIIToken(in text: String) -> String {
        var scalars: [UnicodeScalar] = []
        for scalar in text.unicodeScalars.reversed() {
            if isASCIILetter(scalar) || isASCIIDigit(scalar) || scalar == "." || scalar == "_" || scalar == "-" {
                scalars.append(scalar)
            } else {
                break
            }
        }
        scalars.reverse()
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    }

    private static func isWholeEnglishWordCandidate(_ cand: Candidate, text: String) -> Bool {
        guard text.count >= 2, text.allSatisfy(\.isASCII),
              let first = text.unicodeScalars.first, isASCIILetter(first) else {
            return false
        }
        switch cand.source {
        case .english, .llmEnglish, .userHistory:
            return true
        default:
            return false
        }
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

    private func commitCandidate(at index: Int, appendTrailingSpace: Bool = false) -> KeyAction {
        if panelMode == .nextPredict {
            guard index >= 0 && index < nextPredictions.count else { return .handled }
            let picked = nextPredictions[index]
            let isWholeEn = Self.isWholeEnglishWordCandidate(picked, text: picked.text)
            let spaced = applyAutoSpacingIfNeeded(picked.text, betweenEnglishWords: isWholeEn)
            // In English mode, accepting a next-word AI recommendation also appends a trailing space so
            // users can chain multiple recommended English words continuously with automatic spacing!
            let finalText = (!isChineseMode && !spaced.hasSuffix(" ")) ? (spaced + " ") : spaced
            finalizeCommit(
                text: finalText,
                pinyin: picked.pinyin.isEmpty ? nil : picked.pinyin,
                rawWordForHistory: picked.text
            )
            return .commit(finalText)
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
                // Do NOT write to `user_words` mid-composition! Wait for final commit + survival confirmation
                // so partial mis-picks undone via Backspace never pollute the personal dictionary.
            }
            committedRawHistory.append((picked.text, consumedRaw, picked.pinyin))
            rawInput = remaining

            if rawInput.isEmpty {
                let rawWord = committedPrefix
                let spacedWord = applyAutoSpacingIfNeeded(rawWord, betweenEnglishWords: false)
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
            let isWholeEn = committedPrefix.isEmpty && Self.isWholeEnglishWordCandidate(picked, text: rawWord)
            let spacedWord = applyAutoSpacingIfNeeded(rawWord, betweenEnglishWords: isWholeEn)
            let finalText = (appendTrailingSpace && !spacedWord.hasSuffix(" "))
                ? (spacedWord + " ")
                : spacedWord
            let finalPinyin: String?
            if !picked.pinyin.isEmpty {
                let allPinyin = (committedPinyinPrefix + [picked.pinyin]).joined(separator: "'")
                finalPinyin = allPinyin
            } else {
                finalPinyin = nil
            }
            finalizeCommit(
                text: finalText,
                pinyin: finalPinyin,
                rawWordForHistory: rawWord
            )
            return .commit(finalText)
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

        // Prior unedited commits survived long enough for the user to compose & commit the next word -> confirm them!
        confirmAllUneditedPendingCommits()
        userEditGeneration &+= 1

        let secureNow = isInSecureField || WindowContextReader.isSystemSecureInputActive()
        if !secureNow {
            let prevEndsWithAscii = immediateAutoSpaceTail.unicodeScalars.last.map(Self.isASCIILetter) ?? false
            recordTypedText(text, continuingEnglishWord: prevEndsWithAscii)
            let wordToLearn = (rawWordForHistory ?? text).trimmingCharacters(in: .whitespaces)
            if let pinyin, !pinyin.isEmpty, !wordToLearn.isEmpty, wordToLearn.count <= 32 {
                // Stage in survival-confirmation buffer instead of writing immediately:
                // confirmed on next commit / punctuation / Enter / 4s idle, or rolled back on Backspace within 8s!
                enqueuePendingCommit(word: wordToLearn, insertedText: text, pinyin: pinyin)
            }
            // Scrub any accidental secret patterns before retaining in task context memory,
            // preserving leading/trailing whitespace boundaries cleanly!
            let safeText = SensitiveTextRedactor.redactPreservingBoundary(text)
            if !safeText.isEmpty {
                contextStore.appendCommitted(safeText)
            }
            appendImmediateAutoSpaceTail(text)
            didBackspaceIntoEnglishToken = false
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

    // MARK: - Typing Statistics Recording

    private func recordTypedText(_ text: String, continuingEnglishWord: Bool) {
        let counts = TypingStatsStore.countChineseAndEnglish(
            in: text,
            continuingPreviousEnglishWord: continuingEnglishWord
        )
        if counts.zhChars > 0 || counts.enWords > 0 {
            typingStats.record(zhChars: counts.zhChars, enWords: counts.enWords, on: statsDateProvider())
        }
    }

    public func flushEnglishModeWordIfNeeded() {
        guard englishModeWordHasLetter else { return }
        englishModeWordHasLetter = false
        guard !isInSecureField && !WindowContextReader.isSystemSecureInputActive() else { return }
        typingStats.record(zhChars: 0, enWords: 1, on: statsDateProvider())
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

    func emitState() {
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
