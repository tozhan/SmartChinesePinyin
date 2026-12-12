import Foundation

/// Normalized primary modifier flags relevant to standalone modifier tap detection.
/// Deliberately ignores Caps Lock / Fn / NumPad flags so Caps Lock never breaks Shift tap detection.
public struct PrimaryModifierMask: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let shift = PrimaryModifierMask(rawValue: 1 << 0)
    public static let control = PrimaryModifierMask(rawValue: 1 << 1)
    public static let option = PrimaryModifierMask(rawValue: 1 << 2)
    public static let command = PrimaryModifierMask(rawValue: 1 << 3)

    /// Map macOS Carbon hardware keyCodes for modifier keys to their primary modifier flag.
    public static func flag(forKeyCode keyCode: UInt16) -> PrimaryModifierMask? {
        switch keyCode {
        case 0x38, 0x3C: return .shift    // kVK_Shift (56), kVK_RightShift (60)
        case 0x37, 0x36: return .command  // kVK_Command (55), kVK_RightCommand (54)
        case 0x3A, 0x3D: return .option   // kVK_Option (58), kVK_RightOption (61)
        case 0x3B, 0x3E: return .control  // kVK_Control (59), kVK_RightControl (62)
        default: return nil
        }
    }
}

/// Unified, timestamp-aware standalone modifier tap detector shared across
/// `IMKInputController`, global mouse/scroll/keyboard monitors, and `CGEventTap`.
///
/// Prevents false Chinese/English toggles (or false accept-key triggers) on:
/// - Shift + letter (capitalization) and Shift + symbol
/// - Shift + Arrow / Home / End / PageUp / PageDown (keyboard text selection)
/// - Shift + Mouse click / drag / scroll (mouse text selection / horizontal scroll)
/// - Multi-modifier chords (Cmd+Shift, Ctrl+Shift, Opt+Shift, Left+Right Shift)
/// - Long modifier holds (e.g. holding Shift > 0.40s while aiming mouse or thinking)
/// - Duplicate event delivery across IMKit controller + global event monitor
public final class ModifierTapDetector {
    private struct PendingTap {
        let keyCode: UInt16
        let flag: PrimaryModifierMask
        let downTime: TimeInterval
        let eventTimestamp: TimeInterval
    }

    /// Maximum hold duration (seconds) for a modifier press+release to count as a standalone tap.
    public var maxTapDuration: TimeInterval

    /// Minimum interval (seconds) between two triggered taps of the same key to suppress duplicate delivery.
    public var dedupWindow: TimeInterval

    /// Maximum interval (seconds) between two consecutive standalone modifier taps to trigger a double-tap toggle.
    public var doubleTapInterval: TimeInterval

    private var pending: PendingTap?
    private var lastDisqualifyingTime: TimeInterval = 0
    private var lastTriggeredKeyCode: UInt16?
    private var lastTriggeredTime: TimeInterval = 0
    private var lastTriggeredEventTimestamp: TimeInterval = -1
    private var lastDoubleTapGroup: PrimaryModifierMask?
    private var lastDoubleTapTime: TimeInterval = 0

    public init(
        maxTapDuration: TimeInterval = 0.40,
        dedupWindow: TimeInterval = 0.04,
        doubleTapInterval: TimeInterval = 0.45
    ) {
        self.maxTapDuration = maxTapDuration
        self.dedupWindow = dedupWindow
        self.doubleTapInterval = doubleTapInterval
    }

    /// Record any non-modifier activity (keyDown, responder command, mouse click/drag, scroll)
    /// that disqualifies an in-progress standalone modifier tap.
    public func noteDisqualifyingActivity(at time: TimeInterval, eventTimestamp: TimeInterval = 0) {
        let effectiveTime = Self.normalizedEventTime(eventTimestamp: eventTimestamp, fallbackNow: time)
        if effectiveTime > lastDisqualifyingTime {
            lastDisqualifyingTime = effectiveTime
        }
        pending = nil
        lastDoubleTapGroup = nil
        lastDoubleTapTime = 0
    }

    /// Clear any in-progress modifier tap (e.g., on focus change / deactivation).
    public func resetPending() {
        pending = nil
        lastDoubleTapGroup = nil
        lastDoubleTapTime = 0
    }

    /// Record a clean standalone modifier tap completion for `group` and return `true` ONLY when it completes
    /// a consecutive double-tap within `doubleTapInterval` (with no intervening key/mouse activity).
    /// Resets the counter on trigger so a triple-tap never immediately toggles back.
    public func consumeDoubleTap(
        for group: PrimaryModifierMask,
        at time: TimeInterval,
        eventTimestamp: TimeInterval = 0
    ) -> Bool {
        let tapTime = Self.normalizedEventTime(eventTimestamp: eventTimestamp, fallbackNow: time)
        if lastDoubleTapGroup == group,
           lastDoubleTapTime > 0,
           lastDisqualifyingTime < lastDoubleTapTime,
           tapTime >= lastDoubleTapTime,
           (tapTime - lastDoubleTapTime) <= doubleTapInterval {
            lastDoubleTapGroup = nil
            lastDoubleTapTime = 0
            return true
        }
        lastDoubleTapGroup = group
        lastDoubleTapTime = tapTime
        return false
    }

    /// Convenience wrapper for consecutive double-Shift tap detection.
    public func consumeDoubleShiftTap(at time: TimeInterval, eventTimestamp: TimeInterval = 0) -> Bool {
        consumeDoubleTap(for: .shift, at: time, eventTimestamp: eventTimestamp)
    }

    /// Convenience wrapper for consecutive double-Command (⌘ ⌘) tap detection.
    public func consumeDoubleCommandTap(at time: TimeInterval, eventTimestamp: TimeInterval = 0) -> Bool {
        consumeDoubleTap(for: .command, at: time, eventTimestamp: eventTimestamp)
    }

    /// Process a modifier `flagsChanged` event from either `IMKInputController` or the global monitor.
    /// Returns the tapped modifier `keyCode` ONLY when a clean standalone tap just completed; otherwise `nil`.
    @discardableResult
    public func handleFlagsChanged(
        keyCode: UInt16,
        activeModifiers: PrimaryModifierMask,
        time: TimeInterval,
        eventTimestamp: TimeInterval = 0,
        externalDisqualifyingTime: TimeInterval = 0,
        anyMouseButtonPressed: Bool = false
    ) -> UInt16? {
        if externalDisqualifyingTime > lastDisqualifyingTime {
            lastDisqualifyingTime = externalDisqualifyingTime
        }

        guard let expectedFlag = PrimaryModifierMask.flag(forKeyCode: keyCode) else {
            noteDisqualifyingActivity(at: time)
            return nil
        }

        // Case 1: Clean single-modifier press down (no other primary modifiers held)
        if activeModifiers == expectedFlag {
            if anyMouseButtonPressed {
                noteDisqualifyingActivity(at: time)
                return nil
            }
            let effectiveDownTime = Self.normalizedEventTime(eventTimestamp: eventTimestamp, fallbackNow: time)
            if let existing = pending {
                // Ignore duplicate delivery of the same physical press across controller + global monitor
                if existing.keyCode == keyCode &&
                    ((eventTimestamp > 0 && abs(existing.eventTimestamp - eventTimestamp) < 0.025)
                     || abs(existing.downTime - effectiveDownTime) < 0.025) {
                    return nil
                }
                // Another modifier (e.g. Left Shift then Right Shift) pressed concurrently -> disqualify
                noteDisqualifyingActivity(at: time)
                return nil
            }
            // Refuse to re-arm from a stale/delayed press event predating a disqualifying event or completed tap
            if effectiveDownTime <= lastDisqualifyingTime || effectiveDownTime <= lastTriggeredTime {
                return nil
            }
            pending = PendingTap(
                keyCode: keyCode,
                flag: expectedFlag,
                downTime: effectiveDownTime,
                eventTimestamp: eventTimestamp
            )
            return nil
        }

        // Case 2: Clean release of the exact pending modifier (all primary modifiers now released)
        if activeModifiers.isEmpty {
            guard let cur = pending, cur.keyCode == keyCode else {
                pending = nil
                return nil
            }
            pending = nil

            if anyMouseButtonPressed {
                return nil
            }
            if lastDisqualifyingTime >= cur.downTime {
                return nil
            }
            let effectiveUpTime = Self.normalizedEventTime(eventTimestamp: eventTimestamp, fallbackNow: time)
            let holdDuration = effectiveUpTime - cur.downTime
            if holdDuration < 0 || holdDuration > maxTapDuration {
                return nil
            }
            if lastTriggeredKeyCode == keyCode {
                if eventTimestamp > 0 && abs(lastTriggeredEventTimestamp - eventTimestamp) < 0.025 {
                    return nil
                }
                if (time - lastTriggeredTime) <= dedupWindow {
                    return nil
                }
            }

            lastTriggeredKeyCode = keyCode
            lastTriggeredTime = effectiveUpTime
            lastTriggeredEventTimestamp = eventTimestamp
            return keyCode
        }

        // Case 3: Another primary modifier is active concurrently (Cmd+Shift, Ctrl+Shift, Opt+Shift, etc.)
        noteDisqualifyingActivity(at: time)
        return nil
    }

    private static func normalizedEventTime(eventTimestamp: TimeInterval, fallbackNow: TimeInterval) -> TimeInterval {
        if eventTimestamp > 0 && abs(eventTimestamp - fallbackNow) < 5.0 {
            return min(eventTimestamp, fallbackNow)
        }
        return fallbackNow
    }
}
