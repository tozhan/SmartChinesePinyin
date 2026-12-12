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

    public static func palette(for style: SogouThemeStyle, isChineseMode: Bool = true) -> SogouPalette {
        if !isChineseMode {
            return englishPalette(for: style)
        }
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

    /// Distinct Emerald-Teal palette for English input mode so Chinese (blue/orange) vs English (emerald-teal)
    /// is unmistakable at a glance in both light and dark themes.
    private static func englishPalette(for style: SogouThemeStyle) -> SogouPalette {
        switch style {
        case .minimalDark:
            return SogouPalette(
                cardBackground: Color(red: 0.08, green: 0.15, blue: 0.14, opacity: 0.96),
                cardBorder: Color(red: 0.22, green: 0.76, blue: 0.58, opacity: 0.44),
                divider: Color(red: 0.25, green: 0.78, blue: 0.60, opacity: 0.18),
                preeditText: Color(red: 0.34, green: 0.90, blue: 0.70),
                secondaryHintText: Color(red: 0.56, green: 0.74, blue: 0.68),
                candidateText: Color(red: 0.92, green: 0.98, blue: 0.95),
                candidateIndex: Color(red: 0.48, green: 0.68, blue: 0.62),
                selectedText: Color(red: 0.40, green: 0.95, blue: 0.75),
                selectedIndex: Color(red: 0.40, green: 0.95, blue: 0.75),
                selectedBackground: Color(red: 0.10, green: 0.38, blue: 0.30, opacity: 0.68),
                accent: Color(red: 0.16, green: 0.78, blue: 0.58),
                aiBadgeBackground: Color(red: 0.96, green: 0.68, blue: 0.22, opacity: 0.22),
                aiBadgeText: Color(red: 1.0, green: 0.78, blue: 0.38),
                schemeBadgeBackground: Color(red: 0.12, green: 0.64, blue: 0.48),
                schemeBadgeText: .white,
                contextBadgeBackground: Color(red: 0.16, green: 0.62, blue: 0.46, opacity: 0.24),
                contextBadgeText: Color(red: 0.50, green: 0.92, blue: 0.74),
                mutedText: Color(red: 0.52, green: 0.68, blue: 0.63),
                shadowColor: Color.black.opacity(0.45),
                isDark: true
            )

        case .sogouBlue, .sogouOrange:
            return SogouPalette(
                cardBackground: Color(red: 0.955, green: 0.995, blue: 0.978, opacity: 0.97),
                cardBorder: Color(red: 0.52, green: 0.82, blue: 0.71),
                divider: Color(red: 0.82, green: 0.93, blue: 0.88),
                preeditText: Color(red: 0.04, green: 0.50, blue: 0.37),
                secondaryHintText: Color(red: 0.36, green: 0.56, blue: 0.49),
                candidateText: Color(red: 0.10, green: 0.20, blue: 0.17),
                candidateIndex: Color(red: 0.42, green: 0.60, blue: 0.54),
                selectedText: Color(red: 0.03, green: 0.46, blue: 0.34),
                selectedIndex: Color(red: 0.03, green: 0.46, blue: 0.34),
                selectedBackground: Color(red: 0.84, green: 0.96, blue: 0.91),
                accent: Color(red: 0.06, green: 0.62, blue: 0.46),
                aiBadgeBackground: Color(red: 1.0, green: 0.95, blue: 0.84),
                aiBadgeText: Color(red: 0.78, green: 0.42, blue: 0.04),
                schemeBadgeBackground: Color(red: 0.06, green: 0.58, blue: 0.43),
                schemeBadgeText: .white,
                contextBadgeBackground: Color(red: 0.88, green: 0.96, blue: 0.93),
                contextBadgeText: Color(red: 0.06, green: 0.48, blue: 0.36),
                mutedText: Color(red: 0.42, green: 0.58, blue: 0.52),
                shadowColor: Color(red: 0.02, green: 0.22, blue: 0.16).opacity(0.18),
                isDark: false
            )
        }
    }
}

/// Native macOS translucent frosted glass material (`NSVisualEffectView`) for behind-window vibrancy.
public struct FrostedBackdropView: NSViewRepresentable {
    public let isDark: Bool
    public let cornerRadius: CGFloat

    public init(isDark: Bool, cornerRadius: CGFloat) {
        self.isDark = isDark
        self.cornerRadius = cornerRadius
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        applyStyle(to: view)
        return view
    }

    public func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.layer?.cornerRadius = cornerRadius
        applyStyle(to: view)
    }

    public static func dismantleNSView(_ view: NSVisualEffectView, coordinator: ()) {
        // Explicitly deactivate behind-window blur before removal so macOS WindowServer clears blur state
        view.state = .inactive
        view.blendingMode = .withinWindow
        view.isHidden = true
    }

    private func applyStyle(to view: NSVisualEffectView) {
        view.material = isDark ? .hudWindow : .menu
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }
}

/// Shared frosted/solid translucent card backdrop used by both the candidate panel and status bar pill.
struct FrostedCardBackdrop<ShapeType: InsettableShape>: View {
    let shape: ShapeType
    let cornerRadius: CGFloat
    let palette: SogouPalette
    let useFrostedGlass: Bool
    let borderOpacity: Double
    var borderLineWidth: CGFloat = 1

    var body: some View {
        ZStack {
            if useFrostedGlass {
                FrostedBackdropView(isDark: palette.isDark, cornerRadius: cornerRadius)
                shape.fill(palette.cardBackground.opacity(palette.isDark ? 0.30 : 0.32))
            } else {
                shape.fill(palette.cardBackground.opacity(1.0))
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(palette.cardBorder.opacity(borderOpacity), lineWidth: borderLineWidth))
    }
}

/// Shared AppKit configuration for borderless, non-activating IME floating panels.
@MainActor
enum FloatingPanelSupport {
    static func configure<P: NSPanel>(
        _ panel: P,
        contentView: NSView,
        level: NSWindow.Level
    ) -> P {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = contentView
        return panel
    }

    /// Tear down an existing floating panel and replace it with a freshly created instance so macOS
    /// WindowServer discards any lingering behind-window Gaussian blur backdrop when vibrancy toggles.
    static func replaceSurface<P: NSPanel>(oldPanel: P, buildFresh: () -> P) -> P {
        let oldFrame = oldPanel.frame
        let wasVisible = oldPanel.isVisible
        oldPanel.orderOut(nil)
        oldPanel.contentView = nil
        oldPanel.close()

        let fresh = buildFresh()
        fresh.setFrame(oldFrame, display: false)
        if wasVisible {
            fresh.orderFrontRegardless()
        }
        return fresh
    }
}
