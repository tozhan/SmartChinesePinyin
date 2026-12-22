import AppKit
import CoreGraphics
import SwiftUI
import SmartPinyinCore

/// Observable view model bridged into the floating Sogou-style NSPanel.
@MainActor
public final class CandidatePanelViewModel: ObservableObject {
    @Published public var snapshot: InputStateSnapshot = .empty
    @Published public var theme: SogouThemeStyle = .sogouBlue
    @Published public var layout: CandidateLayout = .grid3x3
    @Published public var showLatencyBadge: Bool = true
    @Published public var opacity: Double = 0.76
    @Published public var useFrostedGlass: Bool = false
    @Published public var compactMode: Bool = true
    @Published public var acceptKeyBadge: String = "Tab"
    @Published public var feedbackMessage: String? = nil

    public var onSelectPageOffset: ((Int) -> Void)?
    public var onDeletePageOffset: ((Int) -> Void)?
    public var onPreviousPage: (() -> Void)?
    public var onNextPage: (() -> Void)?
    public var onDismiss: (() -> Void)?
    public var onAutoHidden: (() -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?
    public var onRenderedSizeChanged: ((CGSize) -> Void)?

    public init() {}
}

/// Non-activating macOS floating candidate panel styled after modern Sogou Pinyin,
/// with anti-occlusion features:
/// - Native macOS frosted-glass translucency with configurable opacity (see-through backdrop, sharp text)
/// - Ultra-compact single-row mini pill for `.nextPredict` AI auto-recommendations
/// - Idle auto-fade & hide timer for `.nextPredict` (pauses while hovered so mouse selection never glitches)
/// - Three positioning modes: Smart Follow Caret / Avoid Active Window / Bottom Docked
@MainActor
public final class SogouCandidatePanelController {
    private var panel: NSPanel
    public let viewModel: CandidatePanelViewModel
    private var hostingView: NSHostingView<SogouCandidateCardView>
    private var lastAnchorRect: NSRect = .zero
    private var autoHideWorkItem: DispatchWorkItem?
    private var feedbackWorkItem: DispatchWorkItem?
    private var fadeGeneration: UInt64 = 0
    private var isPointerHovering: Bool = false
    private var lastAutoHideSeconds: Double = 4.0
    private var lastUseFrostedGlass: Bool = false
    private var cachedWindowFrame: NSRect?
    private var cachedWindowPID: pid_t = 0
    private var cachedWindowTime: TimeInterval = 0
    private var lastContentSignature: String = ""
    /// Monotonic minimum card width within a single composition session (reset on `hide()`) so the 3x3
    /// candidate card NEVER flashes narrower/wider by a few pixels when candidates update mid-word!
    private var sessionMinWidth: CGFloat = 0
    private var lastSettingsForResize: SmartPinyinSettings = SmartPinyinSettings()
    private var lastExplicitHostWindow: NSRect? = nil

    /// Outer padding inside the borderless NSPanel reserved for the soft drop shadow.
    fileprivate static let shadowInset: CGFloat = 8

    public init() {
        let vm = CandidatePanelViewModel()
        self.viewModel = vm
        let hosting = NSHostingView(rootView: SogouCandidateCardView(viewModel: vm))
        hosting.sizingOptions = [.intrinsicContentSize]
        self.hostingView = hosting
        self.panel = Self.makePanel(contentView: hosting)

        vm.onHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }
        vm.onDismiss = { [weak self] in
            self?.hide()
        }
        vm.onRenderedSizeChanged = { [weak self] renderedSize in
            self?.syncPanelSizeToRendered(renderedSize)
        }
    }

    private func syncPanelSizeToRendered(_ renderedSize: CGSize) {
        guard panel.isVisible, renderedSize.width > 40, renderedSize.height > 20 else { return }
        let mode = viewModel.snapshot.mode
        let minW: CGFloat = (mode == .nextPredict) ? 180 : 220
        let minH: CGFloat = (mode == .nextPredict) ? 44 : 54
        let targetSize = NSSize(
            width: max(minW, ceil(renderedSize.width) + 2),
            height: max(minH, ceil(renderedSize.height) + 2)
        )
        if abs(targetSize.width - panel.frame.size.width) > 1.0 ||
            abs(targetSize.height - panel.frame.size.height) > 1.0 {
            positionPanel(
                size: targetSize,
                near: lastAnchorRect,
                mode: lastSettingsForResize.candidatePositionMode,
                explicitHostWindow: lastExplicitHostWindow
            )
        }
    }

    private static func makePanel(contentView: NSView) -> NSPanel {
        let panel = FloatingPanelSupport.configure(
            NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 280, height: 64),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            ),
            contentView: contentView,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 2)
        )
        panel.ignoresMouseEvents = false
        return panel
    }

    /// Recreate the underlying NSPanel when frosted glass is toggled off/on so macOS WindowServer
    /// completely discards any lingering behind-window Gaussian blur backdrop attached to the old window.
    private func rebuildPanelSurface() {
        self.panel = FloatingPanelSupport.replaceSurface(oldPanel: panel) {
            let freshHosting = NSHostingView(rootView: SogouCandidateCardView(viewModel: viewModel))
            freshHosting.sizingOptions = [.intrinsicContentSize]
            self.hostingView = freshHosting
            return Self.makePanel(contentView: freshHosting)
        }
    }

    private var targetPanelAlpha: CGFloat {
        guard viewModel.useFrostedGlass else {
            return 1.0
        }
        let base = min(0.95, max(0.45, viewModel.opacity))
        // Slightly lighter in idle auto-recommend mode so underlying content stays easy to read
        let raw = (viewModel.snapshot.mode == .nextPredict) ? max(0.42, base - 0.06) : base
        return CGFloat(raw)
    }

    public func update(
        snapshot: InputStateSnapshot,
        settings: SmartPinyinSettings,
        anchorRect: NSRect? = nil,
        hostWindowFrame: NSRect? = nil
    ) {
        let frostedChanged = (lastUseFrostedGlass != settings.useFrostedGlass)
        lastUseFrostedGlass = settings.useFrostedGlass

        viewModel.snapshot = snapshot
        viewModel.theme = settings.theme
        viewModel.layout = settings.layout
        viewModel.showLatencyBadge = settings.showLatencyBadge
        viewModel.opacity = min(1.0, max(0.45, settings.candidateOpacity))
        viewModel.useFrostedGlass = settings.useFrostedGlass
        viewModel.compactMode = settings.compactCandidateBar
        viewModel.acceptKeyBadge = settings.effectiveAcceptKeyBadge
        lastAutoHideSeconds = settings.autoHideRecommendSeconds

        if frostedChanged {
            rebuildPanelSurface()
        }

        if let anchorRect, anchorRect != .zero {
            lastAnchorRect = anchorRect
        }

        if snapshot.mode == .hidden || snapshot.candidates.isEmpty {
            hide()
            return
        }

        // Cancel any pending fade-out or in-flight alpha animation immediately!
        cancelAutoHideTimer()
        if abs(panel.alphaValue - targetPanelAlpha) > 0.01 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                panel.animator().alphaValue = targetPanelAlpha
            }
            panel.alphaValue = targetPanelAlpha
        }

        lastSettingsForResize = settings
        lastExplicitHostWindow = hostWindowFrame

        // Deliberately exclude `isPredicting` from `visibleSig` so the spinner <-> AI badge transition
        // NEVER forces a full card re-measurement / frame reposition flash!
        let visibleSig = "\(snapshot.isChineseMode)|\(snapshot.mode.rawValue)|\(snapshot.preeditDisplay)|\(snapshot.secondaryHint)|\(snapshot.currentPage)/\(snapshot.totalPages)|\(snapshot.llmContextLength)|\(snapshot.llmStatus.connected)|\(settings.layout.rawValue)|\(settings.compactCandidateBar)|\(settings.effectiveAcceptKeyBadge)|\(viewModel.feedbackMessage ?? "")|" +
            snapshot.visibleCandidates.map { "\($0.text):\($0.annotation ?? "")" }.joined(separator: ",")
        let size: NSSize
        let needsMeasure = (visibleSig != lastContentSignature || frostedChanged || !panel.isVisible)
        if needsMeasure {
            lastContentSignature = visibleSig
            size = measureCurrentCardSize(mode: snapshot.mode)
        } else {
            size = panel.frame.size
        }

        positionPanel(
            size: size,
            near: lastAnchorRect,
            mode: settings.candidatePositionMode,
            explicitHostWindow: hostWindowFrame
        )

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        // SwiftUI @Published updates commit asynchronously on the next RunLoop pass;
        // re-verify fittingSize once SwiftUI commits so width/height NEVER clip or wrap `1/48`!
        if needsMeasure {
            let expectedSig = visibleSig
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible, self.lastContentSignature == expectedSig else { return }
                let updatedSize = self.measureCurrentCardSize(mode: self.viewModel.snapshot.mode)
                // Only re-frame if the card actually needs to grow or changed materially (> 6pt),
                // preventing distracting 1-frame micro-jumps/flashes during rapid typing!
                let needsGrow = updatedSize.width > self.panel.frame.size.width + 1.5
                    || updatedSize.height > self.panel.frame.size.height + 1.5
                let largeShrink = (self.panel.frame.size.width - updatedSize.width) > 24.0
                    || abs(updatedSize.height - self.panel.frame.size.height) > 6.0
                if needsGrow || largeShrink {
                    self.positionPanel(
                        size: updatedSize,
                        near: self.lastAnchorRect,
                        mode: self.lastSettingsForResize.candidatePositionMode,
                        explicitHostWindow: self.lastExplicitHostWindow
                    )
                }
            }
        }

        // In idle auto-recommend mode ONLY, schedule graceful auto-fade so it never lingers over reading content
        if snapshot.mode == .nextPredict && settings.autoHideRecommendSeconds > 0 {
            scheduleAutoHide(after: settings.autoHideRecommendSeconds)
        }
    }

    private func measureCurrentCardSize(mode: PanelMode) -> NSSize {
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let minW: CGFloat = (mode == .nextPredict) ? 180 : 220
        let minH: CGFloat = (mode == .nextPredict) ? 44 : 54
        var measuredW = max(minW, ceil(fitting.width) + 2)
        if mode == .composing && viewModel.layout == .grid3x3 {
            if measuredW > sessionMinWidth {
                sessionMinWidth = measuredW
            } else {
                measuredW = sessionMinWidth
            }
        }
        return NSSize(
            width: measuredW,
            height: max(minH, ceil(fitting.height) + 2)
        )
    }

    public var isVisible: Bool {
        panel.isVisible
    }

    public func containsScreenPoint(_ point: NSPoint) -> Bool {
        panel.isVisible && panel.frame.contains(point)
    }

    /// Briefly display a non-intrusive inline feedback pill (e.g. "已删除「xxx」") in the candidate bar.
    public func showFeedback(_ message: String, duration: TimeInterval = 1.8) {
        feedbackWorkItem?.cancel()
        viewModel.feedbackMessage = message
        if panel.isVisible {
            let size = measureCurrentCardSize(mode: viewModel.snapshot.mode)
            positionPanel(
                size: size,
                near: lastAnchorRect,
                mode: lastSettingsForResize.candidatePositionMode,
                explicitHostWindow: lastExplicitHostWindow
            )
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.viewModel.feedbackMessage = nil
            self.feedbackWorkItem = nil
        }
        feedbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    public func hide() {
        cancelAutoHideTimer()
        feedbackWorkItem?.cancel()
        feedbackWorkItem = nil
        viewModel.feedbackMessage = nil
        isPointerHovering = false
        sessionMinWidth = 0
        if panel.isVisible {
            panel.orderOut(nil)
            panel.alphaValue = 1.0
        }
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isPointerHovering = hovering
        if hovering {
            cancelAutoHideTimer()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = min(1.0, targetPanelAlpha + 0.12)
            }
        } else if viewModel.snapshot.mode == .nextPredict && lastAutoHideSeconds > 0 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = targetPanelAlpha
            }
            scheduleAutoHide(after: min(2.0, lastAutoHideSeconds))
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = targetPanelAlpha
            }
        }
    }

    private func cancelAutoHideTimer() {
        fadeGeneration &+= 1
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
    }

    private func scheduleAutoHide(after seconds: Double) {
        cancelAutoHideTimer()
        let myGen = fadeGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.fadeGeneration == myGen,
                  !self.isPointerHovering,
                  self.viewModel.snapshot.mode == .nextPredict else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.28
                self.panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.fadeGeneration == myGen,
                          !self.isPointerHovering,
                          self.viewModel.snapshot.mode == .nextPredict,
                          self.panel.alphaValue < 0.05 else { return }
                    self.panel.orderOut(nil)
                    self.panel.alphaValue = 1.0
                    // Synchronize engine state to `.hidden` so number keys never commit invisible recommendations!
                    self.viewModel.onAutoHidden?()
                }
            })
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    // MARK: - Anti-Occlusion Positioning Engine

    private func positionPanel(
        size: NSSize,
        near caretRect: NSRect,
        mode: CandidatePositionMode,
        explicitHostWindow: NSRect?
    ) {
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(caretRect.origin) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Skip synchronous WindowServer `CGWindowListCopyWindowInfo` IPC on `.smartFollowCaret` when we
        // already have a valid caret rect (uses `visibleFrame` with zero IPC stall on Keystroke #1!).
        let activeWin: NSRect?
        if let explicitHostWindow {
            activeWin = explicitHostWindow
        } else if mode == .avoidActiveWindow || caretRect == .zero {
            activeWin = frontmostUserWindowFrame()
        } else {
            activeWin = cachedWindowFrame
        }

        let origin: NSPoint
        switch mode {
        case .bottomDocked:
            origin = bottomDockedOrigin(size: size, visibleFrame: visibleFrame)

        case .avoidActiveWindow:
            if let win = activeWin,
               let outside = outsideWindowOrigin(size: size, windowFrame: win, caretRect: caretRect, visibleFrame: visibleFrame) {
                origin = outside
            } else {
                // Maximized / full-screen window: gracefully dock at screen bottom center (zero text occlusion)
                origin = bottomDockedOrigin(size: size, visibleFrame: visibleFrame)
            }

        case .smartFollowCaret:
            origin = smartCaretOrigin(size: size, caretRect: caretRect, activeWindow: activeWin, visibleFrame: visibleFrame)
        }

        let clamped = clampToScreen(origin: origin, size: size, visibleFrame: visibleFrame)
        let targetFrame = NSRect(origin: clamped, size: size)
        let sizeChanged = abs(panel.frame.size.width - targetFrame.size.width) > 0.5
            || abs(panel.frame.size.height - targetFrame.size.height) > 0.5
        let originChanged = abs(panel.frame.origin.x - targetFrame.origin.x) > 0.5
            || abs(panel.frame.origin.y - targetFrame.origin.y) > 0.5
        if sizeChanged || originChanged {
            panel.setFrame(targetFrame, display: sizeChanged)
        }
    }

    private func bottomDockedOrigin(size: NSSize, visibleFrame: NSRect) -> NSPoint {
        let x = visibleFrame.midX - size.width / 2.0
        let y = visibleFrame.minY + 10
        return NSPoint(x: x, y: y)
    }

    /// Place the candidate bar strictly outside the active user window whenever external screen margin exists.
    private func outsideWindowOrigin(
        size: NSSize,
        windowFrame win: NSRect,
        caretRect: NSRect,
        visibleFrame: NSRect
    ) -> NSPoint? {
        let inset = Self.shadowInset
        let visualW = size.width - inset * 2
        let visualH = size.height - inset * 2
        let margin: CGFloat = 6

        let desiredX = (caretRect != .zero ? caretRect.minX - inset : win.midX - size.width / 2.0)
        let desiredY = (caretRect != .zero ? caretRect.minY - size.height / 2.0 : win.midY - size.height / 2.0)

        let spaceBelow = win.minY - visibleFrame.minY
        let spaceAbove = visibleFrame.maxY - win.maxY
        let spaceRight = visibleFrame.maxX - win.maxX
        let spaceLeft = win.minX - visibleFrame.minX

        // Prefer edge closest to caret when multiple outside margins exist
        let caretInLowerHalf = caretRect != .zero && (caretRect.midY < win.midY)

        if caretInLowerHalf && spaceBelow >= visualH + margin {
            return NSPoint(x: desiredX, y: win.minY - size.height + inset - margin)
        }
        if !caretInLowerHalf && spaceAbove >= visualH + margin {
            return NSPoint(x: desiredX, y: win.maxY - inset + margin)
        }
        if spaceBelow >= visualH + margin {
            return NSPoint(x: desiredX, y: win.minY - size.height + inset - margin)
        }
        if spaceAbove >= visualH + margin {
            return NSPoint(x: desiredX, y: win.maxY - inset + margin)
        }
        if spaceRight >= visualW + margin {
            return NSPoint(x: win.maxX - inset + margin, y: desiredY)
        }
        if spaceLeft >= visualW + margin {
            return NSPoint(x: win.minX - size.width + inset - margin, y: desiredY)
        }
        return nil
    }

    /// Smart caret-following placement: keeps crisp breathing clearance from the active text line,
    /// placing above when typing in the lower 30% of the window/screen (e.g. chat boxes) and below otherwise.
    private func smartCaretOrigin(
        size: NSSize,
        caretRect: NSRect,
        activeWindow: NSRect?,
        visibleFrame: NSRect
    ) -> NSPoint {
        guard caretRect != .zero else {
            return bottomDockedOrigin(size: size, visibleFrame: visibleFrame)
        }

        let inset = Self.shadowInset
        let visualGap: CGFloat = 6 // visible clearance between caret line and card border
        let originX = caretRect.minX - inset

        let yBelow = caretRect.minY - size.height + inset - visualGap
        let yAbove = caretRect.maxY - inset + visualGap

        let refFrame = activeWindow ?? visibleFrame
        let inLowerZone = caretRect.minY < (refFrame.minY + refFrame.height * 0.28)
        let fitsBelow = yBelow >= visibleFrame.minY + 4
        let fitsAbove = (yAbove + size.height) <= visibleFrame.maxY - 4

        let originY: CGFloat
        if inLowerZone && fitsAbove {
            originY = yAbove
        } else if fitsBelow {
            originY = yBelow
        } else if fitsAbove {
            originY = yAbove
        } else {
            originY = visibleFrame.minY + 8
        }

        return NSPoint(x: originX, y: originY)
    }

    private func clampToScreen(origin: NSPoint, size: NSSize, visibleFrame: NSRect) -> NSPoint {
        var x = origin.x
        var y = origin.y
        if x + size.width > visibleFrame.maxX - 4 {
            x = visibleFrame.maxX - size.width - 4
        }
        if x < visibleFrame.minX + 4 {
            x = visibleFrame.minX + 4
        }
        if y + size.height > visibleFrame.maxY - 4 {
            y = visibleFrame.maxY - size.height - 4
        }
        if y < visibleFrame.minY + 4 {
            y = visibleFrame.minY + 4
        }
        return NSPoint(x: x, y: y)
    }

    /// Reads the frontmost user application's main window frame in AppKit screen coordinates
    /// with a short 0.5s cache so rapid typing never stalls on repeated WindowServer IPC queries.
    private func frontmostUserWindowFrame() -> NSRect? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let targetPID = frontApp.processIdentifier
        let now = ProcessInfo.processInfo.systemUptime
        if targetPID == cachedWindowPID, (now - cachedWindowTime) < 0.5 {
            return cachedWindowFrame
        }
        cachedWindowPID = targetPID
        cachedWindowTime = now

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            cachedWindowFrame = nil
            return nil
        }

        // Primary display height for CG (top-left) -> AppKit (bottom-left) conversion
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900

        for info in windowList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == targetPID else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = boundsDict["X"],
                  let y = boundsDict["Y"],
                  let w = boundsDict["Width"],
                  let h = boundsDict["Height"],
                  w >= 180, h >= 120 else {
                continue
            }
            let appKitY = primaryHeight - y - h
            let rect = NSRect(x: x, y: appKitY, width: w, height: h)
            cachedWindowFrame = rect
            return rect
        }
        cachedWindowFrame = nil
        return nil
    }
}

// MARK: - SwiftUI Sogou-Style Translucent Candidate Card

public struct SogouCandidateCardView: View {
    @ObservedObject var viewModel: CandidatePanelViewModel
    @State private var hoveredIndex: Int? = nil

    public init(viewModel: CandidatePanelViewModel) {
        self.viewModel = viewModel
    }

    private var palette: SogouPalette {
        SogouPalette.palette(for: viewModel.theme, isChineseMode: snap.isChineseMode)
    }

    private var snap: InputStateSnapshot {
        viewModel.snapshot
    }

    /// Effective backdrop opacity: whisper-lighter in idle auto-recommend mode so underlying content stays easy to read.
    private var backdropOpacity: Double {
        let base = min(1.0, max(0.45, viewModel.opacity))
        return (snap.mode == .nextPredict) ? max(0.42, base - 0.08) : base
    }

    private var cornerRadius: CGFloat {
        if snap.mode == .nextPredict { return 16 }
        return viewModel.layout == .grid3x3 ? 14 : 10
    }

    public var body: some View {
        Group {
            if snap.mode == .nextPredict {
                compactNextPredictStrip
            } else {
                composingCard
            }
        }
        .background(cardBackdrop)
        .shadow(
            color: palette.shadowColor.opacity(max(0.35, backdropOpacity)),
            radius: snap.mode == .nextPredict ? 7 : (viewModel.layout == .grid3x3 ? 14 : 9),
            x: 0,
            y: viewModel.layout == .grid3x3 ? 5 : 3
        )
        .padding(SogouCandidatePanelController.shadowInset)
        .fixedSize()
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        viewModel.onRenderedSizeChanged?(geo.size)
                    }
                    .onChange(of: geo.size) { _, newSize in
                        viewModel.onRenderedSizeChanged?(newSize)
                    }
            }
        )
        .onHover { hovering in
            viewModel.onHoverChanged?(hovering)
        }
    }

    @ViewBuilder
    private var cardBackdrop: some View {
        FrostedCardBackdrop(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            cornerRadius: cornerRadius,
            palette: palette,
            useFrostedGlass: viewModel.useFrostedGlass,
            borderOpacity: viewModel.useFrostedGlass ? 0.90 : 1.0,
            borderLineWidth: snap.isChineseMode ? 1.0 : 1.35
        )
    }

    @ViewBuilder
    private var feedbackBadge: some View {
        if let feedback = viewModel.feedbackMessage, !feedback.isEmpty {
            Text(feedback)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(palette.schemeBadgeText)
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(palette.schemeBadgeBackground.opacity(0.92)))
                .fixedSize(horizontal: true, vertical: true)
        }
    }

    /// Ultra-compact single-row floating capsule (~32pt tall) for idle AI auto-recommendations.
    @ViewBuilder
    private var compactNextPredictStrip: some View {
        let items = snap.visibleCandidates
        let selInPage = snap.selectedIndexInPage

        HStack(spacing: 5) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(palette.aiBadgeText)

            ForEach(Array(items.enumerated()), id: \.offset) { idx, cand in
                let isSelected = idx == selInPage
                let isHovered = hoveredIndex == idx
                HStack(spacing: 3) {
                    Text("\(idx + 1).")
                        .font(.system(size: 11, weight: isSelected ? .bold : .medium, design: .rounded))
                        .foregroundColor(isSelected ? palette.selectedIndex : palette.candidateIndex)
                    Text(cand.text)
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? palette.selectedText : palette.candidateText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            isSelected
                                ? palette.selectedBackground.opacity(0.85)
                                : (isHovered ? palette.divider.opacity(0.55) : Color.clear)
                        )
                )
                .contentShape(Rectangle())
                .overlay(
                    CandidateMouseOverlay(
                        tooltip: "左键采纳 · 右键删除/忘掉此词",
                        onLeftClick: { viewModel.onSelectPageOffset?(idx) },
                        onRightClick: { viewModel.onDeletePageOffset?(idx) },
                        onHoverChanged: { hovering in
                            hoveredIndex = hovering ? idx : (hoveredIndex == idx ? nil : hoveredIndex)
                        }
                    )
                )
            }

            feedbackBadge

            Text("前文 \(snap.llmContextLength)字")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundColor(snap.llmContextLength > 0 ? palette.contextBadgeText : palette.mutedText)
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule().fill(
                        snap.llmContextLength > 0
                            ? palette.contextBadgeBackground.opacity(0.88)
                            : palette.divider.opacity(0.55)
                    )
                )
                .fixedSize(horizontal: true, vertical: true)
                .help("本次用于 LLM 推测的前文长度：\(snap.llmContextLength) 字")

            Text(viewModel.acceptKeyBadge)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(palette.aiBadgeText)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(palette.aiBadgeBackground.opacity(0.85)))

            Button(action: { viewModel.onDismiss?() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(palette.mutedText)
                    .frame(width: 15, height: 15)
            }
            .buttonStyle(.plain)
            .help("隐藏推荐（Esc）")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .fixedSize(horizontal: true, vertical: true)
    }

    /// Classic two-row Sogou composing card (slimmer when `compactMode` is enabled).
    @ViewBuilder
    private var composingCard: some View {
        let isGrid = (viewModel.layout == .grid3x3)
        VStack(alignment: .leading, spacing: 0) {
            headerBar
                .padding(.horizontal, isGrid ? 12 : (viewModel.compactMode ? 10 : 12))
                .padding(.top, isGrid ? 9 : (viewModel.compactMode ? 6 : 8))
                .padding(.bottom, isGrid ? 7 : (viewModel.compactMode ? 4 : 6))

            Rectangle()
                .fill(palette.divider.opacity(isGrid ? 0.65 : 0.8))
                .frame(height: 1)

            candidatesArea
                .padding(.horizontal, isGrid ? 8 : (viewModel.compactMode ? 6 : 8))
                .padding(.vertical, isGrid ? 8 : (viewModel.compactMode ? 4 : 6))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(palette.accent)
                    .frame(width: 3, height: viewModel.compactMode ? 13 : 14)
                    .alignmentGuide(.firstTextBaseline) { d in d[.bottom] - 1.5 }

                Text(snap.preeditDisplay)
                    .font(.system(
                        size: viewModel.compactMode ? 13 : 14,
                        weight: .semibold,
                        design: snap.isChineseMode ? .rounded : .monospaced
                    ))
                    .foregroundColor(palette.preeditText)
                    .lineLimit(1)

                if !snap.secondaryHint.isEmpty {
                    Text("→ \(snap.secondaryHint)")
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundColor(palette.secondaryHintText)
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: true, vertical: true)

            Spacer(minLength: 10)

            HStack(spacing: 4) {
                feedbackBadge

                Text(snap.isChineseMode ? snap.scheme.shortBadge : "EN")
                    .font(.system(size: 9.5, weight: .bold, design: snap.isChineseMode ? .default : .rounded))
                    .foregroundColor(palette.schemeBadgeText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(palette.schemeBadgeBackground.opacity(snap.isChineseMode ? 0.85 : 0.95)))

                HStack(spacing: 2.5) {
                    Circle()
                        .fill(snap.llmContextLength > 0 ? palette.contextBadgeText : palette.mutedText.opacity(0.6))
                        .frame(width: 4.5, height: 4.5)
                    Text("前文 \(snap.llmContextLength)字")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(snap.llmContextLength > 0 ? palette.contextBadgeText : palette.mutedText)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule().fill(
                        snap.llmContextLength > 0
                            ? palette.contextBadgeBackground.opacity(0.88)
                            : palette.divider.opacity(0.55)
                    )
                )
                .help("本次用于 LLM 推测的前文长度：\(snap.llmContextLength) 字（当前输入框 \(snap.taskContextLength) 字）")

                llmStatusBadge

                if viewModel.layout == .grid3x3 && snap.totalPages > 1 {
                    pageControls
                        .padding(.leading, 2)
                }
            }
            .fixedSize(horizontal: true, vertical: true)
        }
    }

    @ViewBuilder
    private var llmStatusBadge: some View {
        if snap.llmStatus.isPredicting {
            HStack(spacing: 2.5) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.58)
                Text("AI")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(palette.aiBadgeText)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .frame(minWidth: 38)
            .background(Capsule().fill(palette.aiBadgeBackground.opacity(0.85)))
        } else if snap.llmStatus.connected {
            HStack(spacing: 2.5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 8.5, weight: .semibold))
                if viewModel.showLatencyBadge && !viewModel.compactMode, let ms = snap.llmStatus.lastLatencyMs {
                    Text(String(format: "%.0fms", ms))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                } else {
                    Text("AI")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundColor(palette.aiBadgeText)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .frame(minWidth: 38)
            .background(Capsule().fill(palette.aiBadgeBackground.opacity(0.85)))
        }
    }

    @ViewBuilder
    private var candidatesArea: some View {
        let items = snap.visibleCandidates
        let selInPage = snap.selectedIndexInPage

        if viewModel.layout == .grid3x3 {
            let cols = 3
            let rowCount = max(1, (items.count + cols - 1) / cols)
            Grid(alignment: .leading, horizontalSpacing: 5, verticalSpacing: 5) {
                ForEach(0..<rowCount, id: \.self) { row in
                    GridRow {
                        ForEach(0..<cols, id: \.self) { col in
                            let idx = row * cols + col
                            if idx < items.count {
                                gridCandidateTile(
                                    cand: items[idx],
                                    indexInPage: idx,
                                    isSelected: idx == selInPage
                                )
                            } else {
                                Color.clear
                                    .frame(minWidth: 104, maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                            }
                        }
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: true)
            .frame(minWidth: 328, alignment: .leading)
        } else if viewModel.layout == .horizontal {
            HStack(spacing: viewModel.compactMode ? 3 : 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, cand in
                    candidateChip(cand: cand, indexInPage: idx, isSelected: idx == selInPage)
                }

                if snap.totalPages > 1 {
                    pageControls
                }
            }
            .fixedSize(horizontal: true, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 2.5) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, cand in
                    candidateChip(cand: cand, indexInPage: idx, isSelected: idx == selInPage, fullWidth: true)
                }
                if snap.totalPages > 1 {
                    HStack {
                        Spacer()
                        pageControls
                    }
                    .padding(.top, 2)
                    .padding(.horizontal, 4)
                }
            }
            .frame(minWidth: 215)
        }
    }

    /// Modern tactile card tile for the 3x3 candidate grid (keycap number badge + crisp word + compact AI pill).
    @ViewBuilder
    private func gridCandidateTile(
        cand: Candidate,
        indexInPage: Int,
        isSelected: Bool
    ) -> some View {
        let isHovered = hoveredIndex == indexInPage
        let showBadge: Bool = {
            guard let badge = cand.annotation, !badge.isEmpty else { return false }
            return !viewModel.compactMode
                || indexInPage == 0
                || cand.source == .llmGenerated
                || cand.source == .llmNextPredict
                || badge == "AI推荐"
                || badge == "AI预测"
                || badge == "AI续写"
                || badge == "AI·EN"
                || badge == "AI"
                || badge == "任务词"
        }()

        HStack(alignment: .center, spacing: 6) {
            Text("\(indexInPage + 1)")
                .font(.system(size: 10.5, weight: isSelected ? .bold : .semibold, design: .rounded))
                .foregroundColor(isSelected ? .white : palette.candidateIndex)
                .frame(width: 17, height: 17)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            isSelected
                                ? palette.accent
                                : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055))
                        )
                )
                .fixedSize()

            if cand.text.count <= 14 {
                Text(cand.text)
                    .font(.system(size: viewModel.compactMode ? 14 : 14.5, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? palette.selectedText : palette.candidateText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
                    .layoutPriority(2)
            } else {
                Text(cand.text)
                    .font(.system(size: viewModel.compactMode ? 14 : 14.5, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? palette.selectedText : palette.candidateText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(2)
            }

            Spacer(minLength: 4)

            if showBadge, let badge = cand.annotation {
                Text(badge)
                    .font(.system(size: 8.0, weight: .bold))
                    .foregroundColor(cand.isLLMEnhanced ? palette.aiBadgeText : palette.mutedText)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill((cand.isLLMEnhanced ? palette.aiBadgeBackground : palette.divider).opacity(0.9))
                    )
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, viewModel.compactMode ? 5.5 : 6.5)
        .frame(minWidth: 104, maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(
                    isSelected
                        ? palette.selectedBackground.opacity(0.96)
                        : (isHovered
                            ? (palette.isDark ? Color.white.opacity(0.11) : palette.divider.opacity(0.68))
                            : (palette.isDark ? Color.white.opacity(0.048) : Color.black.opacity(0.028)))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? palette.accent.opacity(0.45)
                        : (isHovered ? palette.cardBorder.opacity(0.75) : palette.divider.opacity(palette.isDark ? 0.45 : 0.55)),
                    lineWidth: isSelected ? 1.0 : 0.65
                )
        )
        .contentShape(Rectangle())
        .overlay(
            CandidateMouseOverlay(
                tooltip: "左键上屏 · 右键从个人词库删除此词",
                onLeftClick: { viewModel.onSelectPageOffset?(indexInPage) },
                onRightClick: { viewModel.onDeletePageOffset?(indexInPage) },
                onHoverChanged: { hovering in
                    hoveredIndex = hovering ? indexInPage : (hoveredIndex == indexInPage ? nil : hoveredIndex)
                }
            )
        )
    }

    @ViewBuilder
    private func candidateChip(
        cand: Candidate,
        indexInPage: Int,
        isSelected: Bool,
        fullWidth: Bool = false
    ) -> some View {
        let isHovered = hoveredIndex == indexInPage
        HStack(alignment: .firstTextBaseline, spacing: 3.5) {
            Text("\(indexInPage + 1).")
                .font(.system(size: 12, weight: isSelected ? .bold : .medium, design: .rounded))
                .foregroundColor(isSelected ? palette.selectedIndex : palette.candidateIndex)

            Text(cand.text)
                .font(.system(size: viewModel.compactMode ? 14.5 : 15.5, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? palette.selectedText : palette.candidateText)
                .lineLimit(1)

            if let badge = cand.annotation, !badge.isEmpty,
               (!viewModel.compactMode
                || indexInPage == 0
                || cand.source == .llmGenerated
                || cand.source == .llmNextPredict
                || badge == "AI推荐"
                || badge == "AI预测"
                || badge == "AI续写"
                || badge == "AI·EN"
                || badge == "AI") {
                Text(badge)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(cand.isLLMEnhanced ? palette.aiBadgeText : palette.mutedText)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill((cand.isLLMEnhanced ? palette.aiBadgeBackground : palette.divider).opacity(0.85))
                    )
            }

            if fullWidth {
                Spacer(minLength: 8)
                if !cand.pinyin.isEmpty {
                    Text(cand.pinyin.replacingOccurrences(of: "'", with: " "))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.mutedText)
                }
            }
        }
        .padding(.horizontal, viewModel.compactMode ? 6 : 7)
        .padding(.vertical, viewModel.compactMode ? 3 : 4)
        .fixedSize(horizontal: !fullWidth, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(
                    isSelected
                        ? palette.selectedBackground.opacity(0.85)
                        : (isHovered ? palette.divider.opacity(0.5) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .overlay(
            CandidateMouseOverlay(
                tooltip: "左键上屏 · 右键从个人词库删除此词",
                onLeftClick: { viewModel.onSelectPageOffset?(indexInPage) },
                onRightClick: { viewModel.onDeletePageOffset?(indexInPage) },
                onHoverChanged: { hovering in
                    hoveredIndex = hovering ? indexInPage : (hoveredIndex == indexInPage ? nil : hoveredIndex)
                }
            )
        )
    }

    @ViewBuilder
    private var pageControls: some View {
        HStack(spacing: 2.5) {
            Button(action: { viewModel.onPreviousPage?() }) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(snap.currentPage > 0 ? palette.candidateText : palette.mutedText.opacity(0.45))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .disabled(snap.currentPage <= 0)

            Text("\(snap.currentPage + 1)/\(snap.totalPages)")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundColor(palette.mutedText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)

            Button(action: { viewModel.onNextPage?() }) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(snap.currentPage + 1 < snap.totalPages ? palette.candidateText : palette.mutedText.opacity(0.45))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .disabled(snap.currentPage + 1 >= snap.totalPages)
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.leading, 4)
    }
}

/// Non-activating AppKit mouse overlay for candidate chips inside `NSPanel(.nonactivatingPanel)`.
/// Handles left-click (commit), right-click (permanently forget from `user_words` & suppress),
/// and hover tracking cleanly without ever stealing window focus from the host application!
private struct CandidateMouseOverlay: NSViewRepresentable {
    let tooltip: String
    let onLeftClick: () -> Void
    let onRightClick: () -> Void
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> CandidateMouseOverlayView {
        let view = CandidateMouseOverlayView()
        view.toolTip = tooltip
        view.onLeftClick = onLeftClick
        view.onRightClick = onRightClick
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: CandidateMouseOverlayView, context: Context) {
        nsView.toolTip = tooltip
        nsView.onLeftClick = onLeftClick
        nsView.onRightClick = onRightClick
        nsView.onHoverChanged = onHoverChanged
    }
}

private final class CandidateMouseOverlayView: NSView {
    var onLeftClick: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        // Support Control+Click as standard macOS secondary click as well
        if event.modifierFlags.contains(.control) {
            onRightClick?()
            return
        }
        onLeftClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }
}
