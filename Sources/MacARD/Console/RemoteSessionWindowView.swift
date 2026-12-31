import AppKit
import ARDCore
import SwiftUI
import UniformTypeIdentifiers

/// 窗口与全屏共用会话操作，显示和传输偏好统一在设备配置中管理。
public struct RemoteSessionWindowView: View {
    @ObservedObject public var session: RemotePeerSession

    @State private var controlModeEnabled: Bool
    @State private var showingDeviceConfiguration = false
    @State private var remoteLogicalSize: CGSize = .zero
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
        _controlModeEnabled = State(initialValue: !session.isLocalMachine)
    }

    private var scalingMode: CanvasScalingMode {
        session.devicePreferences.scalingMode ?? (isFullScreen ? .fillScreen : .aspectFit)
    }

    private var fullScreenHUDVisible: Bool {
        // 断线后画布无法响应顶部悬停，保留配置与退出全屏入口。
        isFullScreen && (showFullScreenHUD || !session.state.isConnected)
    }

    public var body: some View {
        ZStack(alignment: .top) {
            MinimalTheme.canvasDark
                .ignoresSafeArea(.all)

            if session.state.isConnected {
                InteractiveRemoteCanvasRepresentable(
                    session: session,
                    isControlEnabled: controlModeEnabled && !showingDeviceConfiguration,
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

            if fullScreenHUDVisible {
                fullScreenFloatingHUD
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(20)
            }

            floatingStatusToasts
                .padding(.top, fullScreenHUDVisible ? 54 : 10)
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
            if !session.state.isConnected {
                session.connect()
            }
            session.setRemoteWindowActive(true)
        }
        .onDisappear {
            if let win = hostNSWindow {
                win.toolbar?.isVisible = true
            }
            session.setRemoteWindowActive(false)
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
            window?.toolbar?.isVisible = false
            window?.titleVisibility = .hidden
            window?.titlebarAppearsTransparent = true
            withAnimation(.easeOut(duration: 0.18)) {
                showFullScreenHUD = true
            }
            scheduleHideFullScreenHUD(delay: 1.8)
        } else {
            showFullScreenHUD = false
            isHoveringHUD = false
            window?.toolbar?.isVisible = true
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

            sessionControls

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
                if let format = session.videoFormat {
                    let codec = format.codec == .hevc ? "HEVC" : "H.264"
                    let pixels = "\(format.encodedWidth)×\(format.encodedHeight)"
                    let logical = "\(format.logicalWidth)×\(format.logicalHeight)"
                    let hiDPI = session.currentDisplay?.isHiDPI == true ? " HiDPI" : ""
                    let rtt = session.pingRTTMs > 0 ? "\(session.pingRTTMs) ms" : "— ms"
                    let rates = String(format: "%.2f Mbps · %.0f fps", session.videoRates.mbps, session.videoRates.fps)
                    let transport = session.videoUsesUDP ? "UDP" : "TCP"
                    Text("\(transport) · \(codec) · \(pixels) · \(rates) · \(rtt)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("视频使用 \(transport)，控制指令使用 TCP。\n视频编码 \(pixels) 像素，远程桌面 \(logical) 逻辑点\(hiDPI)\n显示近期实收视频码率、接收帧率和往返延迟。静止时码率和帧率可降至零。")
                } else {
                    Text("等待视频…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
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

        ToolbarItemGroup(placement: .primaryAction) {
            sessionControls
        }
    }

    @ViewBuilder
    private var sessionControls: some View {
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
            showingDeviceConfiguration = true
        } label: {
            Label("设备配置", systemImage: "gearshape")
                .labelStyle(.iconOnly)
        }
        .help("设备配置")

        Menu {
            sessionActions
        } label: {
            Label("更多操作", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26)
        .help("更多操作")
        .disabled(!session.state.isConnected)
    }

    @ViewBuilder
    private var sessionActions: some View {
        if !isFullScreen {
            Button {
                fitWindowToRemoteAspectRatio(remoteLogicalSize)
            } label: {
                Label("本地窗口贴合画面比例", systemImage: "aspectratio")
            }
            .disabled(remoteLogicalSize == .zero)
        }

        Button {
            session.requestKeyFrame()
        } label: {
            Label("请求关键帧刷新", systemImage: "arrow.clockwise")
        }

        Menu {
            Button("切换到左侧桌面 (⌃←)") { switchRemoteDesktopSpace(directionLeft: true) }
            Button("切换到右侧桌面 (⌃→)") { switchRemoteDesktopSpace(directionLeft: false) }
            Divider()
            Button("调度中心 (⌃↑)") { sendRemoteArrowWithControl(keyCode: 126) }
            Button("聚焦搜索 (⌘Space)") { sendRemoteShortcut(keyCode: 49, modifiers: .maskCommand) }
            Button("切换应用 (⌘Tab)") { sendRemoteShortcut(keyCode: 48, modifiers: .maskCommand) }
        } label: {
            Label("桌面与快捷键", systemImage: "keyboard")
        }

        Divider()

        Button {
            showingFileImporter = true
        } label: {
            Label("发送文件到 Downloads…", systemImage: "arrow.up.doc")
        }
        Button {
            session.pushClipboardNow()
        } label: {
            Label("推送本地剪贴板", systemImage: "clipboard")
        }
        .disabled(!session.isClipboardSyncEnabled)

        Button {
            showingMessagePrompt = true
        } label: {
            Label("发送弹窗消息…", systemImage: "message")
        }

        Divider()

        Menu {
            let curtainOn = session.telemetry?.curtainModeActive == true
            Button(curtainOn ? "解除窗帘遮罩" : "开启窗帘遮罩") {
                session.sendAdminAction(curtainOn ? .disableCurtain : .enableCurtain)
            }
            Button("唤醒远程显示器") { session.sendAdminAction(.wakeDisplay) }
            Button("黑屏远控（遮蔽物理屏并切换到虚拟屏）") { session.sendAdminAction(.sleepDisplay) }
            Divider()
            Button("锁定远程屏幕 (⌃⌘Q)") { session.sendAdminAction(.lockScreen) }
        } label: {
            Label("系统操作", systemImage: "desktopcomputer")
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
