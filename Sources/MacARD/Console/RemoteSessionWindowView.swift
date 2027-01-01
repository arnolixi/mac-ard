import AppKit
import ARDCore
import SwiftUI
import UniformTypeIdentifiers

extension RemotePeerSession {
    var readyForRemoteInput: Bool {
        state.isConnected && inputTargetReady && presentationReady && !inputBusy && !waitingForRemoteFrame
            && telemetry?.screenRecordingGranted == true
            && telemetry?.accessibilityGranted == true
            && telemetry?.videoStartupStatus?.failed != true
    }
}

/// 远程桌面主会话视图：
/// - 全屏彻底零黑边铺满，废除与 macOS 系统顶栏打架的顶部隐藏条，统一由侧边可拖拽「极简悬浮球 (RemoteFloatingOrbView)」承载实时连接仪表、远程系统快捷键与画质快切
/// - 窗口模式保留清爽极简顶栏，并支持随时显示/隐藏侧边快捷悬浮球
public struct RemoteSessionWindowView: View {
    @ObservedObject public var session: RemotePeerSession
    @ObservedObject private var permissions = PermissionsManager.shared

    @AppStorage("macard.floatingOrb.visibleInWindow") private var showOrbInWindow: Bool = true
    @State private var controlModeEnabled: Bool = true
    @State private var commandHeld = false
    @State private var pointerOverTools = false
    @State private var renderDiagnostics = RenderDiagnosticsSource()
    @State private var inputFormat: VideoReceptionStats.Format?
    @State private var showingDeviceConfiguration = false
    @State private var remoteLogicalSize: CGSize = .zero
    @State private var isFullScreen: Bool = false
    @State private var hasAutoSizedWindow = false
    @State private var hostNSWindow: NSWindow?
    @State private var showingFileImporter = false

    public init(session: RemotePeerSession) {
        self.session = session
    }

    private var scalingMode: CanvasScalingMode {
        session.devicePreferences.scalingMode ?? (isFullScreen ? .fillScreen : .aspectFit)
    }

    private var canForwardInput: Bool {
        controlModeEnabled && !showingDeviceConfiguration && !showingFileImporter
            && inputFormat != nil && session.readyForRemoteInput
    }

    public var body: some View {
        ZStack(alignment: .top) {
            MinimalTheme.canvasDark
                .ignoresSafeArea(.all)

            if session.state.isConnected {
                InteractiveRemoteCanvasRepresentable(
                    session: session,
                    renderDiagnostics: renderDiagnostics,
                    isControlEnabled: canForwardInput,
                    pointerOverTools: pointerOverTools,
                    commandHeld: $commandHeld,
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
                    }
                )
                .ignoresSafeArea(.all)

                WaitingForVideoDiagnosticOverlay(
                    session: session,
                    liveMetrics: session.liveMetrics
                )
                .zIndex(18)

                // 全屏下始终启用侧边悬浮球；窗口模式下默认启用且可在顶栏一键开关
                if isFullScreen || showOrbInWindow {
                    RemoteFloatingOrbView(
                        session: session,
                        renderDiagnostics: renderDiagnostics,
                        controlModeEnabled: $controlModeEnabled,
                        isCommandHeld: $commandHeld,
                        pointerOverTools: $pointerOverTools,
                        canForwardInput: canForwardInput,
                        isFullScreen: isFullScreen,
                        currentScalingMode: scalingMode,
                        onToggleFullScreen: {
                            hostNSWindow?.toggleFullScreen(nil)
                        },
                        onOpenDeviceConfiguration: {
                            showingDeviceConfiguration = true
                        },
                        onOpenFileImporter: {
                            showingFileImporter = true
                        }
                    )
                    .zIndex(25)
                }

                if controlModeEnabled {
                    RemoteAccessibilityHintBanner(
                        session: session,
                        liveMetrics: session.liveMetrics
                    )
                    .zIndex(22)
                }
            } else {
                connectionOverlay
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isFullScreen {
                    HStack {
                        Spacer()
                        Button("退出全屏") {
                            hostNSWindow?.toggleFullScreen(nil)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(18)
                    }
                }
            }

            floatingStatusToasts
                .padding(.top, 14)
                .allowsHitTesting(false)
        }
        .coordinateSpace(name: "RemoteSessionSpace")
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
        .focusedSceneValue(\.activeRemoteSession, session)
        .toolbar {
            if !isFullScreen {
                remoteMinimalToolbar
            }
        }
        .onAppear {
            AppLifecycleCoordinator.shared.remoteWindowDidAppear()
            permissions.refresh()
            if !session.state.isConnected {
                session.connect()
            }
            session.setRemoteWindowActive(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
        // 只订阅首帧和格式变化，避免随每次速率刷新重建工具栏。
        .onReceive(session.liveMetrics.$videoFormat.removeDuplicates()) { inputFormat = $0 }
        .onChange(of: canForwardInput) { _, enabled in
            if !enabled { commandHeld = false }
        }
        .onDisappear {
            if let win = hostNSWindow {
                win.toolbar?.isVisible = true
            }
            session.setRemoteWindowActive(false)
            AppLifecycleCoordinator.shared.remoteWindowDidDisappear()
        }
        .sheet(isPresented: $showingDeviceConfiguration) {
            DeviceConfigurationSheet(session: session)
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
    }

    // MARK: - Fullscreen Transition

    private func handleFullScreenTransition(entering: Bool, window: NSWindow?) {
        isFullScreen = entering
        if entering {
            window?.toolbar?.isVisible = false
            window?.titleVisibility = .hidden
            window?.titlebarAppearsTransparent = true
        } else {
            window?.toolbar?.isVisible = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                fitWindowToRemoteAspectRatio(remoteLogicalSize)
            }
        }
    }

    // MARK: - Non-Intrusive Transient Toasts (File Progress & Status Banners)

    private var floatingStatusToasts: some View {
        VStack(spacing: 6) {
            if controlModeEnabled && session.state.isConnected && !session.waitingForRemoteFrame
                && session.telemetry?.screenRecordingGranted == true
                && session.telemetry?.accessibilityGranted == true
                && session.telemetry?.videoStartupStatus?.failed != true
                && (session.inputBusy || !session.presentationReady) {
                Text(session.inputBusy ? "其他控制端正在操作，键鼠已暂停" : "正在恢复本机画面，键鼠已暂停")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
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

    // MARK: - Window Mode Unified Minimal Toolbar

    @ToolbarContentBuilder
    private var remoteMinimalToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            NetworkDiagnosticsButton(session: session, source: renderDiagnostics) {
                SessionTelemetryLabelView(session: session, liveMetrics: session.liveMetrics)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(MinimalTheme.cardFill, in: Capsule())
                    .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
            }
            .disabled(!session.state.isConnected)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Picker("远程模式", selection: $controlModeEnabled) {
                Image(systemName: "eye").accessibilityLabel("仅观察").tag(false)
                Image(systemName: "cursorarrow").accessibilityLabel("控制").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 68)
            .help(controlModeEnabled ? "键鼠控制中，按 ⌃⌥⌘Esc 切换为仅观察" : "仅观察")
            .disabled(!session.state.isConnected)

            Button {
                showOrbInWindow.toggle()
            } label: {
                Label("透明快捷栏", systemImage: showOrbInWindow ? "menubar.rectangle" : "rectangle.dashed")
                    .labelStyle(.iconOnly)
            }
            .help(showOrbInWindow ? "隐藏窗口内透明快捷图层（全屏时自动显示）" : "显示窗口内透明快捷图层")

            Button {
                showingDeviceConfiguration = true
            } label: {
                Label("设备配置", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
            }
            .help("设备配置")

            Button {
                hostNSWindow?.toggleFullScreen(nil)
            } label: {
                Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.iconOnly)
            }
            .help("进入全屏 (⌃⌘F)")
        }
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

    private func uploadFiles(_ urls: [URL]) {
        Task {
            for url in urls {
                _ = await session.sendFileToRemote(fileURL: url)
            }
        }
    }
}

/// 窗口顶栏胶囊：独立观察 1Hz 实时码率/帧率/RTT，不影响工具栏按钮稳定性
private struct SessionTelemetryLabelView: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics

    var body: some View {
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
                if session.telemetry?.screenRecordingGranted == false {
                    Text("等待远程授予录屏权限")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MinimalTheme.warningAmber)
                } else if session.telemetry?.videoStartupStatus?.failed == true || liveMetrics.firstFrameTimedOut {
                    Text(liveMetrics.firstFrameTimedOut ? "等待首帧超时" : "视频启动失败")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MinimalTheme.warningAmber)
                } else if !session.waitingForRemoteFrame, let format = liveMetrics.videoFormat {
                    let codec = format.codec == .hevc ? "HEVC" : "H.264"
                    let pixels = "\(format.encodedWidth)×\(format.encodedHeight)"
                    let rtt = liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs) ms" : "— ms"
                    let rates = String(format: "%.2f Mbps · %.0f fps", liveMetrics.videoRates.mbps, liveMetrics.videoRates.fps)
                    let transport = liveMetrics.videoUsesUDP ? "UDP" : "TCP"
                    Text("\(transport) · \(codec) · \(pixels) · \(rates) · \(rtt)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("编码 \(pixels) 像素，远端桌面 \(format.logicalWidth)×\(format.logicalHeight) 逻辑点。点击查看连接诊断。")
                } else {
                    Text("等待视频首帧…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 仅展示被控端已报告的状态，旧端未提供启动进度时使用显示器遥测。
private struct WaitingForVideoDiagnosticOverlay: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics
    @State private var showManualRefreshButton = false

    var body: some View {
        if session.waitingForRemoteFrame || session.telemetry?.screenRecordingGranted == false
            || session.telemetry?.videoStartupStatus?.failed == true {
            ZStack {
                if session.telemetry?.screenRecordingGranted == false {
                    permissionRequiredCard
                } else {
                    initializingStreamCard
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MinimalTheme.canvasDark)
            .task {
                showManualRefreshButton = false
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled {
                    showManualRefreshButton = true
                }
            }
        }
    }

    private var permissionRequiredCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "video.slash.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(MinimalTheme.warningAmber)
                    .frame(width: 36, height: 36)
                    .background(MinimalTheme.warningAmber.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("远程主机缺少「屏幕录制」权限")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(session.displayName) 暂时无法采集桌面画面，已暂停自动重试。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.68))
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("1. 在远程 Mac 的系统设置中允许 MacARD 录制屏幕。")
                Text("2. 授权后点击「已授权，刷新」。如果系统提示重新打开应用，请在远程 Mac 上完成。")
                Text("3. 仍未生效时可重置授权。此操作会重启远程 MacARD 并中断连接，需要在远程 Mac 上重新授权。")
            }
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.84))
            .lineSpacing(2)

            HStack(spacing: 8) {
                remotePermissionPill(
                    title: "远程屏幕录制",
                    granted: false
                )
                if let axGranted = session.telemetry?.accessibilityGranted {
                    remotePermissionPill(
                        title: "远程辅助功能",
                        granted: axGranted
                    )
                }
            }

            HStack(spacing: 9) {
                Button {
                    session.resetRemoteStaleTCCAndReauthorize(preferAccessibilityPane: false)
                } label: {
                    Label("重置远程旧缓存并重授权", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    session.openRemotePrivacySettings(pane: "Privacy_ScreenCapture", title: "屏幕录制")
                } label: {
                    Text("仅打开录屏设置")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Spacer()

                Button {
                    session.refreshVideoStream()
                } label: {
                    Label("已授权，刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        }
        .padding(20)
        .frame(maxWidth: 500)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(MinimalTheme.warningAmber.opacity(0.38), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
        .padding(24)
    }

    private var startupMessage: String {
        guard let info = session.telemetry else { return "尚未收到远程显示器信息" }
        if let status = info.videoStartupStatus { return status.message }
        if liveMetrics.videoFormat?.looksLikeWallPreview == true { return "仅收到屏幕墙预览，正在等待远控关键帧" }
        if info.virtualDisplayActive { return "远程主机已报告虚拟显示屏" }
        if info.displays.isEmpty { return "远程主机暂未报告可用显示器" }
        return "远程主机已报告可用显示器"
    }

    private var initializingStreamCard: some View {
        let failed = session.telemetry?.videoStartupStatus?.failed == true
        let needsAttention = failed || liveMetrics.firstFrameTimedOut
        return VStack(spacing: 12) {
            if needsAttention {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(MinimalTheme.warningAmber)
                Text(failed ? "视频启动失败" : "等待首帧超时，已重发视频请求")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                ProgressView()
                    .controlSize(.regular)
                Text("控制通道已连接，正在等待视频首帧")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
            }
            Text(startupMessage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if needsAttention || showManualRefreshButton {
                Button {
                    session.refreshVideoStream()
                } label: {
                    Label("重新启动视频", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.12), lineWidth: 0.8)
        )
    }

    private func remotePermissionPill(title: String, granted: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(granted ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber)
                .frame(width: 6, height: 6)
            Text("\(title)：\(granted ? "已授权" : "未授权")")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.white.opacity(0.08), in: Capsule())
    }
}

/// 当视频画面已正常出流但远程主机缺少「辅助功能」权限时，底部显示可关闭的提示胶囊并提供一键远程打开入口
private struct RemoteAccessibilityHintBanner: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics
    @State private var dismissed = false

    var body: some View {
        if !dismissed,
           liveMetrics.videoFormat != nil,
           session.telemetry?.accessibilityGranted == false {
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(MinimalTheme.warningAmber)
                    Text("远程主机未授予「辅助功能」权限，当前仅可观看画面，无法操控远程键鼠")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                    Button("重置旧缓存并授权") {
                        session.resetRemoteStaleTCCAndReauthorize(preferAccessibilityPane: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button("打开设置") {
                        session.openRemotePrivacySettings(pane: "Privacy_Accessibility", title: "辅助功能")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button {
                        dismissed = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.76), in: Capsule())
                .overlay(Capsule().stroke(MinimalTheme.warningAmber.opacity(0.45), lineWidth: 0.9))
                .padding(.bottom, 18)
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
