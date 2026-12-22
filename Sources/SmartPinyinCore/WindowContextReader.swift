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
    /// True ONLY when `focusedInputPrefix` was sliced at a verified caret offset (`AXSelectedTextRange`)
    /// or confirmed empty. When `false` (e.g. Electron/Obsidian Tier-3 child-node aggregation without caret),
    /// `focusedInputPrefix` is still used for LLM context but MUST NOT trigger same-line auto-spacing!
    public let hasVerifiedCaretPosition: Bool
    /// Clean window title + recent chat/document messages from the active pane (already redacted).
    public let chatBackgroundContext: String
    /// Lightweight fingerprint identifying the current conversation/document pane (e.g. window title).
    public let windowTitle: String

    public init(
        bundleId: String,
        isSecureInput: Bool,
        focusedInputPrefix: String?,
        hasVerifiedCaretPosition: Bool = true,
        chatBackgroundContext: String,
        windowTitle: String
    ) {
        self.bundleId = bundleId
        self.isSecureInput = isSecureInput
        self.focusedInputPrefix = focusedInputPrefix
        self.hasVerifiedCaretPosition = hasVerifiedCaretPosition
        self.chatBackgroundContext = chatBackgroundContext
        self.windowTitle = windowTitle
    }

    public static func secureBlocked(bundleId: String) -> WindowContextSnapshot {
        WindowContextSnapshot(
            bundleId: bundleId,
            isSecureInput: true,
            focusedInputPrefix: nil,
            hasVerifiedCaretPosition: false,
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

    /// Tight traversal budgets so background AX reads never burn CPU or slow down host Electron/Chromium renderers.
    private let maxVisitedNodes = 180
    private let maxTraversalDepth = 18
    private let maxTraversalSeconds: TimeInterval = 0.035
    private let minRefreshInterval: TimeInterval = 2.0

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

        // CRITICAL: Never query AXUIElement on our own PID (`getpid()`): macOS HIServices dispatches
        // self-targeted AX queries in-process on the background thread, triggering an AB-BA deadlock
        // between AppKit's NSViewHierarchyLock (main thread) and SwiftUI's UpdateGroup lock!
        guard Self.isAccessibilityAuthorized(), pid > 0, pid != getpid() else {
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
        guard Self.isAccessibilityAuthorized(), pid > 0, pid != getpid() else {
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
        // CRITICAL: Never run AXUIElement queries against our own process (`pid == getpid()` or own bundleId).
        // In-process AX calls from `com.smartpinyin.axreader` enter SwiftUI NSHostingView.accessibilityChildren()
        // off the main thread and deadlock with Main Thread AppKit constraint updates!
        if pid <= 0 || pid == getpid() || bundleId == Bundle.main.bundleIdentifier {
            completion(nil)
            return
        }
        guard Self.isAccessibilityAuthorized() else {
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
        // Strict 60ms IPC timeout so an unresponsive app can never stall our background reader.
        // Deliberately do NOT inject `AXManualAccessibility = true` globally into Electron/Chromium apps
        // (forcing full live AX DOM serialization degrades host renderer frame times & IMKit XPC latency!).
        AXUIElementSetMessagingTimeout(appElem, 0.06)

        // 1. Inspect focused UI element FIRST — if it is ANY kind of password/sensitive field, abort immediately!
        let focusedElem = axElementAttribute(appElem, kAXFocusedUIElementAttribute)
        var focusedRect: CGRect? = nil
        var inputPrefix: String? = nil
        var hasVerifiedCaret: Bool = false

        if let focused = focusedElem {
            if isElementSensitive(focused) {
                return .secureBlocked(bundleId: bundleId)
            }
            focusedRect = axFrame(focused)
            if let extracted = extractFocusedInputPrefix(focused, maxChars: maxInputChars) {
                inputPrefix = SensitiveTextRedactor.redactPreservingBoundary(extracted.prefix)
                hasVerifiedCaret = extracted.hasExactCaret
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
                // Only scrape surrounding chat bubbles in chat/messaging layouts (compact bottom input box).
                // Full-page document/note/code editors (Obsidian, Notes, Cursor, VS Code, Xcode, or any tall
                // focused editor >= 45% window height / >= 260pt) already expose their preceding text inside
                // the editor itself, so scraping the window would duplicate document lines & UI tabs!
                let windowRect = axFrame(windowElem)
                if !Self.isFullPageDocumentEditor(bundleId: bundleId, focusedRect: focusedRect, windowRect: windowRect) {
                    chatSnippets = extractChatMessages(
                        from: windowElem,
                        excludingFocused: focusedElem,
                        focusedRect: focusedRect,
                        maxChars: maxChatChars
                    )
                }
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
            hasVerifiedCaretPosition: hasVerifiedCaret,
            chatBackgroundContext: trimmedBg,
            windowTitle: cleanTitle
        )
    }

    /// Identifies full-page document, note, and code editors where surrounding window scraping
    /// would duplicate document paragraphs or pick up tab/breadcrumb UI chrome instead of chat bubbles.
    static func isFullPageDocumentEditor(bundleId: String, focusedRect: CGRect?, windowRect: CGRect?) -> Bool {
        let id = bundleId.lowercased()
        let knownDocEditors = [
            "md.obsidian",
            "com.apple.notes",
            "com.apple.textedit",
            "com.apple.iwork.pages",
            "com.apple.dt.xcode",
            "com.microsoft.word",
            "com.microsoft.vscode",
            "com.todesktop.230313mzl4w4u92", // Cursor
            "abnerworks.typora",
            "notion.id",
        ]
        if knownDocEditors.contains(id)
            || id.contains("obsidian")
            || id.contains("jetbrains")
            || id.contains("sublimetext")
            || id.contains("prodrafts")
            || id.contains("trae") {
            return true
        }
        if let f = focusedRect {
            if f.height >= 260 {
                return true
            }
            if let w = windowRect, w.height > 120, f.height >= w.height * 0.45 {
                return true
            }
        }
        return false
    }

    /// Read text preceding the caret inside `focused` using a 3-tier cascade:
    /// 1. O(1) `AXStringForRange` parameterized query (works cleanly on huge documents & rich editors).
    /// 2. Direct `AXValue` + `AXSelectedTextRange` slicing.
    /// 3. Child `AXStaticText` aggregation for Electron/Chromium `contenteditable` rich-text boxes
    ///    (plus climbing 1–2 editable parent levels when the focused element is an inner paragraph node).
    private func extractFocusedInputPrefix(_ element: AXUIElement, maxChars: Int) -> (prefix: String, hasExactCaret: Bool)? {
        // Try reading caret location via AXSelectedTextRange
        var caretLoc: Int? = nil
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let axVal = rangeRef,
           CFGetTypeID(axVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange), cfRange.location >= 0 {
                caretLoc = cfRange.location
            }
        }

        // Tier 1: O(1) AXStringForRange directly before the caret (avoids copying huge AXValue buffers)
        if let loc = caretLoc {
            if loc == 0 {
                // Check if this is an inner paragraph node inside a multi-paragraph web editor before returning ""
                // Always terminate preceding sibling paragraph with `\n` so `updateImmediateAutoSpaceTail`
                // recognizes the line break and NEVER inserts a leading space at the start of a new Obsidian header/line!
                if let parentPrefix = extractPrecedingSiblingEditorText(from: element, maxChars: maxChars),
                   !parentPrefix.isEmpty {
                    let terminated = parentPrefix.hasSuffix("\n") ? parentPrefix : (parentPrefix + "\n")
                    return (terminated, true)
                }
                return ("", true)
            }
            let start = max(0, loc - maxChars)
            var queryRange = CFRange(location: start, length: loc - start)
            if let axRange = AXValueCreate(.cfRange, &queryRange) {
                var strRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    axRange,
                    &strRef
                ) == .success, let slice = strRef as? String, !slice.isEmpty {
                    return (slice, true)
                }
            }
        }

        // Tier 2: Direct AXValue + caret range slicing (or full tail for small chat/search boxes)
        if let value = axStringAttribute(element, kAXValueAttribute), !value.isEmpty {
            if let loc = caretLoc {
                let ns = value as NSString
                let safeLoc = min(loc, ns.length)
                if safeLoc == 0 { return ("", true) }
                let start = max(0, safeLoc - maxChars)
                return (ns.substring(with: NSRange(location: start, length: safeLoc - start)), true)
            }
            if value.count <= maxChars * 2 {
                // Caret offset unknown: useful for LLM context, must NOT drive same-line auto-spacing!
                return (String(value.suffix(maxChars)), false)
            }
        }

        // Tier 3: Rich-text `contenteditable` / Electron boxes where AXValue is empty and text lives in child AXStaticText nodes
        // Never mark as `hasExactCaret = true`: joined child spans do not guarantee exact cursor line alignment
        // (prevents spurious leading spaces when starting a new Obsidian header or paragraph!).
        let collected = collectInnerEditorText(element, maxChars: maxChars, maxNodes: 48, maxDepth: 6)
        if !collected.isEmpty {
            if let loc = caretLoc, loc > 0 {
                let ns = collected as NSString
                let safeLoc = min(loc, ns.length)
                let start = max(0, safeLoc - maxChars)
                return (ns.substring(with: NSRange(location: start, length: safeLoc - start)), false)
            }
            return (collected.count <= maxChars ? collected : String(collected.suffix(maxChars)), false)
        }

        // If AXValue explicitly exists and is "", confirm empty input box so stale context from an older chat clears
        if let value = axStringAttribute(element, kAXValueAttribute), value.isEmpty {
            return ("", true)
        }
        return nil
    }

    /// Collect visible `AXStaticText` spans inside a rich-text `contenteditable` input box (Electron/Chrome/Lark/Notion).
    private func collectInnerEditorText(_ root: AXUIElement, maxChars: Int, maxNodes: Int, maxDepth: Int) -> String {
        var pieces: [String] = []
        var totalChars = 0
        var visited = 0
        var stack: [(AXUIElement, Int)] = [(root, 0)]

        while !stack.isEmpty && visited < maxNodes && totalChars < maxChars * 2 {
            let (node, depth) = stack.removeLast()
            visited += 1
            if depth > 0 && isElementSensitive(node) { continue }
            let role = axStringAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" {
                if let txt = axStringAttribute(node, kAXValueAttribute), !txt.isEmpty {
                    pieces.append(txt)
                    totalChars += txt.count
                }
                continue
            }
            guard depth < maxDepth, let children = axChildren(node), !children.isEmpty else { continue }
            let slice = children.count > 20 ? children.suffix(20) : children[...]
            for child in slice.reversed() {
                stack.append((child, depth + 1))
            }
        }
        return pieces.joined(separator: "\n")
    }

    /// When the user clicks at position 0 of an inner paragraph node inside a multi-paragraph web/Electron editor,
    /// inspect up to 1 editable parent container (`AXTextArea` / `AXGroup`) to recover preceding paragraph text.
    private func extractPrecedingSiblingEditorText(from element: AXUIElement, maxChars: Int) -> String? {
        let role = axStringAttribute(element, kAXRoleAttribute) ?? ""
        guard role == "AXStaticText" || role == "AXGroup" else { return nil }
        guard let parent = axElementAttribute(element, kAXParentAttribute) else { return nil }
        let parentRole = axStringAttribute(parent, kAXRoleAttribute) ?? ""
        guard parentRole == "AXTextArea" || parentRole == "AXGroup" else { return nil }
        guard !isElementSensitive(parent, cachedRole: parentRole),
              let siblings = axChildren(parent), siblings.count >= 2, siblings.count <= 40 else {
            return nil
        }
        var beforePieces: [String] = []
        for sib in siblings {
            if CFEqual(sib, element) { break }
            let txt = collectInnerEditorText(sib, maxChars: maxChars, maxNodes: 16, maxDepth: 4)
            if !txt.isEmpty {
                beforePieces.append(txt)
            }
        }
        guard !beforePieces.isEmpty else { return nil }
        let joined = beforePieces.joined(separator: "\n")
        return joined.count <= maxChars ? joined : String(joined.suffix(maxChars))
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
            "AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXLink",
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

            // Spatial pruning on container groups: skip left sidebars, right sidebars, and panels below the input box!
            var filteredChildren: [AXUIElement] = []
            filteredChildren.reserveCapacity(children.count)
            for child in children {
                if let inRect = focusedRect, inRect.width > 160, let cf = axFrame(child), cf.width > 20, cf.height > 20 {
                    // Container is strictly to the left of the input pane -> sidebar, skip!
                    if cf.maxX < inRect.minX - 50 {
                        continue
                    }
                    // Container is strictly to the right of the input pane -> inspector/thread sidebar, skip!
                    if cf.minX > inRect.maxX + 100 {
                        continue
                    }
                    // Container is strictly below the input box -> footer/status bar, skip!
                    if cf.minY > inRect.maxY + 24 {
                        continue
                    }
                }
                filteredChildren.append(child)
            }

            // Push in reverse order onto DFS stack; for long chat lists (> 24 children),
            // prioritize the LAST 28 items (most recent messages at the bottom of the chat!)
            let slice: ArraySlice<AXUIElement>
            if filteredChildren.count > 28 && (role == "AXList" || role == "AXTable" || role == "AXScrollArea" || role == "AXGroup" || role == "AXWebArea") {
                slice = filteredChildren.suffix(28)
            } else {
                slice = filteredChildren[...]
            }

            // Don't charge depth budget for transparent single-child wrapper AXGroups (common in React/Electron DOMs!)
            let nextDepth = (filteredChildren.count == 1 && (role == "AXGroup" || role == "AXScrollArea" || role == "AXWebArea"))
                ? depth
                : (depth + 1)

            // Push earlier items first so the most recent items get visited / collected cleanly
            for child in slice.reversed() {
                stack.append((child, nextDepth))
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
            let piece = item.text.count > 160 ? String(item.text.prefix(160)) : item.text
            if totalLen + piece.count > maxChars && !selectedReversed.isEmpty {
                break
            }
            selectedReversed.append(piece)
            totalLen += piece.count + 3
            if selectedReversed.count >= 10 { break }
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
