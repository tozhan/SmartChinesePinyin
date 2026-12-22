import Foundation

/// Retained text history for a single user task/client session.
public struct TaskContext: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var title: String
    /// Text actively typed / present before the caret in the focused input box.
    public var text: String
    /// Ephemeral redacted background context from the active window/chat area (never persisted to disk).
    public var windowBackground: String
    /// Last seen window title (used to detect switching conversations within the same chat app).
    public var lastWindowTitle: String
    public var commitCount: Int
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        text: String = "",
        windowBackground: String = "",
        lastWindowTitle: String = "",
        commitCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.text = text
        self.windowBackground = windowBackground
        self.lastWindowTitle = lastWindowTitle
        self.commitCount = commitCount
        self.updatedAt = updatedAt
    }
}

/// Manages per-task retained input context completely locally in memory.
///
/// Key feature: "预测的时候不仅可以参考我的拼音输入，也能参考我在当前任务中，之前已经保留的输入"
/// - Maintains an isolated rolling context per task/app session (keyed by active app bundle ID).
/// - Tracks commits, backspaces, and optional host-app surrounding text before the caret.
public final class TaskContextStore: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: TaskContext] = [:]
    private var activeTaskId: String = "default"
    public var maxContextChars: Int
    public var maxRetainedTasks: Int

    public init(maxContextChars: Int = 512, maxRetainedTasks: Int = 12) {
        self.maxContextChars = maxContextChars
        self.maxRetainedTasks = max(2, maxRetainedTasks)
        tasks["default"] = TaskContext(id: "default", title: "默认任务")
    }

    public var currentTaskId: String {
        lock.lock()
        defer { lock.unlock() }
        return activeTaskId
    }

    /// Switch to (or lazily create) a task context, e.g., when switching apps or task tabs.
    @discardableResult
    public func activateTask(id: String, title: String? = nil) -> TaskContext {
        lock.lock()
        defer { lock.unlock() }
        activeTaskId = id
        if var existing = tasks[id] {
            if let title, !title.isEmpty {
                existing.title = title
            }
            existing.updatedAt = Date()
            tasks[id] = existing
            return existing
        } else {
            let created = TaskContext(id: id, title: title ?? id)
            tasks[id] = created
            evictOverflowTasksLocked()
            return created
        }
    }

    private func evictOverflowTasksLocked() {
        while tasks.count > maxRetainedTasks {
            guard let oldestKey = tasks
                .filter({ $0.key != activeTaskId })
                .min(by: { $0.value.updatedAt < $1.value.updatedAt })?
                .key else {
                break
            }
            tasks.removeValue(forKey: oldestKey)
        }
    }

    /// Append newly committed text to the active task's retained history.
    public func appendCommitted(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var ctx = tasks[activeTaskId] ?? TaskContext(id: activeTaskId, title: activeTaskId)
        ctx.text += text
        if ctx.text.count > maxContextChars {
            ctx.text = String(ctx.text.suffix(maxContextChars))
        }
        ctx.commitCount += 1
        ctx.updatedAt = Date()
        tasks[activeTaskId] = ctx
    }

    /// Update retained context when the user presses Backspace outside composition.
    public func handleBackspace(count: Int = 1) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var ctx = tasks[activeTaskId], !ctx.text.isEmpty else { return }
        let dropCount = min(count, ctx.text.count)
        ctx.text.removeLast(dropCount)
        ctx.updatedAt = Date()
        tasks[activeTaskId] = ctx
    }

    /// Synchronize with surrounding text read directly from the host editor before the caret
    /// (e.g., via `IMKTextInput.attributedSubstring`).
    public func syncSurroundingPrefix(_ surroundingText: String) {
        lock.lock()
        defer { lock.unlock() }
        var ctx = tasks[activeTaskId] ?? TaskContext(id: activeTaskId, title: activeTaskId)
        let trimmed = surroundingText.count > maxContextChars
            ? String(surroundingText.suffix(maxContextChars))
            : surroundingText
        if ctx.text != trimmed {
            ctx.text = trimmed
            ctx.updatedAt = Date()
            tasks[activeTaskId] = ctx
        }
    }

    /// Update ephemeral window/chat background context (already redacted by `SensitiveTextRedactor`).
    /// If the window title changed within the same app (e.g. switching Lark/WeChat chat groups),
    /// clears stale typed history from the previous conversation when no fresh input box prefix is provided.
    public func setWindowBackground(_ background: String, windowTitle: String = "", resetTypedIfTitleChanged: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        var ctx = tasks[activeTaskId] ?? TaskContext(id: activeTaskId, title: activeTaskId)
        if resetTypedIfTitleChanged && !windowTitle.isEmpty && !ctx.lastWindowTitle.isEmpty && ctx.lastWindowTitle != windowTitle {
            ctx.text = ""
        }
        if !windowTitle.isEmpty {
            ctx.lastWindowTitle = windowTitle
        }
        let trimmedBg = background.count > 420 ? String(background.suffix(420)) : background
        ctx.windowBackground = trimmedBg
        ctx.updatedAt = Date()
        tasks[activeTaskId] = ctx
    }

    /// Clear retained context for the active task.
    public func clearActiveTask() {
        lock.lock()
        defer { lock.unlock() }
        guard var ctx = tasks[activeTaskId] else { return }
        ctx.text = ""
        ctx.windowBackground = ""
        ctx.commitCount = 0
        ctx.updatedAt = Date()
        tasks[activeTaskId] = ctx
    }

    /// Clear only the ephemeral window/chat background (e.g. when entering a password field).
    public func clearWindowBackground() {
        lock.lock()
        defer { lock.unlock() }
        guard var ctx = tasks[activeTaskId] else { return }
        ctx.windowBackground = ""
        tasks[activeTaskId] = ctx
    }

    /// Retrieve the current task's typed/input-box context text (up to `maxChars` trailing characters).
    public func currentContextText(maxChars: Int? = nil) -> String {
        lock.lock()
        defer { lock.unlock() }
        let text = tasks[activeTaskId]?.text ?? ""
        let limit = maxChars ?? maxContextChars
        if text.count <= limit { return text }
        return String(text.suffix(limit))
    }

    /// Retrieve the current task's ephemeral window/chat background context.
    public func currentWindowBackground() -> String {
        lock.lock()
        defer { lock.unlock() }
        return tasks[activeTaskId]?.windowBackground ?? ""
    }

    /// Combine ephemeral chat/window background + current input-box text cleanly for local LLM inference.
    /// The typed text is ALWAYS placed last so the LLM predicts the direct continuation of the user's cursor,
    /// while attending to the recent chat messages & window title right before it.
    public func combinedLLMContext(maxChars: Int? = nil, extraSuffix: String = "") -> String {
        lock.lock()
        let ctx = tasks[activeTaskId]
        let bg = ctx?.windowBackground ?? ""
        let typed = (ctx?.text ?? "") + extraSuffix
        let limit = maxChars ?? maxContextChars
        lock.unlock()

        if bg.isEmpty {
            return typed.count <= limit ? typed : String(typed.suffix(limit))
        }
        if typed.isEmpty {
            let trimmedBg = bg.count <= limit ? bg : String(bg.suffix(limit))
            return trimmedBg + "\n"
        }

        // Deduplicate any background snippets that already appear inside `typed` (prevents double-counting
        // when an editor/web app exposes the same lines in both window background and focused input prefix).
        let dedupedBg = Self.deduplicateBackground(bg, against: typed)
        if dedupedBg.isEmpty {
            return typed.count <= limit ? typed : String(typed.suffix(limit))
        }

        // Reserve guaranteed room for the user's immediate typed text before the cursor
        let typedTail = typed.count <= limit ? typed : String(typed.suffix(limit))
        let remainingForBg = max(0, limit - typedTail.count - 1)
        if remainingForBg < 12 {
            return typedTail
        }
        let bgSlice = dedupedBg.count <= remainingForBg ? dedupedBg : String(dedupedBg.suffix(remainingForBg))
        return bgSlice + "\n" + typedTail
    }

    private static func deduplicateBackground(_ bg: String, against typed: String) -> String {
        let segments = bg.components(separatedBy: " | ")
        var kept: [String] = []
        for seg in segments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Keep bracketed window titles (`[New Week]`) unless verbatim inside typed;
            // drop body snippets (>= 4 chars) already contained in `typed`.
            if trimmed.count >= 4 && typed.contains(trimmed) {
                continue
            }
            kept.append(trimmed)
        }
        return kept.joined(separator: " | ")
    }

    /// Short human-readable tail for displaying in the status bar / preferences preview.
    public func currentWindowBackgroundTail(maxChars: Int = 36) -> String {
        let raw = currentWindowBackground()
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if raw.count <= maxChars { return raw }
        return "…" + String(raw.suffix(maxChars))
    }

    /// Short human-readable tail for displaying in the Sogou status bar / preedit indicator.
    public func currentContextTail(maxChars: Int = 18) -> String {
        let raw = currentContextText(maxChars: maxChars + 8)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if raw.count <= maxChars { return raw }
        return "…" + String(raw.suffix(maxChars))
    }
}
