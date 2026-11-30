import AppKit
import SwiftUI
import SmartPinyinCore

/// Observable state for the draggable & hideable Sogou-style floating status bar.
@MainActor
public final class StatusBarViewModel: ObservableObject {
    @Published public var snapshot: InputStateSnapshot = .empty
    @Published public var settings: SmartPinyinSettings = SmartPinyinSettings()
    @Published public var isCollapsed: Bool = false

    public var onToggleChinese: (() -> Void)?
    public var onToggleScheme: (() -> Void)?
    public var onTogglePunctuation: (() -> Void)?
    public var onToggleLLM: (() -> Void)?
    public var onCyclePositionMode: (() -> Void)?
    public var onClearContext: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onHideStatusBar: (() -> Void)?
    public var onToggleCollapsed: (() -> Void)?

    public init() {}
}

/// Custom non-activating `NSPanel` that reliably supports smooth click-and-drag movement
/// even inside background macOS `IMKit` processes hosting SwiftUI + `NSVisualEffectView`.
private final class DraggableStatusBarPanel: NSPanel {
    var onDragFinished: ((NSPoint) -> Void)?

    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var isDraggingWindow: Bool = false
    private let dragThreshold: CGFloat = 4.0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            dragStartMouse = NSEvent.mouseLocation
            dragStartOrigin = self.frame.origin
            isDraggingWindow = false
            super.sendEvent(event)

        case .leftMouseDragged:
            guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else {
                super.sendEvent(event)
                return
            }
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouse.x
            let dy = currentMouse.y - startMouse.y
            if !isDraggingWindow && hypot(dx, dy) >= dragThreshold {
                isDraggingWindow = true
                NSCursor.closedHand.push()
            }
            if isDraggingWindow {
                var newOrigin = NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)
                if let screen = NSScreen.screens.first(where: { $0.frame.contains(currentMouse) }) ?? NSScreen.main {
                    let vf = screen.visibleFrame
                    newOrigin.x = min(max(newOrigin.x, vf.minX - 6), vf.maxX - self.frame.width + 6)
                    newOrigin.y = min(max(newOrigin.y, vf.minY - 6), vf.maxY - self.frame.height + 6)
                }
                self.setFrameOrigin(newOrigin)
                return
            }
            super.sendEvent(event)

        case .leftMouseUp:
            if isDraggingWindow {
                NSCursor.pop()
                isDraggingWindow = false
                dragStartMouse = nil
                dragStartOrigin = nil
                onDragFinished?(self.frame.origin)
                // Deliver an out-of-bounds mouseUp so any SwiftUI button resets its pressed state without firing
                if let cancelUp = NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: NSPoint(x: -10000, y: -10000),
                    modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp,
                    windowNumber: event.windowNumber,
                    context: nil,
                    eventNumber: event.eventNumber,
                    clickCount: 1,
                    pressure: 0
                ) {
                    super.sendEvent(cancelUp)
                }
                return
            }
            dragStartMouse = nil
            dragStartOrigin = nil
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

/// Draggable, collapsible, and hideable floating status pill inspired by Sogou Pinyin's desktop toolbar.
@MainActor
public final class SogouStatusBarPanelController {
    private var panel: DraggableStatusBarPanel
    public let viewModel: StatusBarViewModel
    private var hostingView: NSHostingView<SogouStatusBarView>
    private var hasPlacedInitialOrigin: Bool = false
    private var lastUseFrostedGlass: Bool = false

    private static let savedOriginXKey = "statusBarOriginX"
    private static let savedOriginYKey = "statusBarOriginY"

    public init() {
        let vm = StatusBarViewModel()
        self.viewModel = vm
        let hosting = NSHostingView(rootView: SogouStatusBarView(viewModel: vm))
        self.hostingView = hosting
        self.panel = Self.makePanel(contentView: hosting)

        panel.onDragFinished = { [weak self] origin in
            self?.saveOrigin(origin)
        }

        vm.onToggleCollapsed = { [weak self] in
            guard let self else { return }
            self.viewModel.isCollapsed.toggle()
            self.resizeAndClampKeepingAnchor()
        }

        placeInitialOrigin()
    }

    private static func makePanel(contentView: NSView) -> DraggableStatusBarPanel {
        let panel = DraggableStatusBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = contentView
        return panel
    }

    private func rebuildPanelSurface() {
        let oldFrame = panel.frame
        let wasVisible = panel.isVisible
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()

        let freshHosting = NSHostingView(rootView: SogouStatusBarView(viewModel: viewModel))
        let freshPanel = Self.makePanel(contentView: freshHosting)
        freshPanel.onDragFinished = { [weak self] origin in
            self?.saveOrigin(origin)
        }
        freshPanel.setFrame(oldFrame, display: false)
        self.hostingView = freshHosting
        self.panel = freshPanel
        if wasVisible {
            freshPanel.orderFrontRegardless()
        }
    }

    private func placeInitialOrigin() {
        hostingView.invalidateIntrinsicContentSize()
        let size = hostingView.fittingSize
        let w = max(60, ceil(size.width))
        let h = max(46, ceil(size.height))

        if let saved = loadSavedOrigin(),
           NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(saved) }) {
            panel.setFrame(NSRect(x: saved.x, y: saved.y, width: w, height: h), display: true)
            hasPlacedInitialOrigin = true
            return
        }

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(
            NSRect(x: screen.maxX - w - 20, y: screen.minY + 20, width: w, height: h),
            display: true
        )
        hasPlacedInitialOrigin = true
    }

    private func resizeAndClampKeepingAnchor() {
        hostingView.invalidateIntrinsicContentSize()
        let size = hostingView.fittingSize
        let newW = viewModel.isCollapsed ? max(56, ceil(size.width)) : max(320, ceil(size.width))
        let newH = max(46, ceil(size.height))

        var frame = panel.frame
        let oldRight = frame.maxX
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // If anchored on the right half of the screen, keep right edge stable when collapsing/expanding
        if frame.midX > screen.midX {
            frame.origin.x = oldRight - newW
        }
        frame.size = NSSize(width: newW, height: newH)

        if frame.maxX > screen.maxX - 8 {
            frame.origin.x = screen.maxX - newW - 12
        }
        if frame.minX < screen.minX + 8 {
            frame.origin.x = screen.minX + 12
        }
        if frame.maxY > screen.maxY - 8 {
            frame.origin.y = screen.maxY - newH - 12
        }
        if frame.minY < screen.minY + 8 {
            frame.origin.y = screen.minY + 12
        }
        panel.setFrame(frame, display: true)
    }

    public func update(snapshot: InputStateSnapshot, settings: SmartPinyinSettings) {
        let frostedChanged = (lastUseFrostedGlass != settings.useFrostedGlass)
        lastUseFrostedGlass = settings.useFrostedGlass

        viewModel.snapshot = snapshot
        viewModel.settings = settings
        if frostedChanged {
            rebuildPanelSurface()
        }
        if settings.showFloatingStatusBar {
            if !hasPlacedInitialOrigin {
                placeInitialOrigin()
            } else {
                resizeAndClampKeepingAnchor()
            }
            panel.alphaValue = settings.useFrostedGlass
                ? CGFloat(min(0.98, max(0.50, settings.candidateOpacity + 0.05)))
                : 1.0
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        } else {
            panel.orderOut(nil)
        }
    }

    public var isVisible: Bool {
        panel.isVisible
    }

    public func containsScreenPoint(_ point: NSPoint) -> Bool {
        panel.isVisible && panel.frame.contains(point)
    }

    public func hide() {
        panel.orderOut(nil)
    }

    private func saveOrigin(_ origin: NSPoint) {
        guard let defaults = UserDefaults(suiteName: SmartPinyinPaths.defaultsSuiteName) else { return }
        defaults.set(Double(origin.x), forKey: Self.savedOriginXKey)
        defaults.set(Double(origin.y), forKey: Self.savedOriginYKey)
    }

    private func loadSavedOrigin() -> NSPoint? {
        guard let defaults = UserDefaults(suiteName: SmartPinyinPaths.defaultsSuiteName),
              defaults.object(forKey: Self.savedOriginXKey) != nil,
              defaults.object(forKey: Self.savedOriginYKey) != nil else {
            return nil
        }
        return NSPoint(
            x: defaults.double(forKey: Self.savedOriginXKey),
            y: defaults.double(forKey: Self.savedOriginYKey)
        )
    }
}

public struct SogouStatusBarView: View {
    @ObservedObject var viewModel: StatusBarViewModel

    public init(viewModel: StatusBarViewModel) {
        self.viewModel = viewModel
    }

    private var palette: SogouPalette {
        SogouPalette.palette(for: viewModel.settings.theme)
    }

    private var snap: InputStateSnapshot {
        viewModel.snapshot
    }

    public var body: some View {
        HStack(spacing: 6) {
            if !viewModel.isCollapsed {
                // Visual drag grip (entire bar is also draggable!)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(palette.mutedText.opacity(0.75))
                    .frame(width: 12)
                    .help("按住拖动可移动状态栏到任意位置")
            }

            // Brand emblem (click to collapse/expand, drag to move)
            Button(action: { viewModel.onToggleCollapsed?() }) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [palette.accent, palette.aiBadgeText],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 24, height: 24)
                    Text("智")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(.plain)
            .help(viewModel.isCollapsed ? "点击展开状态栏，按住拖动可移动" : "点击折叠为迷你图标，按住拖动可移动")

            if !viewModel.isCollapsed {
                pillDivider

                // 中 / En toggle
                statusButton(
                    label: snap.isChineseMode ? "中" : "En",
                    isActive: snap.isChineseMode,
                    tooltip: "切换中英文（Shift）"
                ) {
                    viewModel.onToggleChinese?()
                }

                // 全拼 / 小鹤 toggle
                statusButton(
                    label: snap.scheme.shortBadge,
                    isActive: true,
                    tooltip: "切换全拼 / 小鹤双拼（Ctrl+Shift+S）"
                ) {
                    viewModel.onToggleScheme?()
                }

                // Punctuation toggle
                statusButton(
                    label: snap.isFullWidthPunctuation ? "。，" : ".,",
                    isActive: snap.isFullWidthPunctuation,
                    tooltip: "切换中文/英文标点"
                ) {
                    viewModel.onTogglePunctuation?()
                }

                pillDivider

                // Local Offline LLM toggle & status dot
                Button(action: { viewModel.onToggleLLM?() }) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(llmDotColor)
                            .frame(width: 6.5, height: 6.5)
                        Text("AI")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(viewModel.settings.enableLLMPrediction ? palette.aiBadgeText : palette.mutedText)
                    }
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            viewModel.settings.enableLLMPrediction
                                ? palette.aiBadgeBackground
                                : palette.divider
                        )
                    )
                }
                .buttonStyle(.plain)
                .help(snap.llmStatus.connected ? "本地离线 LLM 已就绪：\(snap.llmStatus.modelName)" : "本地 LLM 未连接（当前纯词库模式）")

                // Positioning mode quick toggle (智能跟随 / 窗口外避让 / 底部停靠)
                Button(action: { viewModel.onCyclePositionMode?() }) {
                    HStack(spacing: 3) {
                        Image(systemName: positionIcon)
                            .font(.system(size: 10))
                        Text(viewModel.settings.candidatePositionMode.shortName)
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(palette.schemeBadgeText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3.5)
                    .background(Capsule().fill(palette.schemeBadgeBackground.opacity(0.85)))
                }
                .buttonStyle(.plain)
                .help("候选窗定位模式（Ctrl+Shift+P 切换）：\(viewModel.settings.candidatePositionMode.displayName)")

                // Current Task Context memory pill (click to clear)
                Button(action: { viewModel.onClearContext?() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 10))
                        Text("\(snap.taskContextLength)字")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                    }
                    .foregroundColor(snap.taskContextLength > 0 ? palette.contextBadgeText : palette.mutedText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            snap.taskContextLength > 0 ? palette.contextBadgeBackground : palette.divider.opacity(0.6)
                        )
                    )
                }
                .buttonStyle(.plain)
                .help("当前任务保留的上下文：\(snap.taskContextTail.isEmpty ? "（空）" : snap.taskContextTail)\n点击清空当前任务上下文")

                // Settings button
                Button(action: { viewModel.onOpenSettings?() }) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mutedText)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("打开设置与小鹤双拼键位图")

                // Hide status bar button (×)
                Button(action: { viewModel.onHideStatusBar?() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(palette.mutedText.opacity(0.75))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("隐藏悬浮状态栏（按 Ctrl+Shift+H 或在顶部菜单栏重新显示）")
            }
        }
        .padding(.horizontal, viewModel.isCollapsed ? 7 : 10)
        .padding(.vertical, 6)
        .background(
            ZStack {
                if viewModel.settings.useFrostedGlass {
                    FrostedBackdropView(isDark: palette.isDark, cornerRadius: 20)
                    Capsule(style: .continuous)
                        .fill(palette.cardBackground.opacity(palette.isDark ? 0.24 : 0.22))
                } else {
                    Capsule(style: .continuous)
                        .fill(palette.cardBackground.opacity(1.0))
                }
            }
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(palette.cardBorder.opacity(0.85), lineWidth: 1)
            )
        )
        .shadow(color: palette.shadowColor, radius: 9, x: 0, y: 3)
        .padding(8)
        .fixedSize()
    }

    private var positionIcon: String {
        switch viewModel.settings.candidatePositionMode {
        case .smartFollowCaret: return "cursorarrow.click.2"
        case .avoidActiveWindow: return "macwindow.on.rectangle"
        case .bottomDocked: return "dock.rectangle"
        }
    }

    private var llmDotColor: Color {
        guard viewModel.settings.enableLLMPrediction else { return .gray }
        return snap.llmStatus.connected ? .green : .orange
    }

    private var pillDivider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(width: 1, height: 16)
    }

    private func statusButton(
        label: String,
        isActive: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(isActive ? palette.selectedText : palette.mutedText)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? palette.selectedBackground : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }
}
