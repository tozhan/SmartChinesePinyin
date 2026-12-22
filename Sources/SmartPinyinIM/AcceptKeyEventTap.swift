import AppKit
import Carbon
import CoreGraphics
import Foundation
import SmartPinyinCore

/// Ultra-lightweight session `CGEventTap` that prevents `Tab` / `Enter` (or any custom non-modifier
/// accept key) from leaking into the host application (e.g. Cursor/VSCode line indentation,
/// Chrome/Lark accidental newline or send) while SmartChinesePinyin's candidate/recommendation bar is active.
///
/// Key properties:
/// - Lock-protected O(1) state check (< 1µs on normal keystrokes — zero typing latency impact).
/// - ONLY swallows the exact target key when the candidate/recommendation panel is actively visible
///   and no Command/Control/Option/Shift modifiers are held (preserves Cmd+Tab, Shift+Tab, Cmd+Enter, etc.).
/// - Gracefully degrades to `IMKInputController` `handle(_:client:)` + `didCommand(by:client:)` if
///   macOS Accessibility permission has not been granted yet.
final class AcceptKeyEventTap: @unchecked Sendable {
    enum InterceptAction: Sendable {
        case acceptRecommend
        case composingTab
        case composingEnter
    }

    private struct FilterState {
        var isActiveClient: Bool = false
        var panelMode: PanelMode = .hidden
        var acceptKeyCode: UInt16? = UInt16(kVK_Tab)
        var acceptKeyIsModifier: Bool = false
        var swallowedKeyDownCode: UInt16? = nil
        var lastHardwareKeyDownUptime: TimeInterval = 0
    }

    private let lock = NSLock()
    private var state = FilterState()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var onIntercept: ((InterceptAction) -> Void)?

    init(onIntercept: @escaping (InterceptAction) -> Void) {
        self.onIntercept = onIntercept
    }

    deinit {
        stop()
    }

    var isInstalled: Bool {
        lock.lock()
        let installed = (eventTap != nil)
        lock.unlock()
        return installed
    }

    /// Monotonic uptime (`ProcessInfo.processInfo.systemUptime`) of the most recent hardware `.keyDown`
    /// observed at the session event tap (including Shift+A, Shift+Arrow, Cmd+Shift+..., etc.).
    var lastHardwareKeyDownUptime: TimeInterval {
        lock.lock()
        let ts = state.lastHardwareKeyDownUptime
        lock.unlock()
        return ts
    }

    /// Update the live filter state whenever `InputEngine` state or settings change.
    func updateState(
        hasActiveClient: Bool,
        panelMode: PanelMode,
        settings: SmartPinyinSettings
    ) {
        lock.lock()
        state.isActiveClient = hasActiveClient
        state.panelMode = panelMode
        state.acceptKeyCode = settings.effectiveAcceptKeyCode
        state.acceptKeyIsModifier = settings.effectiveAcceptKeyIsModifier
        if panelMode == .hidden {
            state.swallowedKeyDownCode = nil
        }
        lock.unlock()
    }

    /// Lazily install the session event tap once Accessibility permission is available.
    @discardableResult
    func ensureInstalled() -> Bool {
        lock.lock()
        if let existing = eventTap {
            CGEvent.tapEnable(tap: existing, enable: true)
            lock.unlock()
            return true
        }
        lock.unlock()

        guard WindowContextReader.isAccessibilityAuthorized() else {
            NSLog("[SmartPinyinIM] AcceptKeyEventTap waiting for macOS Accessibility permission (AXIsProcessTrusted=false)")
            return false
        }

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let handler = Unmanaged<AcceptKeyEventTap>.fromOpaque(refcon).takeUnretainedValue()
                return handler.handleCGEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            NSLog("[SmartPinyinIM] AcceptKeyEventTap CGEvent.tapCreate failed even though AXIsProcessTrusted=true")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CGEvent.tapEnable(tap: tap, enable: true)

        // CRITICAL: Host the CGEventTap on its OWN dedicated high-priority background RunLoop thread
        // (NEVER on CFRunLoopGetMain!) so any main-thread UI/XPC stall can NEVER block system-wide keyboard input!
        let ready = DispatchSemaphore(value: 0)
        var startedRunLoop: CFRunLoop? = nil
        let thread = Thread {
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            startedRunLoop = rl
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.smartpinyin.eventtap"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + 1.0)

        lock.lock()
        self.eventTap = tap
        self.runLoopSource = source
        self.tapThread = thread
        self.tapRunLoop = startedRunLoop
        lock.unlock()
        NSLog("[SmartPinyinIM] AcceptKeyEventTap ACTIVE on dedicated background thread")
        return true
    }

    func stop() {
        lock.lock()
        let tap = eventTap
        let src = runLoopSource
        let rl = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl {
            if let src {
                CFRunLoopRemoveSource(rl, src, .commonModes)
            }
            CFRunLoopStop(rl)
        }
    }

    private func handleCGEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        // Swallow matching keyUp for a keyDown we just consumed so host apps never see an orphan keyUp
        if type == .keyUp {
            lock.lock()
            let shouldSwallowUp = (state.swallowedKeyDownCode == keyCode)
            if shouldSwallowUp {
                state.swallowedKeyDownCode = nil
            }
            lock.unlock()
            return shouldSwallowUp ? nil : Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        // Record every hardware keyDown synchronously (even modified keys like Shift+A / Shift+Arrow)
        // so standalone modifier tap detection can never misfire on capitalization or selection!
        let keyDownUptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        state.lastHardwareKeyDownUptime = keyDownUptime
        lock.unlock()

        // Never intercept modified shortcuts (Cmd+Tab, Shift+Tab, Cmd+Enter, Ctrl+Enter, Option+Tab, etc.)
        let primaryModMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        if !event.flags.intersection(primaryModMask).isEmpty {
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let s = state
        var matchedAction: InterceptAction? = nil

        if s.isActiveClient {
            if s.panelMode == .nextPredict,
               !s.acceptKeyIsModifier,
               let targetCode = s.acceptKeyCode,
               keyCode == targetCode {
                matchedAction = .acceptRecommend
                state.swallowedKeyDownCode = keyCode
            } else if s.panelMode == .composing {
                if keyCode == UInt16(kVK_Tab) {
                    matchedAction = .composingTab
                    state.swallowedKeyDownCode = keyCode
                } else if keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter) {
                    matchedAction = .composingEnter
                    state.swallowedKeyDownCode = keyCode
                }
            }
        }
        lock.unlock()

        guard let action = matchedAction else {
            return Unmanaged.passUnretained(event)
        }

        // Swallow hardware event completely BEFORE the host application sees Tab/Enter,
        // and execute the IME action cleanly on the main thread!
        DispatchQueue.main.async { [weak self] in
            self?.onIntercept?(action)
        }
        return nil
    }
}
