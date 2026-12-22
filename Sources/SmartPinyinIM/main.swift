import AppKit
import Carbon
import InputMethodKit
import SmartPinyinCore
import SmartPinyinUI

/// Native macOS top menu-bar mode indicator (`中` / `En`) shown ONLY while SmartChinesePinyin is active.
/// Keeps SmartChinesePinyin merged as a single system input method (same architecture as Sogou for macOS)
/// while providing instant, app-independent Chinese/English mode feedback in the MacBook menu bar.
@MainActor
final class MenuBarModeIndicator: NSObject {
    private var statusItem: NSStatusItem?
    private let zhIcon: NSImage?
    private let enIcon: NSImage?
    private var isVisible: Bool = false
    private var isChineseMode: Bool = true

    var onToggleChineseMode: (() -> Void)?
    var onSelectScheme: ((PinyinScheme) -> Void)?
    var onShowPreferences: (() -> Void)?
    var currentSchemeProvider: (() -> PinyinScheme)?

    override init() {
        self.zhIcon = Self.loadTemplateIcon(named: "SmartPinyinZhIcon")
        self.enIcon = Self.loadTemplateIcon(named: "SmartPinyinEnIcon")
        super.init()
    }

    private static func loadTemplateIcon(named name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "tiff"),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = true
        return img
    }

    private func ensureStatusItem() -> NSStatusItem {
        if let existing = statusItem {
            return existing
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(handleButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        applyVisuals(to: item)
        return item
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible {
            let item = ensureStatusItem()
            item.isVisible = true
            applyVisuals(to: item)
        } else {
            statusItem?.isVisible = false
        }
    }

    func update(isChineseMode: Bool) {
        self.isChineseMode = isChineseMode
        guard isVisible, let item = statusItem else { return }
        applyVisuals(to: item)
    }

    private func applyVisuals(to item: NSStatusItem) {
        guard let button = item.button else { return }
        let icon = isChineseMode ? zhIcon : enIcon
        if let icon {
            button.image = icon
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button.image = nil
            button.title = isChineseMode ? "中" : "En"
        }
        button.toolTip = isChineseMode
            ? "SmartChinesePinyin · 中文模式（单击或双击 ⌘ 切换英文）"
            : "SmartChinesePinyin · 英文模式（单击或双击 ⌘ 切换中文）"
    }

    @objc private func handleButtonClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            onToggleChineseMode?()
            return
        }
        let isContextMenu = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        if isContextMenu, let button = statusItem?.button {
            let menu = buildContextMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        } else {
            onToggleChineseMode?()
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "SmartChinesePinyin")
        let toggleTitle = isChineseMode ? "切换到英文模式（双击 ⌘）" : "切换到中文模式（双击 ⌘）"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggleMode(_:)), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())

        let scheme = currentSchemeProvider?() ?? .fullPinyin
        let fullItem = NSMenuItem(title: "全拼模式", action: #selector(menuSelectFullPinyin(_:)), keyEquivalent: "")
        fullItem.target = self
        fullItem.state = (scheme == .fullPinyin) ? .on : .off
        menu.addItem(fullItem)

        let xiaoheItem = NSMenuItem(title: "小鹤双拼模式", action: #selector(menuSelectXiaohe(_:)), keyEquivalent: "")
        xiaoheItem.target = self
        xiaoheItem.state = (scheme == .xiaohe) ? .on : .off
        menu.addItem(xiaoheItem)
        menu.addItem(.separator())

        let prefItem = NSMenuItem(title: "偏好设置...", action: #selector(menuShowPreferences(_:)), keyEquivalent: "")
        prefItem.target = self
        menu.addItem(prefItem)
        return menu
    }

    @objc private func menuToggleMode(_ sender: Any?) { onToggleChineseMode?() }
    @objc private func menuSelectFullPinyin(_ sender: Any?) { onSelectScheme?(.fullPinyin) }
    @objc private func menuSelectXiaohe(_ sender: Any?) { onSelectScheme?(.xiaohe) }
    @objc private func menuShowPreferences(_ sender: Any?) { onShowPreferences?() }
}

/// Shared runtime owned by the macOS InputMethodKit server process.
@MainActor
final class IMRuntime {
    static let shared = IMRuntime()
    static let chineseInputModeID = "com.smartpinyin.inputmethod.SmartPinyin.hans"
    static let imBundleID = "com.smartpinyin.inputmethod.SmartPinyin"

    let engine: InputEngine
    let candidatePanel: SogouCandidatePanelController
    let statusBarPanel: SogouStatusBarPanelController
    let menuBarIndicator: MenuBarModeIndicator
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
    let modifierTapDetector = ModifierTapDetector(maxTapDuration: 0.40, dedupWindow: 0.04, doubleTapInterval: 0.45)
    private var acceptKeyEventTap: AcceptKeyEventTap?
    private var pendingModifierAcceptWorkItem: DispatchWorkItem?
    private var pendingModifierAcceptGeneration: UInt64 = 0
    private var cursorContextSyncWorkItem: DispatchWorkItem?
    private var cursorContextSyncGeneration: UInt64 = 0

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
        self.menuBarIndicator = MenuBarModeIndicator()
        self.preferencesWindow = PreferencesWindowController(
            settings: engine.settings,
            snapshot: engine.currentSnapshot
        )

        wireCallbacks()
        observeCrossProcessSettings()
        observeWorkspaceFocusChanges()
        observeSelectedInputSourceChanges()
        installModifierAcceptFallbackMonitor()
        installAcceptKeyEventTap()
        ensureBundledLLMDaemon()
        engine.refreshLLMStatus()
        DispatchQueue.main.async { [weak self] in
            self?.refreshMenuBarModeIndicatorVisibility()
        }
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
        cancelPendingModifierAccept()
        cancelPendingCursorContextSync()
        stopCaretDriftWatcher()
        markedClearGeneration &+= 1
        modifierTapDetector.resetPending()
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

    /// Commits any active composition cleanly to `targetClient` (defaulting to `activeClient`)
    /// when focus leaves the current input box (clicking away, Cmd+Tab, switching tabs/spaces/clients,
    /// or `deactivateServer`/`commitComposition`), WITHOUT popping up an idle AI recommendation bar.
    /// Idempotent: once committed, `engine.isComposing` is `false` so subsequent IMKit callbacks never double-insert.
    func commitCompositionAndDismissForFocusDeparture(
        client targetClient: (any IMKTextInput & NSObjectProtocol)? = nil
    ) {
        stopCaretDriftWatcher()
        engine.resetImmediateAutoSpaceBoundary()
        let resolvedClient = targetClient ?? activeClient
        if engine.isComposing {
            let action = engine.commitCurrentCompositionWithoutNextPredict()
            apply(action: action, to: resolvedClient)
        } else {
            let snap = engine.currentSnapshot
            if snap.mode != .hidden || snap.llmStatus.isPredicting || !snap.autoRecommendations.isEmpty {
                engine.dismissPanel()
            }
        }
        lastValidCaretRect = .zero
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
        // Reuse the already-resolved `caretRect` instead of issuing duplicate synchronous XPC round-trips
        // (`attributes` + `selectedRange` + `markedRange`) right on Keystroke #1!
        anchorCaretRect = isValidScreenCaretRect(caretRect) ? caretRect : .zero
        anchorSelectedRange = NSRange(location: NSNotFound, length: 0)
        panelOpenedUptime = ProcessInfo.processInfo.systemUptime
        anchorAXId = 0
        anchorHadMarkedRange = false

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
                if self.anchorMode == .composing {
                    let mr = curClient.markedRange()
                    self.anchorHadMarkedRange = (mr.location != NSNotFound && mr.length > 0)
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
            let timer = Timer(timeInterval: 0.30, repeats: true) { [weak self] _ in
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
            commitCompositionAndDismissForFocusDeparture()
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
        // Skip synchronous cross-process `attributes(...)` IPC while the user is actively typing so the drift
        // watcher NEVER contends with live keystrokes on busy Electron/Chromium renderers!
        let activelyTypingNow = (snap.mode == .composing && allowTypingGrace && (now - lastTypingActivityUptime) < 0.45)
        let liveRect = activelyTypingNow ? .zero : queryLiveCaretRect(for: client, isComposing: snap.mode == .composing)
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
                        commitCompositionAndDismissForFocusDeparture()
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
                    self.commitCompositionAndDismissForFocusDeparture()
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
                        self.commitCompositionAndDismissForFocusDeparture()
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
                    self.commitCompositionAndDismissForFocusDeparture()
                }
            }
        }
        workspaceObservers = [appObs, spaceObs]
    }

    func noteModifierDisqualifyingActivity(
        at time: TimeInterval = ProcessInfo.processInfo.systemUptime,
        eventTimestamp: TimeInterval = 0
    ) {
        cancelPendingModifierAccept()
        modifierTapDetector.noteDisqualifyingActivity(at: time, eventTimestamp: eventTimestamp)
    }

    func cancelPendingModifierAccept() {
        pendingModifierAcceptGeneration &+= 1
        pendingModifierAcceptWorkItem?.cancel()
        pendingModifierAcceptWorkItem = nil
    }

    func cancelPendingCursorContextSync() {
        cursorContextSyncGeneration &+= 1
        cursorContextSyncWorkItem?.cancel()
        cursorContextSyncWorkItem = nil
    }

    /// Best-effort read of text preceding the caret from the host application via IMKit.
    @discardableResult
    func pullSurroundingContextIfAvailable(
        from client: any IMKTextInput & NSObjectProtocol,
        triggerAutoRecommend: Bool = false,
        allowZeroReset: Bool = false
    ) -> Bool {
        guard !WindowContextReader.isSystemSecureInputActive() else {
            engine.setSecureFieldActive(true)
            return false
        }
        let sel = client.selectedRange()
        guard sel.location != NSNotFound else { return false }
        if sel.location == 0 {
            // Chrome / Electron / Cursor / ChatGPT / Lark / Obsidian routinely report `{0, 0}`
            // even when text exists before the caret; fall back to AX instead of wiping context!
            if allowZeroReset,
               let afterCaret = client.attributedSubstring(from: NSRange(location: 0, length: 1)),
               !afterCaret.string.isEmpty {
                engine.resetImmediateAutoSpaceBoundary()
            }
            return false
        }
        let readLen = min(sel.location, engine.settings.maxContextChars)
        let range = NSRange(location: sel.location - readLen, length: readLen)
        if let attr = client.attributedSubstring(from: range), !attr.string.isEmpty {
            let safe = SensitiveTextRedactor.redactPreservingBoundary(attr.string)
            // Feed LLM context & rollback reconciliation without overriding `immediateAutoSpaceTail`
            // after a click / focus change / cursor jump (prevents spurious leading spaces in Obsidian headers!).
            engine.syncSurroundingPrefix(
                safe,
                triggerAutoRecommend: triggerAutoRecommend,
                updateAutoSpaceBoundary: false
            )
            return true
        }
        return false
    }

    /// Silently re-reads surrounding text & active chat pane after the user clicks into a conversation
    /// or navigates the cursor (arrows / Home / End), updating `前文 N字` and warming the LLM KV cache
    /// BEFORE the first keystroke — without ever popping up the candidate/recommendation UI!
    func scheduleSilentContextSyncAfterCursorMove(delay: TimeInterval = 0.11) {
        cancelPendingCursorContextSync()
        guard !NSApp.isActive else { return }
        let gen = cursorContextSyncGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.cursorContextSyncGeneration == gen,
                  !self.engine.isComposing,
                  !NSApp.isActive,
                  let client = self.activeClient else { return }
            self.cursorContextSyncWorkItem = nil
            if WindowContextReader.isSystemSecureInputActive() {
                self.engine.setSecureFieldActive(true)
                return
            }
            let gotIMKit = self.pullSurroundingContextIfAvailable(from: client, triggerAutoRecommend: false)
            self.refreshWindowContext(for: client, hasIMKitText: gotIMKit, force: true)
        }
        cursorContextSyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// If a single-tap Command AI-accept is waiting briefly to disambiguate from a double-Command toggle,
    /// commit it immediately when the user resumes typing a normal character.
    func flushPendingModifierAcceptIfNeeded(client: (any IMKTextInput & NSObjectProtocol)?) {
        guard pendingModifierAcceptWorkItem != nil else { return }
        cancelPendingModifierAccept()
        let curMode = engine.currentSnapshot.mode
        guard curMode == .nextPredict || curMode == .composing else { return }
        let targetClient = client ?? activeClient
        let action = engine.handle(.acceptRecommend)
        apply(action: action, to: targetClient)
    }

    func isCurrentKeyboardInputSourceSmartPinyin() -> Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return false
        }
        if let rawBundle = TISGetInputSourceProperty(current, kTISPropertyBundleID) {
            let bid = Unmanaged<CFString>.fromOpaque(rawBundle).takeUnretainedValue() as String
            if bid == Self.imBundleID { return true }
        }
        if let rawID = TISGetInputSourceProperty(current, kTISPropertyInputSourceID) {
            let sid = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
            if sid.hasPrefix(Self.imBundleID) { return true }
        }
        return false
    }

    private func observeSelectedInputSourceChanges() {
        let name = Notification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String)
        DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMenuBarModeIndicatorVisibility()
            }
        }
    }

    func refreshMenuBarModeIndicatorVisibility(forceVisible: Bool = false) {
        let active = forceVisible || isCurrentKeyboardInputSourceSmartPinyin()
        menuBarIndicator.update(isChineseMode: engine.isChineseMode)
        menuBarIndicator.setVisible(active)
    }

    func syncMenuBarModeIndicator(isChineseMode: Bool) {
        menuBarIndicator.update(isChineseMode: isChineseMode)
    }

    /// Unified handler for modifier `flagsChanged` events from `SmartPinyinController` and the global fallback monitor.
    /// Returns `true` if a standalone modifier tap was consumed as an IME action.
    @discardableResult
    func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        eventTimestamp: TimeInterval,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        client: (any IMKTextInput & NSObjectProtocol)?,
        fromGlobalMonitor: Bool = false
    ) -> Bool {
        let primaryMods = Self.primaryModifierMask(from: modifierFlags)
        // Any new modifier press while a single-tap Command accept is waiting immediately cancels
        // the deferred accept so a 2nd Command tap cleanly becomes a double-⌘ mode toggle (or Cmd+key chord).
        if !primaryMods.isEmpty && pendingModifierAcceptWorkItem != nil {
            cancelPendingModifierAccept()
        }
        let tappedCode = modifierTapDetector.handleFlagsChanged(
            keyCode: keyCode,
            activeModifiers: primaryMods,
            time: now,
            eventTimestamp: eventTimestamp,
            externalDisqualifyingTime: acceptKeyEventTap?.lastHardwareKeyDownUptime ?? 0,
            anyMouseButtonPressed: NSEvent.pressedMouseButtons != 0
        )
        guard let tappedCode else { return false }

        let targetClient = client ?? activeClient
        if fromGlobalMonitor && (targetClient == nil || NSApp.isActive) {
            return false
        }

        let settings = engine.settings
        let curMode = engine.currentSnapshot.mode
        let isCommandTap = (tappedCode == UInt16(kVK_Command) || tappedCode == UInt16(kVK_RightCommand))
        let matchesModifierAccept = settings.effectiveAcceptKeyIsModifier
            && settings.effectiveAcceptKeyCode == tappedCode
            && (curMode == .nextPredict || curMode == .composing)

        if isCommandTap {
            if modifierTapDetector.consumeDoubleCommandTap(at: now, eventTimestamp: eventTimestamp) {
                cancelPendingModifierAccept()
                let action = engine.handle(.shiftTap)
                apply(action: action, to: targetClient)
                return true
            }
            // Disambiguate single-tap Command (accept recommendation) from double-tap Command (toggle 中/En):
            // wait briefly (0.24s) for a 2nd Command press down before committing the single-tap accept.
            if matchesModifierAccept {
                cancelPendingModifierAccept()
                let gen = pendingModifierAcceptGeneration
                let work = DispatchWorkItem { [weak self, weak targetClient] in
                    guard let self, self.pendingModifierAcceptGeneration == gen else { return }
                    self.pendingModifierAcceptWorkItem = nil
                    let liveMode = self.engine.currentSnapshot.mode
                    guard liveMode == .nextPredict || liveMode == .composing else { return }
                    let action = self.engine.handle(.acceptRecommend)
                    self.apply(action: action, to: targetClient ?? self.activeClient)
                }
                pendingModifierAcceptWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
                return true
            }
            return false
        }

        if matchesModifierAccept {
            modifierTapDetector.noteDisqualifyingActivity(at: now, eventTimestamp: eventTimestamp)
            let action = engine.handle(.acceptRecommend)
            apply(action: action, to: targetClient)
            return true
        }
        return false
    }

    /// Global monitor for:
    /// 1. Mouse click/drag/scroll & keyDown disqualification so Shift+Select / Shift+Click / Shift+Drag never toggle 中/En.
    /// 2. Standalone modifier fallback (accept keys & Shift when `AcceptKeyEventTap` provides full keyDown visibility).
    /// 3. Immediate cursor-departure dismissal on mouse clicks or scrolling outside our floating panels!
    private func installModifierAcceptFallbackMonitor() {
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [
                .flagsChanged, .keyDown,
                .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                .scrollWheel
            ]
        ) { [weak self] event in
            let evType = event.type
            // CRITICAL: AppKit throws NSInternalInconsistencyException if `keyCode` is accessed on mouse/scroll events!
            let evKeyCode: UInt16 = (evType == .flagsChanged || evType == .keyDown) ? event.keyCode : 0
            let evFlags = event.modifierFlags
            let evTimestamp = event.timestamp
            let now = ProcessInfo.processInfo.systemUptime
            let scrollDX = (evType == .scrollWheel) ? abs(event.scrollingDeltaX) : 0
            let scrollDY = (evType == .scrollWheel) ? abs(event.scrollingDeltaY) : 0
            let mouseLoc = NSEvent.mouseLocation

            let handleOnMain: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if evType != .flagsChanged {
                    // Any normal key press, mouse click, drag, or scroll immediately disqualifies a pending Shift/modifier tap!
                    self.noteModifierDisqualifyingActivity(at: now, eventTimestamp: evTimestamp)

                    // After a left-click finishes outside our panels, silently refresh surrounding text & chat pane
                    // so switching conversations or placing the cursor mid-paragraph loads context immediately!
                    if evType == .leftMouseUp {
                        guard !self.candidatePanel.containsScreenPoint(mouseLoc),
                              !self.statusBarPanel.containsScreenPoint(mouseLoc) else {
                            return
                        }
                        self.windowContextReader.invalidateThrottle()
                        self.scheduleSilentContextSyncAfterCursorMove(delay: 0.12)
                        return
                    }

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
                            // Commit immediately to the original client's active markedRange BEFORE Electron/Chromium
                            // finishes moving focus to the clicked target (idempotent if host also calls `commitComposition`).
                            self.commitCompositionAndDismissForFocusDeparture()
                        }
                        if evType == .leftMouseDown {
                            self.scheduleSilentContextSyncAfterCursorMove(delay: 0.16)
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

                // Only process global `.flagsChanged` fallback when `AcceptKeyEventTap` is installed (guaranteeing
                // full hardware `.keyDown` visibility so Shift+A / Shift+Arrow can NEVER be misclassified as a tap!).
                guard self.acceptKeyEventTap?.isInstalled == true,
                      self.activeClient != nil,
                      !NSApp.isActive else { return }
                self.handleFlagsChanged(
                    keyCode: evKeyCode,
                    modifierFlags: evFlags,
                    eventTimestamp: evTimestamp,
                    now: now,
                    client: self.activeClient,
                    fromGlobalMonitor: true
                )
            }

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    handleOnMain()
                }
            } else {
                Task { @MainActor in
                    handleOnMain()
                }
            }
        }
    }

    static func primaryModifierMask(from flags: NSEvent.ModifierFlags) -> PrimaryModifierMask {
        var out: PrimaryModifierMask = []
        if flags.contains(.shift) { out.insert(.shift) }
        if flags.contains(.control) { out.insert(.control) }
        if flags.contains(.option) { out.insert(.option) }
        if flags.contains(.command) { out.insert(.command) }
        return out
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
        menuBarIndicator.onToggleChineseMode = { [weak self] in
            self?.engine.toggleChineseMode()
        }
        menuBarIndicator.onSelectScheme = { [weak self] scheme in
            self?.engine.setScheme(scheme)
        }
        menuBarIndicator.onShowPreferences = { [weak self] in
            self?.showPreferences(tab: 0)
        }
        menuBarIndicator.currentSchemeProvider = { [weak self] in
            self?.engine.settings.scheme ?? .fullPinyin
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
        preferencesWindow.onSwitchLLMModel = { [weak self] modelName in
            self?.engine.switchLLMModel(to: modelName)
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
        guard !bundleId.isEmpty, bundleId != Self.imBundleID, !NSApp.isActive else { return }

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
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return }

        let startedEditGen = engine.userEditGeneration
        windowContextReader.readContextAsync(
            bundleId: bundleId,
            pid: pid,
            includeChatArea: settings.includeChatAreaContext,
            maxInputChars: settings.maxContextChars,
            maxChatChars: 420,
            force: force
        ) { [weak self] snapshot in
            guard let snapshot else { return }
            Task { @MainActor [weak self] in
                self?.engine.applyWindowContext(
                    snapshot,
                    hasIMKitSurroundingText: hasIMKitText,
                    expectedEditGeneration: startedEditGen
                )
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

        // Keep macOS menu-bar mode indicator (`中` vs `En`) in lock-step with engine mode
        syncMenuBarModeIndicator(isChineseMode: snapshot.isChineseMode)

        // Only redraw floating status bar when status-bar-visible state actually changed
        let s = engine.settings
        let statusSig = "\(snapshot.isChineseMode)|\(snapshot.scheme.rawValue)|\(snapshot.isFullWidthPunctuation)|\(snapshot.taskContextLength)|\(snapshot.llmContextLength)|\(snapshot.llmStatus.connected)|\(s.showFloatingStatusBar)|\(s.candidatePositionMode.rawValue)|\(s.theme.rawValue)|\(s.useFrostedGlass)|\(Int(round(s.candidateOpacity * 100)))|\(s.enableLLMPrediction)"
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
app.setActivationPolicy(.accessory)
let delegate = IMAppDelegate()
app.delegate = delegate
app.run()
