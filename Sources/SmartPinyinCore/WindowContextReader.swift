import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Snapshot extracted asynchronously from the active application window via macOS Accessibility (`AXUIElement`).
/// 100% local, ephemeral (never written to disk), and strictly guarded against passwords / secure inputs.
public struct WindowContextSnapshot: Sendable {
    public let bundleId: String
    /// True if the focused element or system is currently in a secure/password input context.
    public let isSecureInput: Bool
    /// Text immediately preceding the caret inside the focused input box (AX fallback when IMKit returns nil).
    public let focusedInputPrefix: String?
    /// Clean window title + recent chat/document messages from the active pane (already redacted).
    public let chatBackgroundContext: String
    /// Lightweight fingerprint identifying the current conversation/document pane (e.g. window title).
    public let windowTitle: String

    public static func secureBlocked(bundleId: String) -> WindowContextSnapshot {
        WindowContextSnapshot(
            bundleId: bundleId,
            isSecureInput: true,
            focusedInputPrefix: nil,
            chatBackgroundContext: "",
            windowTitle: ""
        )
    }
}

/// Non-blocking, budget-capped macOS Accessibility context reader supporting:
/// 1. Focused input box fallback (`AXFocusedUIElement`) for Electron/Chromium/chat apps.
/// 2. Active chat-area message extraction (spatial pane filtering to isolate the active chat above the input box).
/// 3. Strict multi-layer security blocking (`IsSecureEventInputEnabled`, `AXSecureTextField`, password-manager
///    blacklist, sensitive field label detection, and `SensitiveTextRedactor` content scrubbing).
public final class WindowContextReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.smartpinyin.axreader", qos: .utility)
    private let stateLock = NSLock()
    private var lastReadTimeByKey: [String: TimeInterval] = [:]
    private var generation: UInt64 = 0
    private var cursorAnchorId: UInt64 = 0
    private var cursorAnchorPID: pid_t = 0
    private var cursorAnchorElement: AXUIElement?
    private var cursorAnchorRange: CFRange?
    private var cursorCheckInFlight: Bool = false

    /// Hard traversal budgets so giant Electron DOMs never burn CPU or delay typing.
    private let maxVisitedNodes = 260
    private let maxTraversalDepth = 14
    private let maxTraversalSeconds: TimeInterval = 0.045
    private let minRefreshInterval: TimeInterval = 1.2

    public init() {}

    /// Check whether macOS Accessibility permission is granted (never prompts).
    public static func isAccessibilityAuthorized() -> Bool {
        AXIsProcessTrusted()
    }

    /// Trigger the standard macOS Accessibility permission prompt and open Privacy settings if needed.
    public static func requestAccessibilityAuthorization() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Returns true if macOS system-wide Secure Event Input is currently active (e.g. password box / sudo).
    public static func isSystemSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// Asynchronously capture the focused `AXUIElement` + caret selection range for `pid`
    /// as the cursor anchor when a candidate/recommendation panel opens. Never blocks main thread!
    public func captureCursorAnchor(pid: pid_t, completion: (@Sendable (UInt64) -> Void)? = nil) {
        stateLock.lock()
        cursorAnchorId &+= 1
        let myId = cursorAnchorId
        cursorAnchorPID = pid
        cursorAnchorElement = nil
        cursorAnchorRange = nil
        cursorCheckInFlight = false
        stateLock.unlock()

        guard Self.isAccessibilityAuthorized(), pid > 0 else {
            completion?(myId)
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            let (elem, range, _) = self.readFocusedElementAndRange(pid: pid)
            self.stateLock.lock()
            if self.cursorAnchorId == myId {
                self.cursorAnchorElement = elem
                self.cursorAnchorRange = range
            }
            self.stateLock.unlock()
            completion?(myId)
        }
    }

    /// Release retained Accessibility cursor anchor when the candidate panel hides.
    public func clearCursorAnchor() {
        stateLock.lock()
        cursorAnchorId &+= 1
        cursorAnchorPID = 0
        cursorAnchorElement = nil
        cursorAnchorRange = nil
        cursorCheckInFlight = false
        stateLock.unlock()
    }

    /// Non-blocking background check for whether the focused UI element or AX caret range
    /// moved away from the captured cursor anchor (catches focus/caret moves inside Electron/Chrome/Lark/IDEs).
    public func checkCursorAnchorDrifted(
        anchorId: UInt64,
        pid: pid_t,
        checkSelectedRange: Bool,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard Self.isAccessibilityAuthorized(), pid > 0 else {
            completion(false)
            return
        }

        stateLock.lock()
        if cursorAnchorId != anchorId || cursorCheckInFlight {
            stateLock.unlock()
            return
        }
        guard let anchorElem = cursorAnchorElement, cursorAnchorPID == pid else {
            stateLock.unlock()
            return
        }
        let anchorRange = cursorAnchorRange
        cursorCheckInFlight = true
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.cursorCheckInFlight = false
                self.stateLock.unlock()
            }

            let (curElem, curRange, axErr) = self.readFocusedElementAndRange(pid: pid)

            self.stateLock.lock()
            let stillCurrent = (self.cursorAnchorId == anchorId)
            self.stateLock.unlock()
            guard stillCurrent else { return }

            guard let curElem else {
                // Only treat missing focus as drifted when Accessibility explicitly reports `.noValue`
                // (never on transient `.cannotComplete` / busy-renderer timeouts in Chrome/Electron/Cursor!)
                completion(axErr == .noValue)
                return
            }

            if !CFEqual(curElem, anchorElem) {
                completion(true)
                return
            }

            if checkSelectedRange,
               let aRange = anchorRange,
               let cRange = curRange,
               (aRange.location != cRange.location || aRange.length != cRange.length) {
                completion(true)
                return
            }

            completion(false)
        }
    }

    private func readFocusedElementAndRange(pid: pid_t) -> (AXUIElement?, CFRange?, AXError) {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.12)
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &ref)
        guard err == .success, let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (nil, nil, err)
        }
        let focused = (value as! AXUIElement)
        AXUIElementSetMessagingTimeout(focused, 0.12)
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange) {
                return (focused, cfRange, .success)
            }
        }
        return (focused, nil, .success)
    }

    /// Bypass the 1.2s read throttle after destructive host edits (⌘Z, ⌥⌫, ⌘⌫, ⌘X)
    /// so the very next keystroke pulls the fresh, post-deletion editor text immediately.
    public func invalidateThrottle(for bundleId: String? = nil) {
        stateLock.lock()
        if let bundleId, !bundleId.isEmpty {
            let prefix = "\(bundleId)|"
            lastReadTimeByKey = lastReadTimeByKey.filter { !$0.key.hasPrefix(prefix) }
        } else {
            lastReadTimeByKey.removeAll(keepingCapacity: true)
        }
        stateLock.unlock()
    }

    /// Asynchronously read focused input fallback + active chat area context on a background queue.
    /// Never blocks the Main Thread or keystrokes!
    public func readContextAsync(
        bundleId: String,
        pid: pid_t,
        includeChatArea: Bool,
        maxInputChars: Int,
        maxChatChars: Int = 320,
        force: Bool = false,
        completion: @escaping @Sendable (WindowContextSnapshot?) -> Void
    ) {
        // Immediate zero-cost security checks before even dispatching
        if Self.isSystemSecureInputActive() || SensitiveTextRedactor.isBlockedApplication(bundleId: bundleId) {
            completion(.secureBlocked(bundleId: bundleId))
            return
        }
        guard Self.isAccessibilityAuthorized(), pid > 0 else {
            completion(nil)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let throttleKey = "\(bundleId)|\(pid)|\(includeChatArea)"
        stateLock.lock()
        if !force, let last = lastReadTimeByKey[throttleKey], (now - last) < minRefreshInterval {
            stateLock.unlock()
            completion(nil)
            return
        }
        lastReadTimeByKey[throttleKey] = now
        generation &+= 1
        let myGen = generation
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentGeneration(myGen) else { return }
            if Self.isSystemSecureInputActive() {
                completion(.secureBlocked(bundleId: bundleId))
                return
            }

            let snapshot = self.performAXRead(
                bundleId: bundleId,
                pid: pid,
                includeChatArea: includeChatArea,
                maxInputChars: maxInputChars,
                maxChatChars: maxChatChars
            )
            guard self.isCurrentGeneration(myGen) else { return }
            completion(snapshot)
        }
    }

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == gen
    }

    // MARK: - Accessibility Tree Extraction (Background Queue Only)

    private func performAXRead(
        bundleId: String,
        pid: pid_t,
        includeChatArea: Bool,
        maxInputChars: Int,
        maxChatChars: Int
    ) -> WindowContextSnapshot? {
        let appElem = AXUIElementCreateApplication(pid)
        // Strict 80ms IPC timeout so an unresponsive app can never stall our background reader
        AXUIElementSetMessagingTimeout(appElem, 0.08)

        // 1. Inspect focused UI element FIRST — if it is ANY kind of password/sensitive field, abort immediately!
        let focusedElem = axElementAttribute(appElem, kAXFocusedUIElementAttribute)
        var focusedRect: CGRect? = nil
        var inputPrefix: String? = nil

        if let focused = focusedElem {
            if isElementSensitive(focused) {
                return .secureBlocked(bundleId: bundleId)
            }
            focusedRect = axFrame(focused)
            if let rawPrefix = extractFocusedInputPrefix(focused, maxChars: maxInputChars) {
                inputPrefix = SensitiveTextRedactor.redactPreservingBoundary(rawPrefix)
            }
        }

        // 2. Inspect focused window title + chat area (if enabled)
        var cleanTitle = ""
        var chatSnippets: [String] = []

        if let windowElem = axElementAttribute(appElem, kAXFocusedWindowAttribute) {
            if let rawTitle = axStringAttribute(windowElem, kAXTitleAttribute) {
                // Skip sensitive window titles (e.g. "登录 / Sign In / 密码 / 支付")
                if SensitiveTextRedactor.isSensitiveElement(
                    role: nil, subrole: nil, title: rawTitle, description: nil, placeholder: nil
                ) {
                    return .secureBlocked(bundleId: bundleId)
                }
                if let redactedTitle = SensitiveTextRedactor.redact(rawTitle), redactedTitle.count <= 48 {
                    cleanTitle = redactedTitle
                }
            }

            if includeChatArea {
                chatSnippets = extractChatMessages(
                    from: windowElem,
                    excludingFocused: focusedElem,
                    focusedRect: focusedRect,
                    maxChars: maxChatChars
                )
            }
        }

        // Assemble clean, compact background context: `[窗口标题] 消息1 | 消息2 | ...`
        var parts: [String] = []
        if !cleanTitle.isEmpty {
            parts.append("[\(cleanTitle)]")
        }
        if !chatSnippets.isEmpty {
            parts.append(chatSnippets.joined(separator: " | "))
        }
        let combinedBg = parts.joined(separator: " ")
        let trimmedBg = combinedBg.count > maxChatChars
            ? String(combinedBg.suffix(maxChatChars))
            : combinedBg

        return WindowContextSnapshot(
            bundleId: bundleId,
            isSecureInput: false,
            focusedInputPrefix: inputPrefix,
            chatBackgroundContext: trimmedBg,
            windowTitle: cleanTitle
        )
    }

    /// Read text preceding the caret inside `focused` via `AXValue` + `AXSelectedTextRange`.
    private func extractFocusedInputPrefix(_ element: AXUIElement, maxChars: Int) -> String? {
        guard let value = axStringAttribute(element, kAXValueAttribute), !value.isEmpty else {
            return nil
        }

        // Try reading caret location via AXSelectedTextRange
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let axVal = rangeRef,
           CFGetTypeID(axVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange), cfRange.location >= 0 {
                let ns = value as NSString
                let loc = min(cfRange.location, ns.length)
                if loc == 0 { return "" }
                let start = max(0, loc - maxChars)
                return ns.substring(with: NSRange(location: start, length: loc - start))
            }
        }

        // Fallback: tail of the input box if small enough to be a chat/search box
        if value.count <= maxChars * 2 {
            return String(value.suffix(maxChars))
        }
        return nil
    }

    /// Spatial + structural traversal extracting recent readable messages from the active chat/document pane
    /// above the input box, while skipping sidebars, toolbars, menus, and ANY sensitive/password node.
    private func extractChatMessages(
        from windowElem: AXUIElement,
        excludingFocused focusedElem: AXUIElement?,
        focusedRect: CGRect?,
        maxChars: Int
    ) -> [String] {
        let deadline = ProcessInfo.processInfo.systemUptime + maxTraversalSeconds
        var visited = 0

        struct CollectedText {
            let text: String
            let frame: CGRect?
            let order: Int
        }
        var collected: [CollectedText] = []
        var seenText = Set<String>()

        // Roles that never contain chat/document body text
        let skipRoles: Set<String> = [
            "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem", "AXButton",
            "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXSlider",
            "AXScrollBar", "AXImage", "AXTabGroup", "AXSplitter",
        ]

        // Roles that hold readable text directly
        let textRoles: Set<String> = [
            "AXStaticText", "AXTextArea", "AXTextField", "AXHeading",
        ]

        // BFS from the window root prioritizing the main pane; capped by node count, depth & wall time
        var stack: [(AXUIElement, Int)] = [(windowElem, 0)]
        var orderCounter = 0

        while !stack.isEmpty {
            if visited >= maxVisitedNodes || ProcessInfo.processInfo.systemUptime >= deadline {
                break
            }
            let (node, depth) = stack.removeLast()
            visited += 1

            if let focused = focusedElem, CFEqual(node, focused) {
                continue
            }

            let role = axStringAttribute(node, kAXRoleAttribute) ?? ""
            if skipRoles.contains(role) {
                continue
            }

            // Hard privacy check on every visited node: skip any secure/password subtree completely!
            if isElementSensitive(node, cachedRole: role) {
                continue
            }

            if textRoles.contains(role) {
                let rawText = axStringAttribute(node, kAXValueAttribute)
                    ?? axStringAttribute(node, kAXTitleAttribute)
                    ?? axStringAttribute(node, kAXDescriptionAttribute)
                if let rawText, !rawText.isEmpty, rawText.count <= 600,
                   !SensitiveTextRedactor.isNoiseSnippet(rawText),
                   let safe = SensitiveTextRedactor.redact(rawText) {
                    let frame = axFrame(node)
                    // Spatial pane filter: if we know where the chat input box is, ignore elements far to its left
                    // (e.g., WeChat / Lark / Slack left chat-list sidebar) or strictly below the input box!
                    if let inRect = focusedRect, let f = frame, inRect.width > 120 {
                        let sameColumn = (f.maxX >= inRect.minX - 40) && (f.minX <= inRect.maxX + 80)
                        let aboveInput = f.midY <= inRect.minY + 12
                        if !(sameColumn && aboveInput) {
                            continue
                        }
                    }
                    if seenText.insert(safe).inserted {
                        orderCounter += 1
                        collected.append(CollectedText(text: safe, frame: frame, order: orderCounter))
                    }
                }
                continue
            }

            guard depth < maxTraversalDepth else { continue }
            guard let children = axChildren(node) else { continue }

            // Spatial pruning on container groups: skip narrow left sidebars entirely!
            var filteredChildren: [AXUIElement] = []
            filteredChildren.reserveCapacity(children.count)
            for child in children {
                if let inRect = focusedRect, inRect.width > 160, let cf = axFrame(child), cf.width > 20, cf.height > 20 {
                    // Container is strictly to the left of the input pane -> sidebar, skip!
                    if cf.maxX < inRect.minX - 50 {
                        continue
                    }
                }
                filteredChildren.append(child)
            }

            // Push in reverse order onto DFS stack; for long chat lists (> 24 children),
            // prioritize the LAST 20 items (most recent messages at the bottom of the chat!)
            let slice: ArraySlice<AXUIElement>
            if filteredChildren.count > 24 && (role == "AXList" || role == "AXTable" || role == "AXScrollArea" || role == "AXGroup" || role == "AXWebArea") {
                slice = filteredChildren.suffix(20)
            } else {
                slice = filteredChildren[...]
            }

            // Push earlier items first so the most recent items get visited / collected cleanly
            for child in slice.reversed() {
                stack.append((child, depth + 1))
            }
        }

        guard !collected.isEmpty else { return [] }

        // Sort top-to-bottom visually (higher Y = lower/newer message in CG top-left screen coords!)
        let sorted = collected.sorted { a, b in
            if let fa = a.frame, let fb = b.frame, abs(fa.minY - fb.minY) > 4 {
                return fa.minY < fb.minY
            }
            return a.order < b.order
        }

        // Take the most recent messages from the bottom up until `maxChars` budget is filled
        var selectedReversed: [String] = []
        var totalLen = 0
        for item in sorted.reversed() {
            let piece = item.text.count > 120 ? String(item.text.prefix(120)) : item.text
            if totalLen + piece.count > maxChars && !selectedReversed.isEmpty {
                break
            }
            selectedReversed.append(piece)
            totalLen += piece.count + 3
            if selectedReversed.count >= 8 { break }
        }

        return selectedReversed.reversed()
    }

    // MARK: - Low-Level AX Helpers

    private func isElementSensitive(_ element: AXUIElement, cachedRole: String? = nil) -> Bool {
        let role = cachedRole ?? axStringAttribute(element, kAXRoleAttribute)
        let subrole = axStringAttribute(element, kAXSubroleAttribute)
        let title = axStringAttribute(element, kAXTitleAttribute)
        let desc = axStringAttribute(element, kAXDescriptionAttribute)
        let placeholder = axStringAttribute(element, "AXPlaceholderValue")
        return SensitiveTextRedactor.isSensitiveElement(
            role: role,
            subrole: subrole,
            title: title,
            description: desc,
            placeholder: placeholder
        )
    }

    private func axStringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str
    }

    private func axElementAttribute(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func axChildren(_ element: AXUIElement) -> [AXUIElement]? {
        // Prefer AXVisibleChildren when available (much faster on long chat histories in Electron/WeChat/Lark!)
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXVisibleChildrenAttribute as CFString, &ref) == .success,
           let list = ref as? [AXUIElement], !list.isEmpty {
            return list
        }
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
           let list = ref as? [AXUIElement] {
            return list
        }
        return nil
    }

    private func axFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pv = posRef, let sv = sizeRef,
              CFGetTypeID(pv) == AXValueGetTypeID(),
              CFGetTypeID(sv) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sv as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
