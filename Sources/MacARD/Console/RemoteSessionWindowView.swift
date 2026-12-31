import AppKit
import ARDCore
import SwiftUI
import UniformTypeIdentifiers

/// 现代化工具极简风独立高清远控窗口：
/// - 真 100% 零空地全屏：进入全屏自动隐藏系统原生 Toolbar + ignoresSafeArea(.all) 消除头部空地，
///   并默认启用无黑边全屏铺满（或一键将远程分辨率切换为与本地全屏显示器完全相同比例的 HiDPI 模式）消除左右两边空地
/// - 全屏顶部边缘触碰自动滑出极简悬浮控制胶囊（Auto-Hide Floating Edge HUD）
/// - 原生支持 Control + 方向键 透传切换远程桌面空间
public struct RemoteSessionWindowView: View {
    @ObservedObject public var session: RemotePeerSession
    @ObservedObject private var settings = AppSettings.shared

    @State private var controlModeEnabled: Bool = true
    @State private var selectedTier: StreamQualityTier = AppSettings.shared.defaultQualityTier
    @State private var selectedDisplayID: UInt32?
    @State private var remoteLogicalSize: CGSize = .zero
    @State private var scalingMode: CanvasScalingMode = .aspectFit
    @State private var isFullScreen: Bool = false
    @State private var showFullScreenHUD: Bool = false
    @State private var isHoveringHUD: Bool = false
    @State private var hasAutoSizedWindow = false
    @State private var hostNSWindow: NSWindow?
    @State private var showingMessagePrompt = false
    @State private var adminMessageText = ""
    @State private var showingFileImporter = false

    public init(session: RemotePeerSession) {
        self.session = session
    }

    public var body: some View {
        ZStack(alignment: .top) {
            MinimalTheme.canvasDark
                .ignoresSafeArea(.all)

            if session.state.isConnected {
                InteractiveRemoteCanvasRepresentable(
                    session: session,
                    isControlEnabled: controlModeEnabled,
                    scalingMode: scalingMode,
                    onRemoteLogicalSizeChanged: { logicalSize in
                        let aspectChanged = abs(logicalSize.width - remoteLogicalSize.width) > 2
                            || abs(logicalSize.height - remoteLogicalSize.height) > 2
                        remoteLogicalSize = logicalSize
                        if !isFullScreen && (!hasAutoSizedWindow || aspectChanged) {
                            hasAutoSizedWindow = true
                            fitWindowToRemoteAspectRatio(logicalSize)
                        }
                    },
                    onEscapeReleaseShortcut: {
                        controlModeEnabled = false
                    },
                    onDroppedFiles: { urls in
                        uploadFiles(urls)
                    },
                    onTopEdgeHoverChanged: { nearTop in
                        guard isFullScreen else { return }
                        if nearTop {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showFullScreenHUD = true
                            }
                        } else if !isHoveringHUD {
                            scheduleHideFullScreenHUD(delay: 0.35)
                        }
                    }
                )
                .ignoresSafeArea(.all)
            } else {
                connectionOverlay
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // 全屏模式下顶部自动隐藏极简悬浮抽屉（平时 0 像素遮挡，移至屏幕最上沿即滑出）
            if isFullScreen && showFullScreenHUD {
                fullScreenFloatingHUD
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(20)
            }

            floatingStatusToasts
                .padding(.top, (isFullScreen && showFullScreenHUD) ? 54 : 10)
        }
        .ignoresSafeArea(.all)
        .background(FullScreenWindowObserver(
            onWindowResolved: { win in
                if hostNSWindow !== win {
                    hostNSWindow = win
                }
            },
            onFullScreenChanged: { enteringFullScreen, win in
                handleFullScreenTransition(entering: enteringFullScreen, window: win)
            }
        ))
        .navigationTitle(session.displayName)
        .toolbar {
            if !isFullScreen {
                remoteMinimalToolbar
            }
        }
        .onAppear {
            controlModeEnabled = !session.isLocalMachine
            selectedTier = settings.defaultQualityTier
            if !session.state.isConnected {
                session.connect()
            }
            session.setRemoteWindowActive(true, tier: selectedTier, displayID: selectedDisplayID)
        }
        .onDisappear {
            if let win = hostNSWindow {
                win.toolbar?.isVisible = true
            }
            session.setRemoteWindowActive(false)
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result {
                uploadFiles(urls)
            }
        }
        .alert("发送消息到 \(session.displayName)", isPresented: $showingMessagePrompt) {
            TextField("通知内容", text: $adminMessageText)
            Button("发送") {
                session.sendAdminAction(.showMessage, message: adminMessageText)
                adminMessageText = ""
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - True Zero-Margin Fullscreen Transition & Floating HUD

    private func handleFullScreenTransition(entering: Bool, window: NSWindow?) {
        isFullScreen = entering
        if entering {
            // 1. 彻底隐藏系统原生 Toolbar 并启用全尺寸内容视图，消灭全屏头部空地
            window?.toolbar?.isVisible = false
            window?.titleVisibility = .hidden
            window?.titlebarAppearsTransparent = true
            // 2. 默认开启无黑边全屏铺满，彻底消灭左右两边空地（同时可一键切换远程为本机同比例原生 HiDPI）
            scalingMode = .fillScreen
            withAnimation(.easeOut(duration: 0.18)) {
                showFullScreenHUD = true
            }
            scheduleHideFullScreenHUD(delay: 1.8)
        } else {
            showFullScreenHUD = false
            isHoveringHUD = false
            window?.toolbar?.isVisible = true
            scalingMode = .aspectFit
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                fitWindowToRemoteAspectRatio(remoteLogicalSize)
            }
        }
    }

    private func scheduleHideFullScreenHUD(delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if isFullScreen && !isHoveringHUD {
                withAnimation(.easeIn(duration: 0.18)) {
                    showFullScreenHUD = false
                }
            }
        }
    }

    private var fullScreenFloatingHUD: some View {
        HStack(spacing: 10) {
            telemetryLabelContent

            Divider()
                .frame(height: 14)

            Picker("", selection: $controlModeEnabled) {
                Image(systemName: "eye").tag(false)
                Image(systemName: "cursorarrow").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 64)

            // 快捷远程桌面空间左右切换按钮（键盘直接按 Control + ←/→ 同样生效）
            HStack(spacing: 3) {
                Button {
                    switchRemoteDesktopSpace(directionLeft: true)
                } label: {
                    Image(systemName: "chevron.left.2")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("切换到远程左侧桌面空间 (Control + ←)")

                Button {
                    switchRemoteDesktopSpace(directionLeft: false)
                } label: {
                    Image(systemName: "chevron.right.2")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("切换到远程右侧桌面空间 (Control + →)")
            }

            Menu {
                displayAndHiDPIMenuItems
            } label: {
                Image(systemName: "display")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 26)

            Menu {
                qualityMenuItems
            } label: {
                Image(systemName: "speedometer")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 26)

            Menu {
                adminAndClipboardMenuItems
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 26)

            Button {
                hostNSWindow?.toggleFullScreen(nil)
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("退出全屏 (⌃⌘F)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        .onHover { hovering in
            isHoveringHUD = hovering
            if !hovering {
                scheduleHideFullScreenHUD(delay: 0.45)
            }
        }
    }

    // MARK: - Floating Minimal Toasts

    private var floatingStatusToasts: some View {
        VStack(spacing: 6) {
            if session.isLocalMachine && controlModeEnabled {
                HStack(spacing: 8) {
                    MinimalStatusDot(color: MinimalTheme.warningAmber, size: 6)
                    Text("本机控制已开启 · 按 ⌃⌥⌘Esc 释放")
                        .font(.system(size: 11.5, weight: .medium))
                    Button("仅观察") {
                        controlModeEnabled = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            if let progress = session.fileTransferProgress {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .frame(width: 90)
                    Text("传文件 \(Int(progress * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            if let banner = session.statusBannerMessage {
                Text(banner)
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            Spacer()
        }
    }

    private var currentDisplay: RemoteDisplayDescriptor? {
        guard let list = session.telemetry?.displays, !list.isEmpty else { return nil }
        if let id = selectedDisplayID, let found = list.first(where: { $0.displayID == id }) {
            return found
        }
        return list.first(where: \.isMain) ?? list[0]
    }

    private var telemetryLabelContent: some View {
        HStack(spacing: 7) {
            MinimalStatusDot(
                color: session.state.isConnected ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber,
                size: 6
            )
            Text(session.displayName)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)

            if session.state.isConnected {
                Text("·")
                    .foregroundStyle(.tertiary)
                let codec = session.activeVideoCodec == .hevc
                    ? (selectedTier.usesChroma444 ? "HEVC 4:4:4" : "HEVC 60fps")
                    : "H264"
                let vTag = session.telemetry?.virtualDisplayActive == true ? "虚拟屏 " : ""
                let hiDPI = currentDisplay?.isHiDPI == true ? " HiDPI" : ""
                let res = remoteLogicalSize.width > 0
                    ? "\(vTag)\(Int(remoteLogicalSize.width))×\(Int(remoteLogicalSize.height))\(hiDPI)"
                    : session.activeEncodedResolution
                Text(String(format: "%@ · %@ · %.2fM · %dms", codec, res, session.currentMbps, session.pingRTTMs))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Window Mode Unified Minimal Toolbar

    @ToolbarContentBuilder
    private var remoteMinimalToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            telemetryLabelContent
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(MinimalTheme.cardFill, in: Capsule())
                .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
        }

        ToolbarItem(placement: .primaryAction) {
            Picker("模式", selection: $controlModeEnabled) {
                Image(systemName: "eye").tag(false)
                Image(systemName: "cursorarrow").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 68)
            .help(controlModeEnabled ? "当前：键鼠控制模式 (Control+方向键可直接切远程桌面，⌃⌥⌘Esc 释放)" : "当前：仅观察模式")
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                displayAndHiDPIMenuItems
            } label: {
                Image(systemName: "display")
            }
            .help("全屏比例铺满、虚拟显示屏与 HiDPI 分辨率")
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                qualityMenuItems
            } label: {
                Image(systemName: "speedometer")
            }
            .help("60fps 高刷运动画质与带宽控制")
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                adminAndClipboardMenuItems
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .help("桌面空间切换、剪贴板、文件传输与 ARD 管控")
        }
    }

    // MARK: - Shared Menu Contents

    @ViewBuilder
    private var displayAndHiDPIMenuItems: some View {
        Section("画面铺满与全屏零空地") {
            ForEach(CanvasScalingMode.allCases) { mode in
                Button {
                    scalingMode = mode
                } label: {
                    HStack {
                        Text(mode.displayName)
                        if scalingMode == mode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Button {
                matchRemoteResolutionToLocalScreenAspect()
            } label: {
                Label("切换远程为本机屏幕原生比例 HiDPI (零拉伸零黑边)", systemImage: "rectangle.expand.vertical")
            }

            if !isFullScreen {
                Button {
                    fitWindowToRemoteAspectRatio(remoteLogicalSize)
                } label: {
                    Label("本地窗口贴合画面比例", systemImage: "aspectratio")
                }
            }
        }

        Divider()

        Section("虚拟显示屏 (远程关屏 / 合盖 / 无屏幕专用)") {
            let vActive = session.telemetry?.virtualDisplayActive == true
            Button {
                selectedDisplayID = nil
                session.sendAdminAction(.enableVirtualDisplayMain)
            } label: {
                HStack {
                    Label("启用虚拟主显示屏 (2K HiDPI · 关物理屏正常远控)", systemImage: "rectangle.on.rectangle.angled")
                    if vActive {
                        Image(systemName: "checkmark")
                    }
                }
            }

            Button {
                session.sendAdminAction(.enableVirtualDisplayExtended)
            } label: {
                Label("挂载虚拟扩展副屏 (新增第二块 2K 屏幕)", systemImage: "plus.rectangle.on.rectangle")
            }

            if vActive {
                Button {
                    selectedDisplayID = nil
                    session.sendAdminAction(.disableVirtualDisplay)
                } label: {
                    Label("关闭虚拟显示屏 (切回物理显示器)", systemImage: "xmark.rectangle")
                }
            }
        }

        Divider()

        if let displays = session.telemetry?.displays, displays.count > 1 {
            Section("切换显示器") {
                ForEach(displays) { disp in
                    Button {
                        selectedDisplayID = disp.displayID
                        session.setRemoteWindowActive(true, tier: selectedTier, displayID: disp.displayID)
                    } label: {
                        HStack {
                            Text("\(disp.name) (\(disp.currentWidth)×\(disp.currentHeight))")
                            if disp.displayID == currentDisplay?.displayID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }

        Button {
            session.switchToRecommended2KHiDPI(displayID: currentDisplay?.displayID)
        } label: {
            Label("一键 2K HiDPI (2560w)", systemImage: "sparkles.tv")
        }

        Menu {
            Button {
                session.preferredResolution = nil
            } label: {
                HStack {
                    Text(settings.globalDefaultResolution.map { "跟随全局 (\($0.displayName))" } ?? "保持远程当前分辨率")
                    if session.preferredResolution == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }

            if let disp = currentDisplay {
                let curSpec = PreferredResolutionSpec(width: disp.currentWidth, height: disp.currentHeight, isHiDPI: disp.isHiDPI)
                Button {
                    session.preferredResolution = curSpec
                } label: {
                    Label("固定当前 (\(curSpec.displayName)) 为默认", systemImage: "pin.fill")
                }
            }

            Divider()

            ForEach(PreferredResolutionSpec.commonPresets) { preset in
                Button {
                    session.preferredResolution = preset
                } label: {
                    HStack {
                        Text(preset.displayName)
                        if session.preferredResolution == preset {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label(
                session.preferredResolution.map { "默认: \($0.displayName)" } ?? "连接默认分辨率",
                systemImage: "pin"
            )
        }

        if let disp = currentDisplay, !disp.availableModes.isEmpty {
            Divider()
            Section("可用分辨率") {
                ForEach(disp.availableModes.prefix(20)) { mode in
                    Button {
                        session.switchDisplayHiDPIMode(displayID: disp.displayID, modeID: mode.modeID)
                    } label: {
                        HStack {
                            Text(mode.label)
                            if mode.isCurrent {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var qualityMenuItems: some View {
        Section("60fps 高刷运动画质档位") {
            ForEach(StreamQualityTier.remoteSelectableTiers) { tier in
                Button {
                    selectedTier = tier
                    settings.defaultQualityTier = tier
                    session.setRemoteWindowActive(true, tier: tier, displayID: selectedDisplayID)
                } label: {
                    HStack {
                        Text(tier.displayName)
                        if selectedTier == tier {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        Divider()

        Toggle("弱网按窗口缩小像素 (默认关闭以保持原生锐度)", isOn: Binding(
            get: { settings.adaptiveResolutionEnabled },
            set: { session.setAdaptiveViewportEnabled($0) }
        ))

        Toggle("HEVC (H.265) 硬件编码加速", isOn: Binding(
            get: { settings.preferHEVC },
            set: { val in
                settings.preferHEVC = val
                session.setRemoteWindowActive(true, tier: selectedTier, displayID: selectedDisplayID)
            }
        ))

        Button("请求关键帧刷新") {
            session.requestKeyFrame()
        }
    }

    @ViewBuilder
    private var adminAndClipboardMenuItems: some View {
        Section("远程桌面空间与系统快捷键") {
            Button("切换到左侧桌面空间 (Control + ←)") {
                switchRemoteDesktopSpace(directionLeft: true)
            }
            Button("切换到右侧桌面空间 (Control + →)") {
                switchRemoteDesktopSpace(directionLeft: false)
            }
            Button("打开调度中心 Mission Control (Control + ↑)") {
                sendRemoteArrowWithControl(keyCode: 126)
            }
            Button("打开 Spotlight 聚焦 (⌘Space)") {
                sendRemoteShortcut(keyCode: 49, modifiers: .maskCommand)
            }
            Button("切换远程前台应用 (⌘Tab)") {
                sendRemoteShortcut(keyCode: 48, modifiers: .maskCommand)
            }
        }

        Divider()

        Toggle("双向剪贴板同步", isOn: $settings.clipboardSyncEnabled)
        Button("立即推送本地剪贴板") {
            ClipboardSyncEngine.shared.triggerImmediateCheck()
        }
        Button {
            showingFileImporter = true
        } label: {
            Label("发送文件到 Downloads…", systemImage: "arrow.up.doc")
        }

        Divider()

        let curtainOn = session.telemetry?.curtainModeActive == true
        Button {
            session.sendAdminAction(curtainOn ? .disableCurtain : .enableCurtain)
        } label: {
            Label(curtainOn ? "解除窗帘隐私遮罩" : "开启 ARD 窗帘遮罩", systemImage: "lock.desktopcomputer")
        }

        Button("弹窗消息…") { showingMessagePrompt = true }
        Button("唤醒显示管线 / 自动兜底虚拟屏") { session.sendAdminAction(.wakeDisplay) }
        Button("黑屏省电远控 (切虚拟屏 + 遮蔽物理屏)") { session.sendAdminAction(.sleepDisplay) }
        Button("系统锁屏 (⌃⌘Q)") { session.sendAdminAction(.lockScreen) }
    }

    private var connectionOverlay: some View {
        VStack(spacing: 14) {
            switch session.state {
            case .connecting, .authenticating:
                ProgressView()
                    .controlSize(.regular)
                Text("正在连接 \(session.displayName)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.75))
            case let .failed(reason):
                Text(reason)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MinimalTheme.warningAmber)
                HStack(spacing: 8) {
                    SecureField("配对码", text: $session.passcodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(width: 140)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .foregroundStyle(.white)
                    Button("连接") {
                        session.connect()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            case .disconnected:
                Button("连接") {
                    session.connect()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .connected:
                EmptyView()
            }
        }
    }

    // MARK: - Helpers

    /// 自动在远程可用 HiDPI 分辨率中挑选与本机当前屏幕宽高比最一致的分辨率切换过去（若物理屏无匹配比例则自动启用包含全系比例的虚拟显示屏）
    private func matchRemoteResolutionToLocalScreenAspect() {
        let screen = hostNSWindow?.screen ?? NSScreen.main
        let localSize = screen?.frame.size ?? CGSize(width: 2560, height: 1440)
        let targetAspect = localSize.width / max(1, localSize.height)

        guard let disp = currentDisplay else { return }
        let candidates = disp.availableModes.filter { $0.width >= 1440 }
        let matched = candidates.min { a, b in
            let diffA = abs((CGFloat(a.width) / CGFloat(max(1, a.height))) - targetAspect) - (a.isHiDPI ? 0.015 : 0)
            let diffB = abs((CGFloat(b.width) / CGFloat(max(1, b.height))) - targetAspect) - (b.isHiDPI ? 0.015 : 0)
            return diffA < diffB
        }

        if let best = matched {
            let bestAspect = CGFloat(best.width) / CGFloat(max(1, best.height))
            // 若远程物理显示器没有接近本机比例（例如本机 16:10 MacBook 连远程 16:9 显示器，比例差 > 0.05），引导启用内置全比例的虚拟显示屏
            if abs(bestAspect - targetAspect) > 0.05 && session.telemetry?.virtualDisplayActive != true {
                session.sendAdminAction(.enableVirtualDisplayMain)
            } else {
                session.switchDisplayHiDPIMode(displayID: disp.displayID, modeID: best.modeID)
            }
        }
    }

    private func switchRemoteDesktopSpace(directionLeft: Bool) {
        sendRemoteArrowWithControl(keyCode: directionLeft ? 123 : 124)
    }

    private func sendRemoteArrowWithControl(keyCode: UInt16) {
        let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
        session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: CGEventFlags.maskControl.rawValue))
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: arrowFlags.rawValue))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: arrowFlags.rawValue))
            session.sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: 0))
        }
    }

    private func fitWindowToRemoteAspectRatio(_ remoteSize: CGSize) {
        guard !isFullScreen, remoteSize.width > 100, remoteSize.height > 100 else { return }
        guard let window = hostNSWindow, !window.styleMask.contains(.fullScreen) else { return }
        let screenFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let aspect = remoteSize.width / remoteSize.height
        let maxW = screenFrame.width * 0.86
        let maxH = screenFrame.height * 0.84

        var targetContentW = min(remoteSize.width, maxW)
        var targetContentH = targetContentW / aspect
        if targetContentH > maxH {
            targetContentH = maxH
            targetContentW = targetContentH * aspect
        }

        targetContentW = max(720, targetContentW.rounded())
        targetContentH = max(450, targetContentH.rounded())

        let currentContentRect = window.contentRect(forFrameRect: window.frame)
        let titleBarHeight = window.frame.height - currentContentRect.height

        let newFrameW = targetContentW
        let newFrameH = targetContentH + titleBarHeight
        let newOriginX = window.frame.midX - newFrameW * 0.5
        let newOriginY = window.frame.midY - newFrameH * 0.5

        var targetFrame = NSRect(x: newOriginX, y: newOriginY, width: newFrameW, height: newFrameH)
        targetFrame.origin.x = max(screenFrame.minX, min(targetFrame.origin.x, screenFrame.maxX - targetFrame.width))
        targetFrame.origin.y = max(screenFrame.minY, min(targetFrame.origin.y, screenFrame.maxY - targetFrame.height))

        window.setFrame(targetFrame, display: true, animate: true)
    }

    private func sendRemoteShortcut(keyCode: UInt16, modifiers: CGEventFlags) {
        session.sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: modifiers.rawValue))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            session.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: modifiers.rawValue))
        }
    }

    private func uploadFiles(_ urls: [URL]) {
        Task {
            for url in urls {
                _ = await session.sendFileToRemote(fileURL: url)
            }
        }
    }
}

/// 监听宿主 NSWindow 的原生全屏进出事件，确保全屏时彻底隐藏系统 Toolbar 消除头部空地
private struct FullScreenWindowObserver: NSViewRepresentable {
    let onWindowResolved: (NSWindow?) -> Void
    let onFullScreenChanged: (Bool, NSWindow?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let win = view.window {
                onWindowResolved(win)
                context.coordinator.observe(window: win, onFullScreenChanged: onFullScreenChanged)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let win = nsView.window {
                onWindowResolved(win)
                context.coordinator.observe(window: win, onFullScreenChanged: onFullScreenChanged)
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class Coordinator {
        private weak var observedWindow: NSWindow?
        private var tokens: [NSObjectProtocol] = []

        func observe(window: NSWindow, onFullScreenChanged: @escaping (Bool, NSWindow?) -> Void) {
            guard observedWindow !== window else { return }
            teardown()
            observedWindow = window
            window.collectionBehavior.insert(.fullScreenPrimary)

            let nc = NotificationCenter.default
            tokens.append(nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                onFullScreenChanged(true, window)
            })
            tokens.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                window?.toolbar?.isVisible = false
            })
            tokens.append(nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                onFullScreenChanged(false, window)
            })
            tokens.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                window?.toolbar?.isVisible = true
            })

            if window.styleMask.contains(.fullScreen) {
                onFullScreenChanged(true, window)
            }
        }

        func teardown() {
            let nc = NotificationCenter.default
            for t in tokens { nc.removeObserver(t) }
            tokens.removeAll()
            observedWindow = nil
        }
    }
}
