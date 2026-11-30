import SwiftUI
import AppKit
import SmartPinyinCore

/// Visual palette defining Sogou-inspired candidate and status window themes.
public struct SogouPalette: Sendable {
    public let cardBackground: Color
    public let cardBorder: Color
    public let divider: Color
    public let preeditText: Color
    public let secondaryHintText: Color
    public let candidateText: Color
    public let candidateIndex: Color
    public let selectedText: Color
    public let selectedIndex: Color
    public let selectedBackground: Color
    public let accent: Color
    public let aiBadgeBackground: Color
    public let aiBadgeText: Color
    public let schemeBadgeBackground: Color
    public let schemeBadgeText: Color
    public let contextBadgeBackground: Color
    public let contextBadgeText: Color
    public let mutedText: Color
    public let shadowColor: Color
    public let isDark: Bool

    public static func palette(for style: SogouThemeStyle) -> SogouPalette {
        switch style {
        case .sogouBlue:
            return SogouPalette(
                cardBackground: Color(red: 0.992, green: 0.995, blue: 1.0, opacity: 0.97),
                cardBorder: Color(red: 0.84, green: 0.88, blue: 0.95),
                divider: Color(red: 0.91, green: 0.93, blue: 0.96),
                preeditText: Color(red: 0.09, green: 0.45, blue: 0.96),
                secondaryHintText: Color(red: 0.45, green: 0.52, blue: 0.62),
                candidateText: Color(red: 0.14, green: 0.17, blue: 0.22),
                candidateIndex: Color(red: 0.52, green: 0.58, blue: 0.66),
                selectedText: Color(red: 0.08, green: 0.44, blue: 0.96),
                selectedIndex: Color(red: 0.08, green: 0.44, blue: 0.96),
                selectedBackground: Color(red: 0.91, green: 0.95, blue: 1.0),
                accent: Color(red: 0.09, green: 0.47, blue: 1.0),
                aiBadgeBackground: Color(red: 1.0, green: 0.93, blue: 0.89),
                aiBadgeText: Color(red: 0.93, green: 0.34, blue: 0.14),
                schemeBadgeBackground: Color(red: 0.92, green: 0.95, blue: 1.0),
                schemeBadgeText: Color(red: 0.09, green: 0.44, blue: 0.94),
                contextBadgeBackground: Color(red: 0.92, green: 0.98, blue: 0.94),
                contextBadgeText: Color(red: 0.10, green: 0.55, blue: 0.31),
                mutedText: Color(red: 0.54, green: 0.59, blue: 0.67),
                shadowColor: Color.black.opacity(0.16),
                isDark: false
            )

        case .sogouOrange:
            return SogouPalette(
                cardBackground: Color(red: 1.0, green: 0.996, blue: 0.992, opacity: 0.97),
                cardBorder: Color(red: 0.96, green: 0.85, blue: 0.80),
                divider: Color(red: 0.96, green: 0.91, blue: 0.88),
                preeditText: Color(red: 0.96, green: 0.33, blue: 0.14),
                secondaryHintText: Color(red: 0.56, green: 0.48, blue: 0.44),
                candidateText: Color(red: 0.16, green: 0.14, blue: 0.14),
                candidateIndex: Color(red: 0.58, green: 0.52, blue: 0.49),
                selectedText: Color(red: 0.95, green: 0.32, blue: 0.13),
                selectedIndex: Color(red: 0.95, green: 0.32, blue: 0.13),
                selectedBackground: Color(red: 1.0, green: 0.94, blue: 0.90),
                accent: Color(red: 1.0, green: 0.35, blue: 0.17),
                aiBadgeBackground: Color(red: 0.92, green: 0.95, blue: 1.0),
                aiBadgeText: Color(red: 0.10, green: 0.45, blue: 0.92),
                schemeBadgeBackground: Color(red: 1.0, green: 0.93, blue: 0.89),
                schemeBadgeText: Color(red: 0.92, green: 0.32, blue: 0.13),
                contextBadgeBackground: Color(red: 0.93, green: 0.98, blue: 0.94),
                contextBadgeText: Color(red: 0.12, green: 0.54, blue: 0.30),
                mutedText: Color(red: 0.58, green: 0.52, blue: 0.49),
                shadowColor: Color(red: 0.28, green: 0.10, blue: 0.04).opacity(0.16),
                isDark: false
            )

        case .minimalDark:
            return SogouPalette(
                cardBackground: Color(red: 0.12, green: 0.13, blue: 0.16, opacity: 0.96),
                cardBorder: Color.white.opacity(0.13),
                divider: Color.white.opacity(0.09),
                preeditText: Color(red: 0.42, green: 0.72, blue: 1.0),
                secondaryHintText: Color(red: 0.62, green: 0.67, blue: 0.75),
                candidateText: Color(red: 0.93, green: 0.95, blue: 0.98),
                candidateIndex: Color(red: 0.55, green: 0.60, blue: 0.69),
                selectedText: Color(red: 0.46, green: 0.76, blue: 1.0),
                selectedIndex: Color(red: 0.46, green: 0.76, blue: 1.0),
                selectedBackground: Color(red: 0.18, green: 0.31, blue: 0.48, opacity: 0.55),
                accent: Color(red: 0.34, green: 0.66, blue: 1.0),
                aiBadgeBackground: Color(red: 0.98, green: 0.45, blue: 0.22, opacity: 0.22),
                aiBadgeText: Color(red: 1.0, green: 0.62, blue: 0.42),
                schemeBadgeBackground: Color.white.opacity(0.10),
                schemeBadgeText: Color(red: 0.72, green: 0.85, blue: 1.0),
                contextBadgeBackground: Color(red: 0.18, green: 0.65, blue: 0.42, opacity: 0.22),
                contextBadgeText: Color(red: 0.48, green: 0.90, blue: 0.66),
                mutedText: Color(red: 0.56, green: 0.61, blue: 0.69),
                shadowColor: Color.black.opacity(0.45),
                isDark: true
            )
        }
    }
}
