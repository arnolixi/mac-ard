import AppKit
import ARDCore
import SwiftUI

/// 远程桌面全屏与窗口通用的透明毛玻璃悬浮图层（HUD）：
/// - 常驻半透明轻量胶囊：随时直观展示实时传输信息（UDP/TCP、网速 Mbps、帧率 fps、延迟 ms、分辨率），无需寻找隐藏入口
/// - 透明图层快捷按钮：一键直达「调度中心」「App」「桌面」「应用程序窗口」及左右切换桌面，与 macOS 屏幕共享体验一致
/// - 支持展开透明下拉菜单（画质快切、虚拟屏休眠禁控、⌘按住选窗、传文件、设置）、自由拖拽位置及一键微缩为极简网速胶囊
public struct RemoteFloatingOrbView: View {
    @ObservedObject public var session: RemotePeerSession
    let renderDiagnostics: RenderDiagnosticsSource
    @ObservedObject private var permissions = PermissionsManager.shared

    @Binding public var controlModeEnabled: Bool
    @Binding var isCommandHeld: Bool
    @Binding var pointerOverTools: Bool
    let canForwardInput: Bool
    public let isFullScreen: Bool
    public let currentScalingMode: CanvasScalingMode
    public let onToggleFullScreen: () -> Void
    public let onOpenDeviceConfiguration: () -> Void
    public let onOpenFileImporter: () -> Void

    @AppStorage("macard.hud.horizontalRatio") private var horizontalRatio: Double = 0.50
    @AppStorage("macard.hud.verticalRatio") private var verticalRatio: Double = 0.04
    @AppStorage("macard.hud.compactChipMode") private var isCompactChipMode: Bool = false

    @State private var isMenuOpen: Bool = false
    @State private var isHoveringHUD: Bool = false
    @GestureState private var dragTranslation: CGSize = .zero
    private var isDragging: Bool { dragTranslation != .zero }
    @State private var lastTriggeredLabel: String?

    private var activeOpacity: Double {
        if isDragging || isHoveringHUD || isMenuOpen || isCommandHeld {
            return 0.96
        }
        return isCompactChipMode ? 0.56 : 0.68
    }

    public var body: some View {
        GeometryReader { geo in
            let containerW = max(520, geo.size.width)
            let containerH = max(340, geo.size.height)
            // 全屏时默认避开顶部 0..24pt 系统自动下拉菜单栏触发区，防止与系统菜单栏互相遮挡
            let minTop: CGFloat = isFullScreen ? 30 : 10
            let maxTop: CGFloat = max(minTop, containerH - (isMenuOpen || isCommandHeld ? 330 : 54))
            let halfSafeWidth: CGFloat = {
                if isMenuOpen || isCommandHeld { return min(containerW * 0.48, 262) }
                if isCompactChipMode { return 115 }
                return min(containerW * 0.48, isFullScreen ? 360 : 250)
            }()
            let minCenterX = halfSafeWidth
            let maxCenterX = max(minCenterX, containerW - halfSafeWidth)

            let baseCenterX = min(max(minCenterX, CGFloat(horizontalRatio) * containerW), maxCenterX)
            let baseTopY = min(max(minTop, CGFloat(verticalRatio) * containerH), maxTop)

            let finalCenterX = min(max(minCenterX, baseCenterX + dragTranslation.width), maxCenterX)
            let finalTopY = min(max(minTop, baseTopY + dragTranslation.height), maxTop)

            let horizontalDelta = finalCenterX - containerW * 0.5

            VStack(spacing: 6) {
                if isCompactChipMode && !isMenuOpen && !isCommandHeld {
                    compactTelemetryChip(containerSize: geo.size)
                } else {
                    translucentActionBar(containerSize: geo.size)
                }

                if isMenuOpen || isCommandHeld {
                    translucentDropdownMenu
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                }
            }
            .environment(\.colorScheme, .dark)
            .opacity(activeOpacity)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) {
                    isHoveringHUD = hovering
                }
            }
            .padding(.top, finalTopY)
            .offset(x: horizontalDelta)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .animation(.spring(response: 0.22, dampingFraction: 0.86), value: isMenuOpen)
            .animation(.spring(response: 0.22, dampingFraction: 0.86), value: isCompactChipMode)
        }
        .onChange(of: isHoveringHUD || isDragging) { _, active in
            pointerOverTools = active
        }
        .onDisappear {
            pointerOverTools = false
            releaseHeldCommandIfNeeded()
        }
    }

    // MARK: - 1. Compact Live Telemetry Micro-Capsule (微缩态仍实时可见网速与延迟)

    private func compactTelemetryChip(containerSize: CGSize) -> some View {
        HStack(spacing: 7) {
            MinimalStatusDot(
                color: session.state.isConnected ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber,
                size: 6
            )
            HUDCompactMetricsLabel(liveMetrics: session.liveMetrics)

            Button {
                isCompactChipMode = false
            } label: {
                Image(systemName: "rectangle.expand.vertical")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.plain)
            .help("展开透明快捷按钮栏（调度中心 / App / 桌面 / 应用窗口）")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(translucentGlassBackground(cornerRadius: 18))
        .gesture(hudDragGesture(in: containerSize))
        .onTapGesture(count: 2) {
            isCompactChipMode = false
        }
        .help("实时传输状态胶囊（按住可拖动位置，点击右侧图标展开透明功能按钮）")
    }

    // MARK: - 2. Main Translucent Layer Bar (实时传输信息 + 透明图层按钮 + 菜单)

    private func translucentActionBar(containerSize: CGSize) -> some View {
        HStack(spacing: 6) {
            // 左侧：拖拽把手 + 实时传输指标（网速、帧率、延迟、分辨率随时可见）
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.42))

                MinimalStatusDot(
                    color: session.state.isConnected ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber,
                    size: 6
                )

                HUDInlineTelemetryLabel(session: session, liveMetrics: session.liveMetrics, isFullScreen: isFullScreen)
            }
            .padding(.leading, 4)
            .padding(.trailing, 2)
            .contentShape(Rectangle())
            .gesture(hudDragGesture(in: containerSize))
            .help("按住此处可自由拖动透明悬浮栏位置")

            thinVerticalDivider

            // 中部：透明图层核心系统按钮（左桌面 | 调度中心 | App | 桌面 | 应用程序窗口 | 右桌面）
            HStack(spacing: 3) {
                transparentIconButton(symbol: "chevron.left", help: "向左切换远程桌面 (⌃←)") {
                    releaseHeldCommandIfNeeded()
                    session.triggerSwitchSpace(left: true)
                    flashToast("左桌面")
                }
                transparentLayerButton(symbol: "rectangle.3.group", title: "调度中心") {
                    session.triggerMissionControl()
                    flashToast("调度中心")
                }

                transparentLayerButton(symbol: "square.grid.3x3.fill", title: "App") {
                    session.triggerAppLauncher()
                    flashToast("App")
                }

                transparentLayerButton(symbol: "menubar.dock.rectangle", title: "桌面") {
                    session.triggerShowDesktop()
                    flashToast("显示桌面")
                }

                transparentLayerButton(symbol: "macwindow.on.rectangle", title: "应用程序窗口") {
                    session.triggerApplicationWindows()
                    flashToast("应用窗口")
                }

                transparentIconButton(symbol: "chevron.right", help: "向右切换远程桌面 (⌃→)") {
                    releaseHeldCommandIfNeeded()
                    session.triggerSwitchSpace(left: false)
                    flashToast("右桌面")
                }
            }
            .disabled(!canForwardInput)

            thinVerticalDivider

            // 右侧：动作反馈 + 更多菜单开关 + 全屏退出 + 微缩按钮
            HStack(spacing: 4) {
                if let toast = lastTriggeredLabel {
                    Text(toast)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MinimalTheme.onlineGreen)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MinimalTheme.onlineGreen.opacity(0.18), in: Capsule())
                }

                Button {
                    isMenuOpen.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("菜单")
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: isMenuOpen ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(isMenuOpen ? .white : .white.opacity(0.90))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isMenuOpen ? MinimalTheme.accentBlue.opacity(0.82) : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .help("展开传输详情、画质快切、切应用热键与隐私休眠屏控制")

                if isFullScreen {
                    transparentIconButton(
                        symbol: "arrow.down.right.and.arrow.up.left",
                        help: "退出全屏 (⌃⌘F)"
                    ) {
                        onToggleFullScreen()
                    }
                }

                transparentIconButton(
                    symbol: "minus",
                    help: "收起为微缩网速胶囊"
                ) {
                    isMenuOpen = false
                    releaseHeldCommandIfNeeded()
                    isCompactChipMode = true
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(translucentGlassBackground(cornerRadius: 14))
    }

    // MARK: - 3. Attached Translucent Glass Menu Drawer (展开详情与快捷菜单)

    private var translucentDropdownMenu: some View {
        VStack(alignment: .leading, spacing: 9) {
            NetworkDiagnosticsButton(session: session, source: renderDiagnostics) {
                HUDDetailedTelemetryCard(session: session, liveMetrics: session.liveMetrics)
            }

            if controlModeEnabled && (!permissions.hasAccessibility || session.telemetry?.accessibilityGranted == false) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MinimalTheme.warningAmber)
                    Text(!permissions.hasAccessibility
                         ? "本机未开启辅助功能权限，本地物理热键直通受限"
                         : "远程主机未开启辅助功能权限，无法注入键鼠操作")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.88))
                    Spacer()
                    if !permissions.hasAccessibility {
                        Button("去开启") { permissions.promptAccessibility() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        Button("重置缓存") { permissions.resetLocalTCCAndReauthorize() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else if session.telemetry?.accessibilityGranted == false {
                        Button("远程重置并授权") {
                            session.resetRemoteStaleTCCAndReauthorize(preferAccessibilityPane: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(MinimalTheme.warningAmber.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            }

            // 窗口与应用切换快捷键行
            HStack(spacing: 5) {
                menuActionChip(badge: "⌘Tab", title: "切应用") {
                    if isCommandHeld {
                        tapKeyWhileCommandHeld(keyCode: 48, label: "⌘+Tab")
                    } else {
                        session.triggerSwitchRemoteApp()
                        flashToast("切应用")
                    }
                }
                menuActionChip(badge: "⌘`", title: "同应用切窗") {
                    if isCommandHeld {
                        tapKeyWhileCommandHeld(keyCode: 50, label: "⌘+`")
                    } else {
                        session.triggerCycleSameAppWindow()
                        flashToast("同应用切窗")
                    }
                }
                menuActionChip(badge: "⌘Space", title: "聚焦搜索") {
                    releaseHeldCommandIfNeeded()
                    session.triggerRemoteSpotlight()
                    flashToast("搜索")
                }

                Button {
                    isCommandHeld.toggle()
                } label: {
                    Text(isCommandHeld ? "松开 ⌘ 激活" : "按住 ⌘ 选窗")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            isCommandHeld ? MinimalTheme.accentBlue : Color.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                }
                .buttonStyle(.plain)

                if isCommandHeld {
                    Button {
                        tapKeyWhileCommandHeld(keyCode: 48, label: "Tab →")
                    } label: {
                        Text("下一个 →")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(MinimalTheme.warningAmber, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .disabled(!canForwardInput)

            Divider().overlay(Color.white.opacity(0.12))

            // 画质与显示比例快切
            HStack(spacing: 5) {
                Text("画质")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                qualityPill(.ecoLowBW, "1.8M")
                qualityPill(.balanced5M, "3.8M")
                qualityPill(.ultra5M, "4.5M")
                qualityPill(.highSpeed12M, "16M")
                qualityPill(.lanReference, "原画")

                Spacer(minLength: 4)

                Button {
                    let next: CanvasScalingMode = (currentScalingMode == .fillScreen) ? .aspectFit : .fillScreen
                    session.devicePreferences.scalingMode = next
                    flashToast(next == .fillScreen ? "无黑边铺满" : "等比适应")
                } label: {
                    Text(currentScalingMode == .fillScreen ? "铺满全屏" : "等比适应")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }

            // 底部控制开关与工具行
            HStack(spacing: 6) {
                Button {
                    controlModeEnabled.toggle()
                    if !controlModeEnabled { releaseHeldCommandIfNeeded() }
                } label: {
                    Label(controlModeEnabled ? "键鼠控制中" : "仅观察模式",
                          systemImage: controlModeEnabled ? "cursorarrow.rays" : "eye")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            controlModeEnabled ? MinimalTheme.accentBlue.opacity(0.85) : Color.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                }
                .buttonStyle(.plain)

                let virtualSleepLocked = session.telemetry?.curtainModeActive == true || session.telemetry?.virtualDisplayActive == true
                Button {
                    session.sendAdminAction(virtualSleepLocked ? .wakeDisplay : .sleepDisplay)
                    flashToast(virtualSleepLocked ? "恢复物理屏" : "虚拟屏休眠禁控")
                } label: {
                    Label(virtualSleepLocked ? "恢复物理屏" : "虚拟屏休眠禁控",
                          systemImage: virtualSleepLocked ? "display" : "moon.zzz.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(virtualSleepLocked ? MinimalTheme.onlineGreen : .white.opacity(0.88))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            virtualSleepLocked ? MinimalTheme.onlineGreen.opacity(0.16) : Color.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                }
                .buttonStyle(.plain)
                .help("使用虚拟屏时自动关闭远程物理屏背光并禁止外部物理键鼠操作")

                if let displays = session.telemetry?.displays, displays.count > 1 {
                    Button {
                        cycleRemoteDisplay(displays)
                    } label: {
                        Label("切屏(\(displays.count))", systemImage: "display.2")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 2)

                menuIconTool(symbol: "arrow.clockwise", help: "刷新远程画面") {
                    session.refreshVideoStream()
                    flashToast("已请求刷新")
                }
                menuIconTool(symbol: "lock.fill", help: "远程系统锁屏") {
                    session.sendAdminAction(.lockScreen)
                    flashToast("正在请求锁屏")
                }
                menuIconTool(symbol: "arrow.up.doc", help: "发送文件到远程 Downloads") {
                    isMenuOpen = false
                    onOpenFileImporter()
                }
                menuIconTool(symbol: "gearshape", help: "打开设备配置") {
                    isMenuOpen = false
                    onOpenDeviceConfiguration()
                }
            }
        }
        .padding(11)
        .frame(width: 500)
        .background(translucentGlassBackground(cornerRadius: 14, darker: true))
    }

    // MARK: - Translucent Visual Components

    private func translucentGlassBackground(cornerRadius: CGFloat, darker: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.black.opacity(darker ? 0.62 : 0.36))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.white.opacity(0.20), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
    }

    private var thinVerticalDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 0.8, height: 18)
            .padding(.horizontal, 1)
    }

    private func transparentLayerButton(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            refocusRemoteCanvasIfNeeded()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 0.6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func transparentIconButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            refocusRemoteCanvasIfNeeded()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.86))
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func refocusRemoteCanvasIfNeeded() {
        guard controlModeEnabled, !isMenuOpen, let window = NSApp.keyWindow else { return }
        DispatchQueue.main.async { [weak window] in
            guard let win = window, win.isKeyWindow, session.remoteWindowSubscribed else { return }
            func findCanvas(in view: NSView) -> InteractiveRemoteCanvasNSView? {
                if let canvas = view as? InteractiveRemoteCanvasNSView { return canvas }
                for sub in view.subviews {
                    if let found = findCanvas(in: sub) { return found }
                }
                return nil
            }
            if let root = win.contentView, let canvas = findCanvas(in: root), win.firstResponder !== canvas {
                win.makeFirstResponder(canvas)
            }
        }
    }

    private func menuActionChip(badge: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(badge)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func qualityPill(_ tier: StreamQualityTier, _ label: String) -> some View {
        let selected = session.videoSettings.tier == tier
        return Button {
            session.devicePreferences.qualityTier = tier
            flashToast(label)
        } label: {
            Text(label)
                .font(.system(size: 10, weight: selected ? .bold : .medium, design: .monospaced))
                .foregroundStyle(selected ? .white : .white.opacity(0.72))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    selected ? MinimalTheme.accentBlue.opacity(0.88) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .help(tier.displayName)
    }

    private func menuIconTool(symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 28, height: 28)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Drag & Interaction Helpers

    private func hudDragGesture(in containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("RemoteSessionSpace"))
            .updating($dragTranslation) { value, translation, _ in
                translation = value.translation
            }
            .onEnded { value in
                let w = max(520, containerSize.width)
                let h = max(340, containerSize.height)
                let newX = (CGFloat(horizontalRatio) * w) + value.translation.width
                let newY = (CGFloat(verticalRatio) * h) + value.translation.height
                horizontalRatio = Double(min(0.86, max(0.14, newX / w)))
                verticalRatio = Double(min(0.88, max(0.02, newY / h)))
            }
    }

    private func flashToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            lastTriggeredLabel = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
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
            flashToast(next.name)
        } else if let first = displays.first {
            session.selectDisplay(first.displayID)
            flashToast(first.name)
        }
    }

    private func releaseHeldCommandIfNeeded() {
        guard isCommandHeld else { return }
        isCommandHeld = false
    }

    private func tapKeyWhileCommandHeld(keyCode: UInt16, label: String) {
        let mods = CGEventFlags.maskCommand.rawValue
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: mods))
        session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: mods))
        flashToast(label)
    }
}

// MARK: - Decoupled 1Hz Telemetry Subviews (避免每秒网速刷新导致按钮抖动或下拉菜单关闭)

private struct HUDCompactMetricsLabel: View {
    @ObservedObject var liveMetrics: VideoLiveMetrics

    var body: some View {
        let transport = liveMetrics.videoUsesUDP ? "UDP" : "TCP"
        let rtt = liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs)ms" : "—"
        let metrics = String(format: "%@ · %.2fM · %.0ffps · %@",
                             transport, liveMetrics.videoRates.mbps, liveMetrics.videoRates.fps, rtt)
        Text(liveMetrics.videoFormat == nil ? "未收到视频 · \(rtt)" : metrics)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
    }
}

private struct HUDInlineTelemetryLabel: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics
    let isFullScreen: Bool

    var body: some View {
        let transport = liveMetrics.videoUsesUDP ? "UDP" : "TCP"
        let rtt = liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs)ms" : "—"
        HStack(spacing: 5) {
            if let format = liveMetrics.videoFormat {
                Text(transport)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(liveMetrics.videoUsesUDP ? MinimalTheme.onlineGreen : .white.opacity(0.85))
                let res = "\(format.encodedWidth)×\(format.encodedHeight)"
                let metrics = isFullScreen
                    ? String(format: "%.2f Mbps · %.0f fps · %@ · %@", liveMetrics.videoRates.mbps, liveMetrics.videoRates.fps, rtt, res)
                    : String(format: "%.1fM · %@", liveMetrics.videoRates.mbps, rtt)
                Text(metrics)
            } else {
                Text("未收到视频 · \(rtt)")
            }
        }
        .font(.system(size: isFullScreen ? 10.5 : 10, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(isFullScreen ? 0.90 : 0.82))
        .lineLimit(1)
    }
}

private struct HUDDetailedTelemetryCard: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(session.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let fmt = liveMetrics.videoFormat {
                        let transport = liveMetrics.videoUsesUDP ? "UDP 视频" : "TCP 视频"
                        tagBadge(transport, green: liveMetrics.videoUsesUDP)
                        tagBadge(fmt.codec == .hevc ? "HEVC" : "H.264", green: false)
                    } else {
                        tagBadge("未收到视频", green: false)
                    }
                    if session.telemetry?.virtualDisplayActive == true {
                        tagBadge("虚拟屏已创建", green: true)
                    }
                }

                if let fmt = liveMetrics.videoFormat {
                    let hiDPI = session.currentDisplay?.isHiDPI == true ? " HiDPI" : ""
                    let hostStats = session.telemetry.map {
                        String(format: " · 远程 CPU %.0f%% / 内存 %.1fG", $0.cpuUsagePercent, $0.memoryUsedGB)
                    } ?? ""
                    Text("编码 \(fmt.encodedWidth)×\(fmt.encodedHeight) · 远程桌面 \(fmt.logicalWidth)×\(fmt.logicalHeight)\(hiDPI)\(hostStats)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                let rtt = liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs) ms" : "— ms"
                if liveMetrics.videoFormat != nil {
                    Text(String(format: "%.2f Mbps", liveMetrics.videoRates.mbps))
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                Text(liveMetrics.videoFormat == nil ? "控制延迟 \(rtt)" : String(format: "%.0f fps · %@", liveMetrics.videoRates.fps, rtt))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.68))
            }
            Label("诊断", systemImage: "waveform.path.ecg")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .fixedSize()
        }
        .padding(9)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func tagBadge(_ text: String, green: Bool) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(green ? MinimalTheme.onlineGreen : .white.opacity(0.82))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                green ? MinimalTheme.onlineGreen.opacity(0.16) : Color.white.opacity(0.10),
                in: Capsule()
            )
    }
}
