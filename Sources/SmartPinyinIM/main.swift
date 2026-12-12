import AppKit
import Carbon
import InputMethodKit
import SmartPinyinCore
import SmartPinyinUI

/// Shared runtime owned by the macOS InputMethodKit server process.
@MainActor
final class IMRuntime {
    static let shared = IMRuntime()

    let engine: InputEngine
    let candidatePanel: SogouCandidatePanelController
    let statusBarPanel: SogouStatusBarPanelController
    let preferencesWindow: PreferencesWindowController
    let windowContextReader = WindowContextReader()
    weak var activeClient: (any IMKTextInput & NSObjectProtocol)?
    private var lastValidCaretRect: NSRect = .zero
    private var lastCaretBundleId: String = ""
    private var hasMarkedTextInClient: Bool = false
    private var lastMarkedTextSent: String = ""
    /// Bumps whenever a commit/`insertText` is about to replace composition, cancelling any deferred
    /// `setMarkedText("")` so WKWebView hosts (Youdao Dict) never see empty-mark-then-insert races.
    private var markedClearGeneration: UInt64 = 0
    private var lastStatusBarSignature: String = ""
    private var globalModifierMonitor: Any?
    private var globalPendingModifierKeyCode: UInt16?
    private var lastHandledModifierAcceptUptime: TimeInterval = 0
    private var acceptKeyEventTap: AcceptKeyEventTap?

    // Cursor-departure / caret-drift detection state (timer ONLY runs while candidatePanel is visible!)
    private var caretDriftTimer: Timer?
    private var caretAnchorGeneration: UInt64 = 0
    private var anchorAXId: UInt64 = 0
    private var anchorFrontPID: pid_t = 0
    private var anchorSelectedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    private var anchorCaretRect: NSRect = .zero
    private var anchorMode: PanelMode = .hidden
    private var anchorHadMarkedRange: Bool = false
    private var panelOpenedUptime: TimeInterval = 0
    private var lastTypingActivityUptime: TimeInterval = 0
    private var typingActivityGeneration: UInt64 = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    private init() {
        let engine = InputEngine()
        self.engine = engine
        self.candidatePanel = SogouCandidatePanelController()
        self.statusBarPanel = SogouStatusBarPanelController()
        self.preferencesWindow = PreferencesWindowController(
            settings: engine.settings,
            snapshot: engine.currentSnapshot
        )

        wireCallbacks()
        observeCrossProcessSettings()
        observeWorkspaceFocusChanges()
        installModifierAcceptFallbackMonitor()
        installAcceptKeyEventTap()
        ensureBundledLLMDaemon()
        engine.refreshLLMStatus()
    }

    func ensureBundledLLMDaemon() {
        guard engine.settings.enableLLMPrediction else { return }
        LLMDaemonLauncher.shared.ensureDaemonRunning(socketPath: engine.settings.llmSocketPath) { [weak self] in
            self?.engine.refreshLLMStatus()
        }
    }

    private func installAcceptKeyEventTap() {
        let tap = AcceptKeyEventTap { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self, let client = self.activeClient else { return }
                switch action {
                case .acceptRecommend:
                    guard self.engine.currentSnapshot.mode == .nextPredict else { return }
                    let res = self.engine.handle(.acceptRecommend)
                    self.apply(action: res, to: client)
                case .composingTab:
                    guard self.engine.currentSnapshot.mode == .composing else { return }
                    let res = self.engine.handle(.tab)
                    self.apply(action: res, to: client)
                case .composingEnter:
                    guard self.engine.currentSnapshot.mode == .composing else { return }
                    let res = self.engine.handle(.enter)
                    self.apply(action: res, to: client)
                }
            }
        }
        self.acceptKeyEventTap = tap
        _ = tap.ensureInstalled()
    }

    func ensureEventTapReady() {
        _ = acceptKeyEventTap?.ensureInstalled()
    }

    func clearActiveClient() {
        stopCaretDriftWatcher()
        markedClearGeneration &+= 1
        activeClient = nil
        hasMarkedTextInClient = false
        lastMarkedTextSent = ""
        lastValidCaretRect = .zero
        acceptKeyEventTap?.updateState(
            hasActiveClient: false,
            panelMode: .hidden,
            settings: engine.settings
        )
    }

    func noteUserTypingActivity() {
        lastTypingActivityUptime = ProcessInfo.processInfo.systemUptime
        typingActivityGeneration &+= 1
    }

    /// Immediately dismisses the candidate/recommendation panel when the user's cursor leaves
    /// its original position (mouse click elsewhere, scroll, app/space switch, arrow/shortcut navigation,
    /// selection change, or focused-element drift), clearing marked text if still composing.
    func dismissCandidatePanelForCursorDeparture(clearClientMarkedText: Bool) {
        stopCaretDriftWatcher()
        engine.resetImmediateAutoSpaceBoundary()
        if clearClientMarkedText, hasMarkedTextInClient, let client = activeClient {
            markedClearGeneration &+= 1
            hasMarkedTextInClient = false
            lastMarkedTextSent = ""
            client.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
        }
        lastValidCaretRect = .zero
        let snap = engine.currentSnapshot
        if snap.mode != .hidden || engine.isComposing || snap.llmStatus.isPredicting || !snap.autoRecommendations.isEmpty {
            engine.dismissPanel()
        }
        candidatePanel.hide()
    }

    func stopCaretDriftWatcher() {
        caretDriftTimer?.invalidate()
        caretDriftTimer = nil
        caretAnchorGeneration &+= 1
        anchorAXId = 0
        anchorFrontPID = 0
        anchorSelectedRange = NSRange(location: NSNotFound, length: 0)
        anchorCaretRect = .zero
        anchorMode = .hidden
        anchorHadMarkedRange = false
        windowContextReader.clearCursorAnchor()
    }

    private func captureCaretAnchorAndStartWatcher(
        client: any IMKTextInput & NSObjectProtocol,
        mode: PanelMode,
        caretRect: NSRect
    ) {
        caretAnchorGeneration &+= 1
        let myGen = caretAnchorGeneration
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        anchorFrontPID = frontPID
        anchorMode = mode
        // Only record a genuinely live caret rect as anchor (never a stale fallback from before insertText!)
        let liveRect = queryLiveCaretRect(for: client, isComposing: mode == .composing)
        anchorCaretRect = isValidScreenCaretRect(liveRect) ? liveRect : .zero
        anchorSelectedRange = client.selectedRange()
        panelOpenedUptime = ProcessInfo.processInfo.systemUptime
        anchorAXId = 0
        if mode == .composing {
            let mr = client.markedRange()
            anchorHadMarkedRange = (mr.location != NSNotFound && mr.length > 0)
        } else {
            anchorHadMarkedRange = false
        }

        // For `.nextPredict`, wait 350ms for Electron/Chrome/Lark to finish laying out the just-committed
        // text before capturing the AX cursor anchor, preventing false-positive dismissal right after commit!
        let axCaptureDelay: TimeInterval = (mode == .nextPredict) ? 0.35 : 0.12
        DispatchQueue.main.asyncAfter(deadline: .now() + axCaptureDelay) { [weak self] in
            guard let self, self.caretAnchorGeneration == myGen, self.candidatePanel.isVisible else { return }
            if let curClient = self.activeClient {
                let settledSel = curClient.selectedRange()
                if settledSel.location != NSNotFound {
                    self.anchorSelectedRange = settledSel
                }
                let settledRect = self.queryLiveCaretRect(for: curClient, isComposing: self.anchorMode == .composing)
                if self.isValidScreenCaretRect(settledRect) {
                    self.anchorCaretRect = settledRect
                }
            }
            self.windowContextReader.captureCursorAnchor(pid: frontPID) { [weak self] axId in
                Task { @MainActor [weak self] in
                    guard let self, self.caretAnchorGeneration == myGen else { return }
                    self.anchorAXId = axId
                }
            }
        }

        if caretDriftTimer == nil {
            let timer = Timer(timeInterval: 0.18, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkCaretDriftNow(allowTypingGrace: true)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            caretDriftTimer = timer
        }
    }

    private func checkCaretDriftNow(allowTypingGrace: Bool) {
        let snap = engine.currentSnapshot
        guard candidatePanel.isVisible, snap.mode != .hidden, let client = activeClient else {
            stopCaretDriftWatcher()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let panelAge = now - panelOpenedUptime

        // 1. Frontmost app changed (Cmd+Tab, clicking another app, Spotlight, etc.) — ALWAYS immediate!
        let myPID = ProcessInfo.processInfo.processIdentifier
        let curPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if anchorFrontPID > 0, curPID > 0, curPID != anchorFrontPID, curPID != myPID {
            dismissCandidatePanelForCursorDeparture(clearClientMarkedText: snap.mode == .composing)
            return
        }

        // Allow 400ms settle window right after opening `.nextPredict` so async Electron/Chrome/Web editors
        // can finish flushing `insertText` layout & selection without falsely dismissing the AI suggestion bar!
        let inNextPredictSettleWindow = (snap.mode == .nextPredict && panelAge < 0.42)

        // 2. IMKit selection / marked-range drift
        if snap.mode == .nextPredict {
            let curSel = client.selectedRange()
            if inNextPredictSettleWindow {
                if curSel.location != NSNotFound {
                    anchorSelectedRange = curSel
                }
            } else if anchorSelectedRange.location != NSNotFound,
                      curSel.location != NSNotFound,
                      (anchorSelectedRange.location > 0 || curSel.location > 0),
                      (curSel.location != anchorSelectedRange.location || curSel.length != anchorSelectedRange.length) {
                dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                return
            }
        } else if snap.mode == .composing {
            let sinceTyping = now - lastTypingActivityUptime
            if anchorHadMarkedRange && sinceTyping > 0.30 {
                let curMarked = client.markedRange()
                if curMarked.location == NSNotFound || curMarked.length == 0 {
                    // Host app silently cancelled/dropped marked text when cursor moved away
                    dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                    return
                }
            }
        }

        // 3. Screen-space caret rectangle drift (scrolled away, cursor jumped, window moved)
        let liveRect = queryLiveCaretRect(for: client, isComposing: snap.mode == .composing)
        if isValidScreenCaretRect(liveRect) {
            if !isValidScreenCaretRect(anchorCaretRect) || inNextPredictSettleWindow {
                // Establish/settle live anchor right after commit layout completes
                anchorCaretRect = liveRect
                lastValidCaretRect = liveRect
            } else {
                let dist = hypot(liveRect.origin.x - anchorCaretRect.origin.x, liveRect.origin.y - anchorCaretRect.origin.y)
                if dist > 24.0 {
                    let sinceTyping = now - lastTypingActivityUptime
                    if snap.mode == .composing && allowTypingGrace && sinceTyping < 0.35 {
                        // User just typed and text wrapped onto the next line -> smoothly re-anchor and follow!
                        anchorCaretRect = liveRect
                        lastValidCaretRect = liveRect
                        candidatePanel.update(snapshot: snap, settings: engine.settings, anchorRect: liveRect)
                    } else {
                        dismissCandidatePanelForCursorDeparture(clearClientMarkedText: snap.mode == .composing)
                        return
                    }
                }
            }
        }

        // 4. Non-blocking background Accessibility check for focused element / AX caret range drift
        //    (only runs AFTER anchor settles so Electron/Chrome post-commit DOM updates never false-trigger!)
        if !inNextPredictSettleWindow && anchorFrontPID > 0 && anchorAXId > 0 {
            let myGen = caretAnchorGeneration
            let checkRange = (snap.mode == .nextPredict)
            windowContextReader.checkCursorAnchorDrifted(
                anchorId: anchorAXId,
                pid: anchorFrontPID,
                checkSelectedRange: checkRange
            ) { [weak self] drifted in
                guard drifted else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.caretAnchorGeneration == myGen, self.candidatePanel.isVisible else { return }
                    self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: self.engine.isComposing)
                }
            }
        }
    }

    private func observeWorkspaceFocusChanges() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appObs = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let activatedPID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let myPID = ProcessInfo.processInfo.processIdentifier
                guard activatedPID != myPID else { return }
                self.engine.resetImmediateAutoSpaceBoundary()
                let snap = self.engine.currentSnapshot
                if self.candidatePanel.isVisible || snap.mode != .hidden || self.engine.isComposing || snap.llmStatus.isPredicting {
                    if self.anchorFrontPID == 0 || activatedPID != self.anchorFrontPID {
                        self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: self.engine.isComposing)
                    }
                }
            }
        }
        let spaceObs = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.engine.resetImmediateAutoSpaceBoundary()
                let snap = self.engine.currentSnapshot
                if self.candidatePanel.isVisible || snap.mode != .hidden || self.engine.isComposing || snap.llmStatus.isPredicting {
                    self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: self.engine.isComposing)
                }
            }
        }
        workspaceObservers = [appObs, spaceObs]
    }

    func markModifierAcceptHandled() {
        lastHandledModifierAcceptUptime = ProcessInfo.processInfo.systemUptime
        globalPendingModifierKeyCode = nil
    }

    /// Global monitor for:
    /// 1. Standalone modifier accept keys (e.g. Left ⌘ / Right ⌘ / Right ⌥) in Electron/Chrome apps.
    /// 2. Immediate cursor-departure dismissal on mouse clicks or scrolling outside our floating panels!
    private func installModifierAcceptFallbackMonitor() {
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            let evType = event.type
            // CRITICAL: AppKit throws NSInternalInconsistencyException if `keyCode` is accessed on mouse/scroll events!
            let evKeyCode: UInt16 = (evType == .flagsChanged || evType == .keyDown) ? event.keyCode : 0
            let evFlags = event.modifierFlags
            let scrollDX = (evType == .scrollWheel) ? abs(event.scrollingDeltaX) : 0
            let scrollDY = (evType == .scrollWheel) ? abs(event.scrollingDeltaY) : 0
            let mouseLoc = NSEvent.mouseLocation

            Task { @MainActor [weak self] in
                guard let self else { return }
                if evType != .flagsChanged {
                    // Any normal key press, click, or scroll cancels a pending standalone modifier tap!
                    self.globalPendingModifierKeyCode = nil

                    // Mouse click outside our candidate/status panels means the user's cursor is leaving!
                    if evType == .leftMouseDown || evType == .rightMouseDown || evType == .otherMouseDown {
                        guard !self.candidatePanel.containsScreenPoint(mouseLoc),
                              !self.statusBarPanel.containsScreenPoint(mouseLoc) else {
                            return
                        }
                        // Clicking elsewhere may land on a blank line / new input box -> never auto-space stale context,
                        // mark pending commits cursor-moved, and bypass AX throttle so next typing pulls fresh text!
                        self.engine.noteHostCursorMoved()
                        self.engine.resetImmediateAutoSpaceBoundary()
                        self.windowContextReader.invalidateThrottle()
                        let snap = self.engine.currentSnapshot
                        if snap.mode == .nextPredict || (!self.engine.isComposing && snap.llmStatus.isPredicting) {
                            self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                        } else if snap.mode == .composing {
                            // Give compliant native apps ~35ms to invoke `commitComposition(_:)` synchronously;
                            // if the host app did NOT dismiss composition on click-away, clean up automatically!
                            let clickGen = self.typingActivityGeneration
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                                guard let self,
                                      self.engine.isComposing,
                                      self.typingActivityGeneration == clickGen else { return }
                                self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: true)
                            }
                        }
                        return
                    }

                    // Scrolling moves the document/chat viewport away from the floating candidate bar
                    if evType == .scrollWheel {
                        guard scrollDX > 2.5 || scrollDY > 2.5,
                              !self.candidatePanel.containsScreenPoint(mouseLoc) else {
                            return
                        }
                        let snap = self.engine.currentSnapshot
                        if snap.mode == .nextPredict || (!self.engine.isComposing && snap.llmStatus.isPredicting) {
                            self.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                        } else if snap.mode == .composing {
                            self.checkCaretDriftNow(allowTypingGrace: false)
                        }
                        return
                    }
                    return
                }
                let settings = self.engine.settings
                guard settings.effectiveAcceptKeyIsModifier,
                      let targetCode = settings.effectiveAcceptKeyCode else {
                    self.globalPendingModifierKeyCode = nil
                    return
                }

                let primaryMask: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
                let mods = evFlags.intersection(primaryMask)
                let code = evKeyCode
                let targetFlag = Self.modifierFlag(forKeyCode: targetCode)

                if code == targetCode, let flag = targetFlag, mods == flag {
                    self.globalPendingModifierKeyCode = code
                } else if code == targetCode, mods.isEmpty, self.globalPendingModifierKeyCode == code {
                    self.globalPendingModifierKeyCode = nil
                    let now = ProcessInfo.processInfo.systemUptime
                    guard (now - self.lastHandledModifierAcceptUptime) > 0.08 else { return }
                    let curMode = self.engine.currentSnapshot.mode
                    guard let client = self.activeClient,
                          (curMode == .nextPredict || curMode == .composing) else { return }
                    self.lastHandledModifierAcceptUptime = now
                    let action = self.engine.handle(.acceptRecommend)
                    self.apply(action: action, to: client)
                } else {
                    self.globalPendingModifierKeyCode = nil
                }
            }
        }
    }

    static func modifierFlag(forKeyCode keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch Int(keyCode) {
        case kVK_Shift, kVK_RightShift: return .shift
        case kVK_Command, kVK_RightCommand: return .command
        case kVK_Option, kVK_RightOption: return .option
        case kVK_Control, kVK_RightControl: return .control
        default: return nil
        }
    }

    private func observeCrossProcessSettings() {
        DistributedNotificationCenter.default().addObserver(
            forName: InputEngine.settingsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let sender = note.object as? String, sender == Bundle.main.bundleIdentifier {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.engine.reloadSettingsFromDisk()
                self.syncMarkedTextAndPanels(snapshot: self.engine.currentSnapshot)
            }
        }
    }

    private func wireCallbacks() {
        engine.onStateChanged = { [weak self] snapshot in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncMarkedTextAndPanels(snapshot: snapshot)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.syncMarkedTextAndPanels(snapshot: snapshot)
                }
            }
        }

        candidatePanel.viewModel.onSelectPageOffset = { [weak self] offset in
            guard let self else { return }
            let action = self.engine.selectCandidateOnCurrentPage(pageOffset: offset)
            self.apply(action: action, to: self.activeClient)
        }
        candidatePanel.viewModel.onDeletePageOffset = { [weak self] offset in
            guard let self else { return }
            if let deleted = self.engine.deleteCandidateOnCurrentPage(pageOffset: offset) {
                self.candidatePanel.showFeedback("已删除「\(deleted)」")
                if self.preferencesWindow.isVisible {
                    self.preferencesWindow.sync(
                        settings: self.engine.settings,
                        snapshot: self.engine.currentSnapshot,
                        userDBStats: self.engine.lexicon.userDBStats(),
                        accessibilityAuthorized: WindowContextReader.isAccessibilityAuthorized()
                    )
                }
            }
        }
        candidatePanel.viewModel.onPreviousPage = { [weak self] in
            self?.engine.previousPage()
        }
        candidatePanel.viewModel.onNextPage = { [weak self] in
            self?.engine.nextPage()
        }
        candidatePanel.viewModel.onDismiss = { [weak self] in
            self?.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: self?.engine.isComposing ?? false)
        }
        candidatePanel.viewModel.onAutoHidden = { [weak self] in
            self?.stopCaretDriftWatcher()
            self?.engine.markPanelAutoHidden()
        }

        statusBarPanel.viewModel.onToggleChinese = { [weak self] in
            self?.engine.toggleChineseMode()
        }
        statusBarPanel.viewModel.onToggleScheme = { [weak self] in
            self?.engine.toggleScheme()
        }
        statusBarPanel.viewModel.onTogglePunctuation = { [weak self] in
            self?.engine.togglePunctuationMode()
        }
        statusBarPanel.viewModel.onToggleLLM = { [weak self] in
            self?.engine.settings.enableLLMPrediction.toggle()
        }
        statusBarPanel.viewModel.onCyclePositionMode = { [weak self] in
            guard let self else { return }
            self.engine.settings.candidatePositionMode = self.engine.settings.candidatePositionMode.next()
        }
        statusBarPanel.viewModel.onClearContext = { [weak self] in
            self?.engine.clearCurrentTaskContext()
        }
        statusBarPanel.viewModel.onOpenSettings = { [weak self] in
            self?.showPreferences()
        }
        statusBarPanel.viewModel.onHideStatusBar = { [weak self] in
            self?.engine.settings.showFloatingStatusBar = false
        }

        preferencesWindow.onSettingsChanged = { [weak self] updated in
            self?.engine.settings = updated
        }
        preferencesWindow.onRefreshLLMStatus = { [weak self] in
            self?.ensureEventTapReady()
            self?.ensureBundledLLMDaemon()
            self?.engine.refreshLLMStatus()
        }
        preferencesWindow.onTrimLLMMemory = { [weak self] in
            self?.engine.trimLLMMemory()
        }
        preferencesWindow.onCompactUserDB = { [weak self] in
            guard let self else {
                return LexiconStore.UserDBStats(rowCount: 0, maxEntries: 20_000, dbFileBytes: 0, walFileBytes: 0, maxBytes: 20 * 1024 * 1024)
            }
            return self.engine.lexicon.compactUserDB()
        }
        preferencesWindow.onListUserWords = { [weak self] query in
            self?.engine.lexicon.listUserWords(search: query, limit: 250) ?? []
        }
        preferencesWindow.onDeleteUserWord = { [weak self] word, pinyin in
            guard let self else {
                return LexiconStore.UserDBStats(rowCount: 0, maxEntries: 20_000, dbFileBytes: 0, walFileBytes: 0, maxBytes: 20 * 1024 * 1024)
            }
            self.engine.lexicon.deleteUserWord(word: word, pinyin: pinyin)
            return self.engine.lexicon.userDBStats()
        }
        preferencesWindow.onPruneOneTimeWords = { [weak self] in
            guard let self else {
                let empty = LexiconStore.UserDBStats(rowCount: 0, maxEntries: 20_000, dbFileBytes: 0, walFileBytes: 0, maxBytes: 20 * 1024 * 1024)
                return (0, empty)
            }
            let removed = self.engine.lexicon.pruneLowFrequencyUserWords(maxCount: 1)
            return (removed, self.engine.lexicon.userDBStats())
        }
        preferencesWindow.onRefreshAccessibility = { [weak self] in
            self?.ensureEventTapReady()
            return WindowContextReader.isAccessibilityAuthorized()
        }
        preferencesWindow.onLoadTypingStats = { [weak self] granularity, limit in
            guard let self else { return .empty }
            self.engine.flushEnglishModeWordIfNeeded()
            return self.engine.typingStats.report(granularity: granularity, limit: limit)
        }
        preferencesWindow.onClearTypingStats = { [weak self] in
            self?.engine.typingStats.clearAll()
        }
    }

    func showPreferences(tab: Int? = nil) {
        dismissCandidatePanelForCursorDeparture(clearClientMarkedText: engine.isComposing)
        preferencesWindow.sync(
            settings: engine.settings,
            snapshot: engine.currentSnapshot,
            userDBStats: engine.lexicon.userDBStats(),
            accessibilityAuthorized: WindowContextReader.isAccessibilityAuthorized()
        )
        preferencesWindow.show(tab: tab)
    }

    /// Asynchronously inspect the active window & chat area via macOS Accessibility (off main thread,
    /// strictly skipping password fields, blocked apps, and scrubbing secrets). Never pops up UI.
    func refreshWindowContext(
        for client: any IMKTextInput & NSObjectProtocol,
        hasIMKitText: Bool,
        force: Bool = false
    ) {
        let bundleId = client.bundleIdentifier() ?? ""
        guard !bundleId.isEmpty else { return }

        if WindowContextReader.isSystemSecureInputActive() || SensitiveTextRedactor.isBlockedApplication(bundleId: bundleId) {
            engine.setSecureFieldActive(true)
            return
        }

        let settings = engine.settings
        guard settings.enableWindowContextReading else { return }

        // Resolve PID of the frontmost app matching bundleId (or current frontmost app)
        let frontApp = NSWorkspace.shared.frontmostApplication
        let pid: pid_t
        if let frontApp, frontApp.bundleIdentifier == bundleId {
            pid = frontApp.processIdentifier
        } else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            pid = running.processIdentifier
        } else if let frontApp {
            pid = frontApp.processIdentifier
        } else {
            return
        }

        windowContextReader.readContextAsync(
            bundleId: bundleId,
            pid: pid,
            includeChatArea: settings.includeChatAreaContext,
            maxInputChars: settings.maxContextChars,
            maxChatChars: 320,
            force: force
        ) { [weak self] snapshot in
            guard let snapshot else { return }
            Task { @MainActor [weak self] in
                self?.engine.applyWindowContext(snapshot, hasIMKitSurroundingText: hasIMKitText)
            }
        }
    }

    func apply(action: KeyAction, to client: (any IMKTextInput & NSObjectProtocol)?) {
        switch action {
        case .commit(let text):
            // Cancel any deferred empty-mark clear from `syncMarkedTextAndPanels` (same event turn).
            // Compliant clients replace the active marked range via `insertText`; sending
            // `setMarkedText("")` *before* insert makes Youdao Dict's WKWebView cancel composition
            // and drop the subsequent insertion.
            markedClearGeneration &+= 1
            let replacement: NSRange
            if let client, hasMarkedTextInClient {
                let marked = client.markedRange()
                replacement = (marked.location != NSNotFound && marked.length > 0)
                    ? marked
                    : NSRange(location: NSNotFound, length: NSNotFound)
            } else {
                replacement = NSRange(location: NSNotFound, length: NSNotFound)
            }
            hasMarkedTextInClient = false
            lastMarkedTextSent = ""
            client?.insertText(text, replacementRange: replacement)
        case .handled, .passThrough:
            break
        }
    }

    func syncMarkedTextAndPanels(snapshot: InputStateSnapshot) {
        let wasComposing = hasMarkedTextInClient
        if let client = activeClient {
            if snapshot.mode == .composing {
                let marked = snapshot.preeditDisplay
                // Skip redundant cross-process setMarkedText IPC when preedit text didn't change (e.g. LLM rerank callback!)
                if !hasMarkedTextInClient || marked != lastMarkedTextSent {
                    markedClearGeneration &+= 1
                    let attrs: [NSAttributedString.Key: Any] = [
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .markedClauseSegment: 0
                    ]
                    let attrStr = NSAttributedString(string: marked, attributes: attrs)
                    client.setMarkedText(
                        attrStr,
                        selectionRange: NSRange(location: marked.utf16.count, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                    )
                    hasMarkedTextInClient = true
                    lastMarkedTextSent = marked
                }
            } else if hasMarkedTextInClient {
                // Defer empty-mark clear to the next main-queue turn. `finalizeCommit` → `emitState`
                // runs *before* the controller's `.commit` → `insertText`. Synchronous
                // `setMarkedText("")` here races WKWebView (Youdao) into cancelling composition.
                // If `apply(.commit)` runs in this same turn it bumps `markedClearGeneration` and
                // this deferred clear becomes a no-op; Escape / click-away still clear on the next turn.
                let clearGen = markedClearGeneration &+ 1
                markedClearGeneration = clearGen
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.markedClearGeneration == clearGen,
                          self.hasMarkedTextInClient,
                          let liveClient = self.activeClient else { return }
                    self.hasMarkedTextInClient = false
                    self.lastMarkedTextSent = ""
                    liveClient.setMarkedText(
                        "",
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                    )
                }
            }

            if snapshot.mode == .hidden || snapshot.candidates.isEmpty {
                candidatePanel.hide()
                stopCaretDriftWatcher()
            } else {
                let panelWasVisible = candidatePanel.isVisible
                let modeChanged = (anchorMode != snapshot.mode)
                // Mid-word keystrokes reuse the cached caret rect at marked index 0 instead of stalling
                // on a synchronous cross-process client.attributes(...) XPC call for every single letter!
                let reuseCachedCaret = wasComposing && snapshot.mode == .composing && isValidScreenCaretRect(lastValidCaretRect)
                let caretRect = reuseCachedCaret
                    ? lastValidCaretRect
                    : resolveCaretRect(for: client, isComposing: snapshot.mode == .composing)
                candidatePanel.update(snapshot: snapshot, settings: engine.settings, anchorRect: caretRect)

                if !panelWasVisible || modeChanged {
                    captureCaretAnchorAndStartWatcher(client: client, mode: snapshot.mode, caretRect: caretRect)
                } else if snapshot.mode == .composing && !anchorHadMarkedRange {
                    let mr = client.markedRange()
                    if mr.location != NSNotFound && mr.length > 0 {
                        anchorHadMarkedRange = true
                    }
                }
            }
        } else {
            hasMarkedTextInClient = false
            lastMarkedTextSent = ""
            candidatePanel.hide()
            stopCaretDriftWatcher()
        }

        // Keep event tap filter state in lock-step with activeClient & panelMode
        acceptKeyEventTap?.updateState(
            hasActiveClient: activeClient != nil,
            panelMode: snapshot.mode,
            settings: engine.settings
        )

        // Only redraw floating status bar when status-bar-visible state actually changed
        let s = engine.settings
        let statusSig = "\(snapshot.isChineseMode)|\(snapshot.scheme.rawValue)|\(snapshot.isFullWidthPunctuation)|\(snapshot.taskContextLength)|\(snapshot.llmStatus.connected)|\(s.showFloatingStatusBar)|\(s.candidatePositionMode.rawValue)|\(s.theme.rawValue)|\(s.useFrostedGlass)|\(Int(round(s.candidateOpacity * 100)))|\(s.enableLLMPrediction)"
        if statusSig != lastStatusBarSignature {
            lastStatusBarSignature = statusSig
            statusBarPanel.update(snapshot: snapshot, settings: s)
        }

        if preferencesWindow.isVisible {
            preferencesWindow.sync(
                settings: s,
                snapshot: snapshot,
                accessibilityAuthorized: WindowContextReader.isAccessibilityAuthorized()
            )
        }
    }

    func resetCaretCache(for bundleId: String) {
        if lastCaretBundleId != bundleId {
            lastCaretBundleId = bundleId
            lastValidCaretRect = .zero
        }
    }

    /// Queries the live screen-space caret rect directly from `client` WITHOUT falling back to `lastValidCaretRect`.
    private func queryLiveCaretRect(for client: any IMKTextInput & NSObjectProtocol, isComposing: Bool) -> NSRect {
        var lineRect = NSRect.zero
        if isComposing {
            _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
        } else {
            let sel = client.selectedRange()
            if sel.location != NSNotFound {
                _ = client.attributes(forCharacterIndex: sel.location, lineHeightRectangle: &lineRect)
            }
            if !isValidScreenCaretRect(lineRect) {
                _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
            }
        }
        return lineRect
    }

    /// Reliably resolves screen-space caret rect without jumping to the mouse pointer
    /// when Electron/Chrome/WeChat apps return empty rects during non-composing states.
    func resolveCaretRect(for client: any IMKTextInput & NSObjectProtocol, isComposing: Bool) -> NSRect {
        let bundleId = client.bundleIdentifier() ?? ""
        if bundleId != lastCaretBundleId {
            lastCaretBundleId = bundleId
            lastValidCaretRect = .zero
        }

        var lineRect = queryLiveCaretRect(for: client, isComposing: isComposing)

        if isValidScreenCaretRect(lineRect) {
            if lineRect.height < 12 {
                lineRect.size.height = 18
            }
            lastValidCaretRect = lineRect
            return lineRect
        }

        // Reuse the last known valid caret rect from this app (prevents teleporting onto mouse pointer after commit!)
        if isValidScreenCaretRect(lastValidCaretRect) {
            return lastValidCaretRect
        }

        // Return .zero so SogouCandidatePanelController gracefully docks at screen bottom center
        // rather than blocking whatever the user's mouse cursor happens to be pointing at.
        return .zero
    }

    private func isValidScreenCaretRect(_ rect: NSRect) -> Bool {
        guard rect.origin != .zero, rect.size.height > 0 || rect.size.width > 0 else { return false }
        return NSScreen.screens.contains { $0.frame.insetBy(dx: -20, dy: -20).contains(rect.origin) }
    }
}

final class IMAppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let connectionName = Bundle.main.infoDictionary?["InputMethodConnectionName"] as? String
            ?? "SmartPinyin_Connection"
        let bundleId = Bundle.main.bundleIdentifier ?? "com.smartpinyin.inputmethod.SmartPinyin"
        server = IMKServer(name: connectionName, bundleIdentifier: bundleId)
        _ = IMRuntime.shared
        NSLog("[SmartPinyinIM] IMKServer started: connection=%@, bundle=%@", connectionName, bundleId)
    }
}

// Entry point for macOS InputMethodKit executable
let app = NSApplication.shared
let delegate = IMAppDelegate()
app.delegate = delegate
app.run()
