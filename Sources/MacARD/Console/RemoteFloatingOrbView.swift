import AppKit
import ARDCore
import SwiftUI

/// 远程桌面极简悬浮球与悬停快捷面板（窗口与全屏通用）：
/// - 闲置时贴边半透明微缩（40×40pt），按住可自由拖拽高度与左/右吸边位置，避开全屏顶部系统菜单栏冲突区
/// - 鼠标悬停零点击即刻展开：仅保留实时连接仪表盘、6 个系统级切桌面/切窗口热键（含 ⌘ 按住选窗）与核心画质/隐私屏快切
public struct RemoteFloatingOrbView: View {
    @ObservedObject public var session: RemotePeerSession
    @ObservedObject private var permissions = PermissionsManager.shared

    @Binding public var controlModeEnabled: Bool
    public let isFullScreen: Bool
    public let currentScalingMode: CanvasScalingMode
    public let onToggleFullScreen: () -> Void
    public let onOpenDeviceConfiguration: () -> Void
    public let onOpenFileImporter: () -> Void

    @AppStorage("macard.floatingOrb.dockedLeft") private var isDockedLeft: Bool = false
    @AppStorage("macard.floatingOrb.verticalRatio") private var verticalRatio: Double = 0.16

    @State private var isExpanded: Bool = false
    @State private var isPinned: Bool = false
    @State private var isHoveringPod: Bool = false
    @State private var isIdleDimmed: Bool = false
    @State private var dragOffset: CGSize = .zero
    @State private var isDragging: Bool = false
    @State private var collapseWorkItem: DispatchWorkItem?
    @State private var idleDimWorkItem: DispatchWorkItem?
    @State private var isCommandHeld: Bool = false
    @State private var lastTriggeredLabel: String?

    private let orbSize: CGFloat = 40
    private let panelWidth: CGFloat = 304
    private let edgeMargin: CGFloat = 12

    private var showingPanel: Bool {
        isExpanded || isPinned || isCommandHeld
    }

    public var body: some View {
        GeometryReader { geo in
            let containerW = max(360, geo.size.width)
            let containerH = max(280, geo.size.height)
            let minTop: CGFloat = isFullScreen ? 28 : 10
            let maxCollapsedTop = max(minTop, containerH - orbSize - 12)
            let orbTopY = min(max(minTop, CGFloat(verticalRatio) * containerH), maxCollapsedTop)
            let maxExpandedTop = max(minTop, containerH - 390)
            let baseTopY = showingPanel ? min(orbTopY, maxExpandedTop) : orbTopY

            let rawTop = min(max(6, baseTopY + dragOffset.height), max(6, containerH - (showingPanel ? 200 : orbSize) - 6))
            let rawSide = max(4, edgeMargin + (isDockedLeft ? dragOffset.width : -dragOffset.width))

            ZStack(alignment: isDockedLeft ? .topLeading : .topTrailing) {
                Color.clear
                    .allowsHitTesting(false)

                Group {
                    if showingPanel {
                        expandedControlPod(in: geo.size)
                    } else {
                        collapsedOrb(in: geo.size)
                    }
                }
                .environment(\.colorScheme, .dark)
                .padding(.top, rawTop)
                .padding(isDockedLeft ? .leading : .trailing, min(rawSide, containerW - (showingPanel ? panelWidth : orbSize) - 6))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.spring(response: 0.22, dampingFraction: 0.86), value: showingPanel)
            .animation(.spring(response: 0.25, dampingFraction: 0.84), value: isDockedLeft)
        }
        .onAppear {
            scheduleIdleDim()
        }
        .onDisappear {
            collapseWorkItem?.cancel()
            idleDimWorkItem?.cancel()
            releaseHeldCommandIfNeeded()
        }
    }

    // MARK: - Collapsed Translucent Assistive Orb

    private func collapsedOrb(in containerSize: CGSize) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.86)))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(Color.white.opacity(0.22), lineWidth: 0.9)
                )
                .shadow(color: .black.opacity(0.36), radius: 8, y: 3)

            VStack(spacing: 3) {
                Image(systemName: controlModeEnabled ? "command" : "eye")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Circle()
                    .fill(session.state.isConnected ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber)
                    .frame(width: 5, height: 5)
            }
        }
        .frame(width: orbSize, height: orbSize)
        .opacity(isDragging || isHoveringPod || !isIdleDimmed ? 0.96 : 0.44)
        .scaleEffect(isDragging ? 1.06 : 1.0)
        .contentShape(Rectangle().inset(by: -6))
        .onHover { hovering in
            handleHoverChange(hovering)
        }
        .onTapGesture {
            cancelCollapse()
            withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                isExpanded = true
            }
        }
        .gesture(orbDragGesture(in: containerSize))
        .help("悬停展开远程快捷控制与实时网速仪表（按住可拖动位置）")
    }

    // MARK: - Expanded Hover Control Pod

    private func expandedControlPod(in containerSize: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            podHeaderBar(in: containerSize)

            OrbLiveTelemetryStrip(session: session, liveMetrics: session.liveMetrics)

            permissionInlineAlertIfNeeded

            Divider()
                .overlay(Color.white.opacity(0.10))

            shortcutsSection

            Divider()
                .overlay(Color.white.opacity(0.10))

            quickQualityAndToolsSection
        }
        .padding(11)
        .frame(width: panelWidth)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedRed: 0.08, green: 0.085, blue: 0.10, alpha: 0.90)))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        // 外扩 10pt 隐形缓冲热区，防止手指微移边缘导致面板收起
        .padding(10)
        .contentShape(Rectangle())
        .onHover { hovering in
            handleHoverChange(hovering)
        }
    }

    // MARK: - 1. Header Bar

    private func podHeaderBar(in containerSize: CGSize) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "circle.grid.2x2.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.38))
                MinimalStatusDot(
                    color: session.state.isConnected ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber,
                    size: 6.5
                )
                Text(session.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .gesture(orbDragGesture(in: containerSize))
            .help("按住标题可拖动悬浮球停靠位置")

            Spacer(minLength: 4)

            if let toast = lastTriggeredLabel {
                Text(toast)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MinimalTheme.onlineGreen)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MinimalTheme.onlineGreen.opacity(0.16), in: Capsule())
                    .transition(.opacity)
            }

            Button {
                controlModeEnabled.toggle()
                if !controlModeEnabled {
                    releaseHeldCommandIfNeeded()
                }
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: controlModeEnabled ? "cursorarrow.rays" : "eye")
                        .font(.system(size: 10, weight: .semibold))
                    Text(controlModeEnabled ? "控制中" : "仅观察")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(controlModeEnabled ? .white : .white.opacity(0.72))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    controlModeEnabled ? MinimalTheme.accentBlue.opacity(0.85) : Color.white.opacity(0.10),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("切换键鼠控制 / 仅观察模式 (紧急释放: ⌃⌥⌘Esc)")

            podIconButton(
                symbol: isPinned ? "pin.fill" : "pin",
                active: isPinned,
                help: isPinned ? "取消固定悬浮面板" : "固定展开面板"
            ) {
                isPinned.toggle()
            }

            podIconButton(
                symbol: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                active: false,
                help: isFullScreen ? "退出全屏 (⌃⌘F)" : "进入全屏 (⌃⌘F)"
            ) {
                onToggleFullScreen()
            }
        }
    }

    @ViewBuilder
    private var permissionInlineAlertIfNeeded: some View {
        if controlModeEnabled && !permissions.hasAccessibility {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MinimalTheme.warningAmber)
                Text("本机未开辅助功能，系统热键受限（可直接点下方按钮发送）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(2)
                Spacer(minLength: 2)
                Button("开启") {
                    permissions.promptAccessibility()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(MinimalTheme.warningAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if controlModeEnabled && session.telemetry?.accessibilityGranted == false {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MinimalTheme.warningAmber)
                Text("远程被控端未开启辅助功能权限，无法接收键鼠控制")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(MinimalTheme.warningAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - 2. Essential Remote System Shortcuts

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("远程桌面与窗口快捷键")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))

            // 第一行：左右桌面空间与调度中心
            HStack(spacing: 6) {
                shortcutGridButton(badge: "⌃←", title: "左桌面") {
                    sendRemoteArrowWithControl(keyCode: 123, label: "⌃←")
                }
                shortcutGridButton(badge: "⌃↑", title: "调度中心") {
                    sendRemoteArrowWithControl(keyCode: 126, label: "⌃↑")
                }
                shortcutGridButton(badge: "⌃→", title: "右桌面") {
                    sendRemoteArrowWithControl(keyCode: 124, label: "⌃→")
                }
            }

            // 第二行：跨应用切窗、同应用切窗、当前应用全部窗口
            HStack(spacing: 6) {
                shortcutGridButton(badge: "⌘Tab", title: "切应用") {
                    if isCommandHeld {
                        tapKeyWhileCommandHeld(keyCode: 48, label: "⌘+Tab")
                    } else {
                        sendRemoteCommandKey(keyCode: 48, label: "⌘Tab")
                    }
                }
                shortcutGridButton(badge: "⌘`", title: "同应用切窗") {
                    if isCommandHeld {
                        tapKeyWhileCommandHeld(keyCode: 50, label: "⌘+`")
                    } else {
                        sendRemoteCommandKey(keyCode: 50, label: "⌘`")
                    }
                }
                shortcutGridButton(badge: "⌃↓", title: "应用窗口") {
                    sendRemoteArrowWithControl(keyCode: 125, label: "⌃↓")
                }
            }

            // 第三行：按住 ⌘ 连续选应用 + 聚焦搜索 + 远程锁屏
            HStack(spacing: 5) {
                Button {
                    toggleHeldCommand()
                } label: {
                    HStack(spacing: 4) {
                        Text("⌘")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                        Text(isCommandHeld ? "松开激活" : "按住选窗")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        isCommandHeld ? MinimalTheme.accentBlue : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .help("点亮后在远程按住 ⌘，可连续点击「Tab 下一个」挑选应用，再次点击即可松开激活")

                if isCommandHeld {
                    Button {
                        tapKeyWhileCommandHeld(keyCode: 48, label: "Tab →")
                    } label: {
                        Text("Tab 下一个 →")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(MinimalTheme.warningAmber, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        sendRemoteCommandKey(keyCode: 49, label: "⌘Space")
                    } label: {
                        Text("⌘Space 搜索")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        sendRemoteShortcut(
                            keyCode: 12,
                            modifiers: [.maskControl, .maskCommand],
                            modKeyCodes: [(59, .maskControl), (55, .maskCommand)],
                            label: "⌃⌘Q"
                        )
                    } label: {
                        Text("⌃⌘Q 锁屏")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 3. Streamlined Quality & Core Tools

    private var quickQualityAndToolsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("画质与屏幕")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if let displays = session.telemetry?.displays, displays.count > 1 {
                    Button {
                        cycleRemoteDisplay(displays)
                    } label: {
                        Label("切屏 (\(displays.count))", systemImage: "display.2")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.80))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.09), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    let next: CanvasScalingMode = (currentScalingMode == .fillScreen) ? .aspectFit : .fillScreen
                    session.devicePreferences.scalingMode = next
                    flashAction(next == .fillScreen ? "无黑边铺满" : "等比适应")
                } label: {
                    Text(currentScalingMode == .fillScreen ? "铺满全屏" : "等比适应")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 4) {
                qualityQuickPill(tier: .ecoLowBW, shortTitle: "1.8M")
                qualityQuickPill(tier: .balanced5M, shortTitle: "3.8M")
                qualityQuickPill(tier: .ultra5M, shortTitle: "4.5M")
                qualityQuickPill(tier: .highSpeed12M, shortTitle: "16M")
                qualityQuickPill(tier: .lanReference, shortTitle: "原画")
            }

            HStack(spacing: 5) {
                toolActionButton(symbol: "arrow.clockwise", title: "刷新") {
                    session.requestKeyFrame()
                    flashAction("已刷画面")
                }
                let privacyOn = session.telemetry?.curtainModeActive == true
                toolActionButton(
                    symbol: privacyOn ? "display" : "eye.slash.fill",
                    title: privacyOn ? "亮物理屏" : "隐私屏",
                    highlighted: privacyOn
                ) {
                    session.sendAdminAction(privacyOn ? .wakeDisplay : .sleepDisplay)
                    flashAction(privacyOn ? "恢复物理屏" : "隐私虚拟屏")
                }
                toolActionButton(symbol: "arrow.up.doc", title: "传文件") {
                    onOpenFileImporter()
                }
                toolActionButton(symbol: "gearshape", title: "设置") {
                    onOpenDeviceConfiguration()
                }
            }
        }
    }

    // MARK: - Sub-Components

    private func podIconButton(symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(active ? MinimalTheme.accentBlue : .white.opacity(0.78))
                .frame(width: 24, height: 24)
                .background(
                    active ? MinimalTheme.accentBlue.opacity(0.20) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func shortcutGridButton(badge: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(badge)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 0.7)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func qualityQuickPill(tier: StreamQualityTier, shortTitle: String) -> some View {
        let isSelected = session.videoSettings.tier == tier
        return Button {
            session.devicePreferences.qualityTier = tier
            flashAction(shortTitle)
        } label: {
            Text(shortTitle)
                .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                .foregroundStyle(isSelected ? .white : .white.opacity(0.68))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    isSelected ? MinimalTheme.accentBlue.opacity(0.88) : Color.white.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tier.displayName)
    }

    private func toolActionButton(symbol: String, title: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(highlighted ? MinimalTheme.onlineGreen : .white.opacity(0.84))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                highlighted ? MinimalTheme.onlineGreen.opacity(0.15) : Color.white.opacity(0.07),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Hover, Drag & Remote Shortcut Dispatch

    private func handleHoverChange(_ hovering: Bool) {
        isHoveringPod = hovering
        if hovering {
            isIdleDimmed = false
            idleDimWorkItem?.cancel()
            cancelCollapse()
            if !isExpanded {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                    isExpanded = true
                }
            }
        } else {
            scheduleCollapseIfNeeded()
            scheduleIdleDim()
        }
    }

    private func cancelCollapse() {
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
    }

    private func scheduleCollapseIfNeeded() {
        cancelCollapse()
        guard !isPinned, !isCommandHeld, !isDragging else { return }
        let work = DispatchWorkItem {
            guard !isHoveringPod, !isPinned, !isCommandHeld, !isDragging else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                isExpanded = false
            }
        }
        collapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
    }

    private func scheduleIdleDim() {
        idleDimWorkItem?.cancel()
        let work = DispatchWorkItem {
            if !isHoveringPod && !showingPanel && !isDragging {
                withAnimation(.easeInOut(duration: 0.4)) {
                    isIdleDimmed = true
                }
            }
        }
        idleDimWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    private func orbDragGesture(in containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("RemoteSessionSpace"))
            .onChanged { value in
                isDragging = true
                isIdleDimmed = false
                cancelCollapse()
                dragOffset = value.translation
            }
            .onEnded { value in
                isDragging = false
                let w = max(360, containerSize.width)
                let h = max(280, containerSize.height)
                let activeW = showingPanel ? panelWidth : orbSize
                let startX = isDockedLeft ? edgeMargin : (w - activeW - edgeMargin)
                let finalMidX = startX + activeW * 0.5 + value.translation.width
                isDockedLeft = (finalMidX < w * 0.5)

                let newY = (CGFloat(verticalRatio) * h) + value.translation.height
                verticalRatio = Double(min(0.86, max(0.06, newY / h)))
                dragOffset = .zero
                if !isHoveringPod {
                    scheduleCollapseIfNeeded()
                    scheduleIdleDim()
                }
            }
    }

    private func flashAction(_ text: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            lastTriggeredLabel = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
            if lastTriggeredLabel == text {
                withAnimation(.easeIn(duration: 0.15)) {
                    lastTriggeredLabel = nil
                }
            }
        }
    }

    private func cycleRemoteDisplay(_ displays: [RemoteDisplayDescriptor]) {
        guard displays.count > 1 else { return }
        let currentID = session.currentDisplay?.displayID
        if let idx = displays.firstIndex(where: { $0.displayID == currentID }) {
            let next = displays[(idx + 1) % displays.count]
            session.selectDisplay(next.displayID)
            flashAction(next.name)
        } else if let first = displays.first {
            session.selectDisplay(first.displayID)
            flashAction(first.name)
        }
    }

    private func toggleHeldCommand() {
        isCommandHeld.toggle()
        let mods = isCommandHeld ? CGEventFlags.maskCommand.rawValue : 0
        session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 55, modifiers: mods))
    }

    private func releaseHeldCommandIfNeeded() {
        guard isCommandHeld else { return }
        isCommandHeld = false
        session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 55, modifiers: 0))
    }

    private func tapKeyWhileCommandHeld(keyCode: UInt16, label: String) {
        let mods = CGEventFlags.maskCommand.rawValue
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: mods))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: mods))
        }
        flashAction(label)
    }

    private func sendRemoteArrowWithControl(keyCode: UInt16, label: String) {
        releaseHeldCommandIfNeeded()
        let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
        session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: CGEventFlags.maskControl.rawValue))
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: arrowFlags.rawValue))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
            session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: arrowFlags.rawValue))
            session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: 0))
        }
        flashAction(label)
    }

    private func sendRemoteCommandKey(keyCode: UInt16, label: String) {
        sendRemoteShortcut(keyCode: keyCode, modifiers: .maskCommand, modKeyCodes: [(55, .maskCommand)], label: label)
    }

    private func sendRemoteShortcut(
        keyCode: UInt16,
        modifiers: CGEventFlags,
        modKeyCodes: [(UInt16, CGEventFlags)],
        label: String
    ) {
        releaseHeldCommandIfNeeded()
        var current = CGEventFlags()
        for (code, flag) in modKeyCodes {
            current.insert(flag)
            session.sendInput(InputPacket(kind: .flagsChanged, keyCode: code, modifiers: current.rawValue))
        }
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: modifiers.rawValue))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) {
            session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: modifiers.rawValue))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                var rel = modifiers
                for (code, flag) in modKeyCodes.reversed() {
                    rel.remove(flag)
                    session.sendInput(InputPacket(kind: .flagsChanged, keyCode: code, modifiers: rel.rawValue))
                }
            }
        }
        flashAction(label)
    }
}

/// 悬浮面板内的实时连接仪表盘：独立订阅 1Hz liveMetrics，绝不引起外层快捷键按钮重绘或悬停丢失
private struct OrbLiveTelemetryStrip: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                let transport = liveMetrics.videoUsesUDP ? "UDP" : "TCP"
                let codecText: String = {
                    guard let fmt = liveMetrics.videoFormat else { return "等待视频" }
                    let base = fmt.codec == .hevc ? "HEVC" : "H.264"
                    return (fmt.codec == .hevc && session.videoSettings.tier.usesChroma444) ? "\(base) 4:4:4" : base
                }()
                metricTag(transport, highlight: liveMetrics.videoUsesUDP)
                metricTag(codecText, highlight: false)
                if session.currentDisplay?.isHiDPI == true {
                    metricTag("HiDPI", highlight: false)
                }
                if session.telemetry?.virtualDisplayActive == true && session.telemetry?.curtainModeActive == true {
                    metricTag("隐私虚拟屏", highlight: true)
                } else if session.telemetry?.virtualDisplayActive == true {
                    metricTag("虚拟屏", highlight: true)
                } else if session.telemetry?.curtainModeActive == true {
                    metricTag("防窥黑屏", highlight: true)
                }
                Spacer()
                if let t = session.telemetry {
                    Text(String(format: "CPU %.0f%% · %.1fG", t.cpuUsagePercent, t.memoryUsedGB))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            HStack(spacing: 6) {
                metricCell(
                    value: String(format: "%.2f", liveMetrics.videoRates.mbps),
                    unit: "Mbps",
                    label: "实时网速"
                )
                metricCell(
                    value: String(format: "%.0f", liveMetrics.videoRates.fps),
                    unit: "fps",
                    label: "接收帧率"
                )
                metricCell(
                    value: liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs)" : "—",
                    unit: "ms",
                    label: "往返延迟"
                )
                metricCell(
                    value: liveMetrics.videoFormat.map { "\($0.encodedWidth)×\($0.encodedHeight)" } ?? "—",
                    unit: "",
                    label: liveMetrics.videoFormat.map { "桌面 \($0.logicalWidth)×\($0.logicalHeight)" } ?? "编码尺寸"
                )
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.7)
        )
    }

    private func metricTag(_ text: String, highlight: Bool) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(highlight ? MinimalTheme.onlineGreen : .white.opacity(0.78))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                highlight ? MinimalTheme.onlineGreen.opacity(0.16) : Color.white.opacity(0.09),
                in: Capsule()
            )
    }

    private func metricCell(value: String, unit: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.56))
                }
            }
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.48))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
