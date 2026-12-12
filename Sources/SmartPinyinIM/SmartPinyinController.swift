import AppKit
import Carbon
import InputMethodKit
import SmartPinyinCore
import SmartPinyinUI

/// macOS `IMKInputController` bridging system-wide keyboard events into `SmartPinyinCore.InputEngine`.
@objc(SmartPinyinController)
final class SmartPinyinController: IMKInputController {
    /// Tracks a modifier key pressed alone (without any other key) so we can detect clean standalone taps
    /// for Shift (中/En toggle) and custom modifier accept keys (e.g. Right ⌘, Left ⌘, Right ⌥, Right ⇧).
    private var pendingModifierTapKeyCode: UInt16? = nil

    override func recognizedEvents(_ sender: Any!) -> Int {
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        return Int(mask.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            // Reload settings quietly without triggering redundant auto-recommend bursts
            runtime.engine.reloadSettingsFromDisk()
            if !runtime.engine.currentSnapshot.llmStatus.connected {
                runtime.ensureBundledLLMDaemon()
            }
            runtime.engine.refreshLLMStatus()

            if let textClient = sender as? (any IMKTextInput & NSObjectProtocol) {
                // If focus transferred to a new text client while an old candidate bar was open, dismiss it immediately!
                if let prev = runtime.activeClient, prev !== textClient {
                    runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: runtime.engine.isComposing)
                }
                runtime.activeClient = textClient
                runtime.ensureEventTapReady()
                let bundleId = textClient.bundleIdentifier() ?? "unknown.app"
                NSLog("[SmartPinyinIM] activateServer client=%@", bundleId)
                runtime.resetCaretCache(for: bundleId)
                runtime.engine.activateTask(id: bundleId, title: bundleId)
                // Only sync surrounding text silently — never pop up candidate/recommend dialog on click or focus!
                let gotIMKit = pullSurroundingContextIfAvailable(from: textClient, into: runtime.engine, triggerAutoRecommend: false)
                runtime.refreshWindowContext(for: textClient, hasIMKitText: gotIMKit, force: true)
            }
            runtime.statusBarPanel.update(
                snapshot: runtime.engine.currentSnapshot,
                settings: runtime.engine.settings
            )
        }
    }

    override func deactivateServer(_ sender: Any!) {
        MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            if runtime.engine.isComposing {
                let raw = runtime.engine.currentSnapshot.committedPrefix + runtime.engine.currentSnapshot.rawInput
                runtime.engine.cancelComposition()
                // Use `apply(.commit)` so deferred empty-mark clear is cancelled and insertText
                // replaces composition atomically (same Youdao WKWebView race as Space/Enter commit).
                if let textClient = sender as? (any IMKTextInput & NSObjectProtocol), !raw.isEmpty {
                    runtime.apply(action: .commit(raw), to: textClient)
                }
            }
            runtime.engine.flushPendingLearningsIfSurvived()
            runtime.engine.resetImmediateAutoSpaceBoundary()
            runtime.candidatePanel.hide()
            runtime.statusBarPanel.hide()
            runtime.clearActiveClient()
        }
        super.deactivateServer(sender)
    }

    override func commitComposition(_ sender: Any!) {
        MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            guard runtime.engine.isComposing else {
                if runtime.engine.currentSnapshot.mode != .hidden {
                    runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                }
                return
            }
            // Host app forced composition to commit (e.g. clicking away or moving focus) —
            // commit cleanly WITHOUT triggering an idle AI recommendation at the old cursor!
            let action = runtime.engine.commitCurrentCompositionWithoutNextPredict()
            let client = (sender as? (any IMKTextInput & NSObjectProtocol)) ?? runtime.activeClient
            runtime.apply(action: action, to: client)
            runtime.candidatePanel.hide()
            runtime.stopCaretDriftWatcher()
        }
    }

    override func cancelComposition() {
        MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
        }
        super.cancelComposition()
    }

    override func didCommand(by aSelector: Selector!, client sender: Any!) -> Bool {
        guard let aSelector else { return false }
        return MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            let textClient = (sender as? (any IMKTextInput & NSObjectProtocol)) ?? runtime.activeClient
            let snap = runtime.engine.currentSnapshot
            let settings = runtime.engine.settings

            if aSelector == #selector(NSResponder.cancelOperation(_:)) {
                let action = runtime.engine.handle(.escape)
                runtime.candidatePanel.hide()
                return action != .passThrough
            }
            // Intercept Tab / Enter / RightArrow command selectors in native Cocoa apps so they
            // never leak into the host view as indentation or newline when accepting recommendations!
            if aSelector == #selector(NSResponder.insertTab(_:)) {
                if snap.mode == .composing || (snap.mode == .nextPredict && settings.recommendAcceptKey == .tab) {
                    let action = runtime.engine.handle(.tab)
                    runtime.apply(action: action, to: textClient)
                    return action != .passThrough
                }
            }
            if aSelector == #selector(NSResponder.insertNewline(_:))
                || aSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
                || aSelector == #selector(NSResponder.insertLineBreak(_:)) {
                if snap.mode == .composing || (snap.mode == .nextPredict && settings.recommendAcceptKey == .enter) {
                    let action = runtime.engine.handle(.enter)
                    runtime.apply(action: action, to: textClient)
                    return action != .passThrough
                }
                // Host inserted a newline directly via responder selector -> cursor is now at line start!
                runtime.engine.resetImmediateAutoSpaceBoundary()
                return false
            }
            if aSelector == #selector(NSResponder.moveRight(_:)) {
                if snap.mode == .nextPredict && settings.recommendAcceptKey == .rightArrow {
                    let action = runtime.engine.handle(.arrowRight)
                    runtime.apply(action: action, to: textClient)
                    return action != .passThrough
                }
            }
            let selName = NSStringFromSelector(aSelector)
            let isDestructiveDelete = selName == "deleteForward:"
                || selName == "deleteWordForward:"
                || selName == "deleteWordBackward:"
                || selName == "deleteToBeginningOfLine:"
                || selName == "deleteToEndOfLine:"
            let isCursorCommand = selName.hasPrefix("move")
                || selName.hasPrefix("scroll")
                || selName.hasPrefix("page")
                || selName.hasPrefix("select")
                || selName == "insertTab:"
            if isDestructiveDelete {
                runtime.engine.noteHostDestructiveEdit(.wordOrLineDelete)
                runtime.windowContextReader.invalidateThrottle(for: textClient?.bundleIdentifier())
            } else if isCursorCommand {
                runtime.engine.noteHostCursorMoved()
            }
            if isDestructiveDelete || isCursorCommand {
                runtime.engine.resetImmediateAutoSpaceBoundary()
                if snap.mode == .nextPredict || (!runtime.engine.isComposing && snap.llmStatus.isPredicting) {
                    runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: false)
                }
            }
            return false
        }
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event else { return false }

        return MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            let textClient = sender as? (any IMKTextInput & NSObjectProtocol)
            if let textClient {
                runtime.activeClient = textClient
            }

            // 1. Standalone modifier tap handling:
            //    - Accepts AI auto-recommendation when configured to a modifier key (e.g. Right ⌘ / Right ⌥ / Right ⇧)
            //    - Toggles Chinese / English mode on standalone Shift tap (classic Sogou behavior)
            if event.type == .flagsChanged {
                // Only inspect primary modifiers so Caps Lock / Fn / NumPad flags never break tap detection
                let primaryMask: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
                let mods = event.modifierFlags.intersection(primaryMask)
                let code = event.keyCode
                let expectedFlag = IMRuntime.modifierFlag(forKeyCode: code)

                if let flag = expectedFlag {
                    if mods == flag {
                        // Modifier pressed down cleanly with no other primary modifiers active
                        pendingModifierTapKeyCode = code
                    } else if mods.isEmpty && pendingModifierTapKeyCode == code {
                        // Standalone modifier tap released cleanly!
                        pendingModifierTapKeyCode = nil
                        let settings = runtime.engine.settings
                        let curMode = runtime.engine.currentSnapshot.mode
                        if settings.effectiveAcceptKeyIsModifier,
                           settings.effectiveAcceptKeyCode == code,
                           (curMode == .nextPredict || curMode == .composing) {
                            runtime.markModifierAcceptHandled()
                            let action = runtime.engine.handle(.acceptRecommend)
                            runtime.apply(action: action, to: textClient)
                            return true
                        }
                        if code == UInt16(kVK_Shift) || code == UInt16(kVK_RightShift) {
                            let action = runtime.engine.handle(.shiftTap)
                            runtime.apply(action: action, to: textClient)
                            return true
                        }
                    } else {
                        pendingModifierTapKeyCode = nil
                    }
                } else {
                    pendingModifierTapKeyCode = nil
                }
                return false
            }

            guard event.type == .keyDown else { return false }
            // Any regular keyDown cancels any pending modifier-only tap (so Right ⌘+C / ⌘+V work normally!)
            pendingModifierTapKeyCode = nil

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // Quick hotkeys: Ctrl+Shift+S toggles Full Pinyin / Xiaohe;
            // Ctrl+Shift+P cycles anti-occlusion position mode; Ctrl+Shift+K clears task context
            if mods.contains([.control, .shift]) {
                let ch = event.charactersIgnoringModifiers?.lowercased()
                if ch == "s" {
                    runtime.engine.toggleScheme()
                    return true
                }
                if ch == "p" {
                    runtime.engine.settings.candidatePositionMode = runtime.engine.settings.candidatePositionMode.next()
                    return true
                }
                if ch == "h" {
                    runtime.engine.settings.showFloatingStatusBar.toggle()
                    return true
                }
                if ch == "k" {
                    runtime.engine.clearCurrentTaskContext()
                    return true
                }
            }

            // Never hijack Command / Control / Option shortcuts (Cmd+Left, Ctrl+A, Opt+Left, Cmd+C/V/K/L/Tab, Cmd+Enter, etc.)
            // Detect destructive host edits (Cmd+Z, Cmd+X, Opt/Cmd+Backspace) so pending typo learning is rolled back/verified,
            // and always reset the same-line auto-space boundary + dismiss any open candidate bar!
            if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
                let primaryOnly = mods.intersection([.command, .control, .option, .shift])
                let lowChar = event.charactersIgnoringModifiers?.lowercased()
                let bundleId = textClient?.bundleIdentifier()
                if primaryOnly == .command && lowChar == "z" {
                    runtime.engine.noteHostDestructiveEdit(.undo)
                    runtime.windowContextReader.invalidateThrottle(for: bundleId)
                } else if primaryOnly == .command && lowChar == "x" {
                    runtime.engine.noteHostDestructiveEdit(.cut)
                    runtime.windowContextReader.invalidateThrottle(for: bundleId)
                } else if Int(event.keyCode) == kVK_Delete && (mods.contains(.option) || mods.contains(.command)) {
                    runtime.engine.noteHostDestructiveEdit(.wordOrLineDelete)
                    runtime.windowContextReader.invalidateThrottle(for: bundleId)
                } else {
                    runtime.engine.noteHostCursorMoved()
                }
                runtime.engine.resetImmediateAutoSpaceBoundary()
                let snap = runtime.engine.currentSnapshot
                if snap.mode != .hidden || runtime.engine.isComposing || snap.llmStatus.isPredicting {
                    runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: runtime.engine.isComposing)
                }
                return false
            }

            // Explicit cursor-navigation / selection keys (Home, End, PageUp, PageDown, ForwardDelete, Shift+Arrow):
            // reset same-line auto-space boundary, dismiss candidate bar, and pass through cleanly.
            if Self.isCursorNavigationKey(keyCode: event.keyCode, mods: mods) {
                if Int(event.keyCode) == kVK_ForwardDelete {
                    runtime.engine.noteHostDestructiveEdit(.wordOrLineDelete)
                    runtime.windowContextReader.invalidateThrottle(for: textClient?.bundleIdentifier())
                } else {
                    runtime.engine.noteHostCursorMoved()
                }
                runtime.engine.resetImmediateAutoSpaceBoundary()
                let snap = runtime.engine.currentSnapshot
                if snap.mode != .hidden || runtime.engine.isComposing || snap.llmStatus.isPredicting {
                    runtime.dismissCandidatePanelForCursorDeparture(clearClientMarkedText: runtime.engine.isComposing)
                }
                return false
            }

            // Custom non-modifier accept key while AI auto-recommendation bar is active
            let currentSettings = runtime.engine.settings
            if currentSettings.recommendAcceptKey == .custom,
               !currentSettings.effectiveAcceptKeyIsModifier,
               let customCode = currentSettings.effectiveAcceptKeyCode,
               event.keyCode == customCode,
               runtime.engine.currentSnapshot.mode == .nextPredict {
                let action = runtime.engine.handle(.acceptRecommend)
                runtime.apply(action: action, to: textClient)
                return action != .passThrough
            }

            guard let mappedEvent = mapNSEvent(event) else {
                return false
            }

            // Before first character of a new composition, opportunistically sync surrounding text & chat area
            if !runtime.engine.isComposing, case .character = mappedEvent, let textClient {
                if WindowContextReader.isSystemSecureInputActive() {
                    runtime.engine.setSecureFieldActive(true)
                } else {
                    let gotIMKit = pullSurroundingContextIfAvailable(from: textClient, into: runtime.engine)
                    runtime.refreshWindowContext(for: textClient, hasIMKitText: gotIMKit, force: false)
                }
            }

            runtime.noteUserTypingActivity()
            let action = runtime.engine.handle(mappedEvent)
            if mappedEvent == .escape {
                runtime.candidatePanel.hide()
            }
            switch action {
            case .passThrough:
                return false
            case .handled:
                return true
            case .commit(let text):
                runtime.apply(action: .commit(text), to: textClient)
                return true
            }
        }
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "SmartPinyin")
        MainActor.assumeIsolated {
            let runtime = IMRuntime.shared
            let settings = runtime.engine.settings

            func addItem(_ title: String, action: Selector, checked: Bool? = nil) {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                if let checked { item.state = checked ? .on : .off }
                item.target = self
                menu.addItem(item)
            }

            addItem("全拼模式", action: #selector(selectFullPinyin(_:)), checked: settings.scheme == .fullPinyin)
            addItem("小鹤双拼模式", action: #selector(selectXiaohe(_:)), checked: settings.scheme == .xiaohe)
            menu.addItem(.separator())

            addItem("启用本地离线 LLM 预测", action: #selector(toggleLLM(_:)), checked: settings.enableLLMPrediction)
            addItem(
                "启用上屏后 AI 续写预测（采纳键：\(settings.effectiveAcceptKeyBadge)）",
                action: #selector(toggleNextPredict(_:)),
                checked: settings.enableNextInputPrediction
            )

            // NOTE: macOS IMKit's TextInputMenuAgent XPC proxy only reliably dispatches TOP-LEVEL NSMenuItems
            // with explicit selectors; expose common accept keys directly and leave full customization in Preferences.
            let quickAcceptKeys: [(RecommendAcceptKey, Selector)] = [
                (.leftCommand, #selector(selectAcceptKeyLeftCommand(_:))),
                (.rightCommand, #selector(selectAcceptKeyRightCommand(_:))),
                (.leftControl, #selector(selectAcceptKeyLeftControl(_:))),
                (.tab, #selector(selectAcceptKeyTab(_:))),
                (.rightOption, #selector(selectAcceptKeyRightOption(_:))),
            ]
            for (keyPreset, sel) in quickAcceptKeys {
                addItem("采纳推荐键：\(keyPreset.displayName)", action: sel, checked: settings.recommendAcceptKey == keyPreset)
            }

            addItem(
                "阅读窗口与聊天区上下文（自动脱敏）",
                action: #selector(toggleWindowContext(_:)),
                checked: settings.enableWindowContextReading && settings.includeChatAreaContext
            )
            addItem("中英混合自动插入空格", action: #selector(toggleAutoSpace(_:)), checked: settings.autoSpaceBetweenZhAndEn)
            addItem("显示悬浮状态栏", action: #selector(toggleStatusBar(_:)), checked: settings.showFloatingStatusBar)

            let frostedTitle = settings.useFrostedGlass
                ? "毛玻璃效果（不透明率 \(Int(round(settings.candidateOpacity * 100)))%）"
                : "毛玻璃效果"
            addItem(frostedTitle, action: #selector(toggleFrostedGlass(_:)), checked: settings.useFrostedGlass)
            menu.addItem(.separator())

            let positionActions: [(CandidatePositionMode, Selector)] = [
                (.smartFollowCaret, #selector(selectPositionSmartFollow(_:))),
                (.avoidActiveWindow, #selector(selectPositionAvoidWindow(_:))),
                (.bottomDocked, #selector(selectPositionBottomDocked(_:))),
            ]
            for (mode, sel) in positionActions {
                addItem("位置：\(mode.displayName)", action: sel, checked: settings.candidatePositionMode == mode)
            }

            menu.addItem(.separator())
            addItem("清空当前任务上下文（已记忆 \(runtime.engine.currentSnapshot.taskContextLength) 字）", action: #selector(clearContext(_:)))
            runtime.engine.flushEnglishModeWordIfNeeded()
            let today = runtime.engine.typingStats.todayTotals()
            addItem("输入统计（今日 \(today.zhChars) 字 · \(today.enWords) 词）...", action: #selector(showTypingStats(_:)))
            addItem("偏好设置与小鹤双拼键位图...", action: #selector(showPreferences(_:)))
        }
        return menu
    }

    @objc private func selectFullPinyin(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.setScheme(.fullPinyin) } }
    @objc private func selectXiaohe(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.setScheme(.xiaohe) } }
    @objc private func toggleLLM(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.enableLLMPrediction.toggle() } }
    @objc private func toggleNextPredict(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.enableNextInputPrediction.toggle() } }
    @objc private func selectAcceptKeyTab(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.recommendAcceptKey = .tab } }
    @objc private func selectAcceptKeyRightCommand(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.recommendAcceptKey = .rightCommand } }
    @objc private func selectAcceptKeyLeftCommand(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.recommendAcceptKey = .leftCommand } }
    @objc private func selectAcceptKeyLeftControl(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.recommendAcceptKey = .leftControl } }
    @objc private func selectAcceptKeyRightOption(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.recommendAcceptKey = .rightOption } }
    @objc private func toggleAutoSpace(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.autoSpaceBetweenZhAndEn.toggle() } }
    @objc private func toggleStatusBar(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.showFloatingStatusBar.toggle() } }
    @objc private func toggleFrostedGlass(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.useFrostedGlass.toggle() } }
    @objc private func selectPositionSmartFollow(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.candidatePositionMode = .smartFollowCaret } }
    @objc private func selectPositionAvoidWindow(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.candidatePositionMode = .avoidActiveWindow } }
    @objc private func selectPositionBottomDocked(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.settings.candidatePositionMode = .bottomDocked } }
    @objc private func clearContext(_ sender: Any?) { MainActor.assumeIsolated { IMRuntime.shared.engine.clearCurrentTaskContext() } }

    @objc private func toggleWindowContext(_ sender: Any?) {
        MainActor.assumeIsolated {
            let currentlyOn = IMRuntime.shared.engine.settings.enableWindowContextReading
                && IMRuntime.shared.engine.settings.includeChatAreaContext
            IMRuntime.shared.engine.settings.enableWindowContextReading = !currentlyOn
            IMRuntime.shared.engine.settings.includeChatAreaContext = !currentlyOn
            if !currentlyOn && !WindowContextReader.isAccessibilityAuthorized() {
                WindowContextReader.requestAccessibilityAuthorization()
            }
        }
    }

    @objc private func showTypingStats(_ sender: Any?) {
        MainActor.assumeIsolated { IMRuntime.shared.showPreferences(tab: 1) }
    }

    override func showPreferences(_ sender: Any!) {
        MainActor.assumeIsolated { IMRuntime.shared.showPreferences(tab: 0) }
    }

    private static func isCursorNavigationKey(keyCode: UInt16, mods: NSEvent.ModifierFlags) -> Bool {
        switch Int(keyCode) {
        case kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete:
            return true
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            // Shift + Arrow extends text selection and moves the caret
            return mods.contains(.shift)
        default:
            return false
        }
    }

    private func mapNSEvent(_ event: NSEvent) -> IMEKeyEvent? {
        switch Int(event.keyCode) {
        case kVK_Space: return .space
        case kVK_Return, kVK_ANSI_KeypadEnter: return .enter
        case kVK_Escape: return .escape
        case kVK_Delete: return .backspace
        case kVK_Tab: return .tab
        case kVK_LeftArrow: return .arrowLeft
        case kVK_RightArrow: return .arrowRight
        case kVK_UpArrow: return .arrowUp
        case kVK_DownArrow: return .arrowDown
        default:
            guard let chars = event.characters, !chars.isEmpty else { return nil }
            return .character(chars)
        }
    }

    /// Best-effort read of text preceding the caret from the host application (when supported by the app).
    @discardableResult
    private func pullSurroundingContextIfAvailable(
        from client: any IMKTextInput & NSObjectProtocol,
        into engine: InputEngine,
        triggerAutoRecommend: Bool = false
    ) -> Bool {
        guard !WindowContextReader.isSystemSecureInputActive() else {
            engine.setSecureFieldActive(true)
            return false
        }
        let sel = client.selectedRange()
        guard sel.location != NSNotFound else { return false }
        if sel.location == 0 {
            // CRITICAL: Chrome / Electron / Cursor / ChatGPT / Lark / Obsidian routinely report
            // `selectedRange() == {0, 0}` even when hundreds of characters are already in the input box!
            // Never wipe `TaskContextStore` on `sel.location == 0`, and return `false` so Accessibility
            // (`WindowContextReader`) can still read the real text before the caret as fallback.
            // However, if the client DOES expose text right after caret 0 (e.g. native Cocoa editor with
            // caret moved to start of document), reset the same-line auto-space boundary immediately!
            if let afterCaret = client.attributedSubstring(from: NSRange(location: 0, length: 1)),
               !afterCaret.string.isEmpty {
                engine.resetImmediateAutoSpaceBoundary()
            }
            return false
        }
        let readLen = min(sel.location, engine.settings.maxContextChars)
        let range = NSRange(location: sel.location - readLen, length: readLen)
        if let attr = client.attributedSubstring(from: range), !attr.string.isEmpty {
            let safe = SensitiveTextRedactor.redactPreservingBoundary(attr.string)
            engine.syncSurroundingPrefix(safe, triggerAutoRecommend: triggerAutoRecommend)
            return true
        }
        return false
    }
}
