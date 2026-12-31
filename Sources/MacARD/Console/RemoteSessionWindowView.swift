import AppKit
import ARDCore
import SwiftUI
import UniformTypeIdentifiers

/// 现代化工具极简风独立高清远控窗口（沉浸式无标题干扰紧凑顶栏）
public struct RemoteSessionWindowView: View {
    @ObservedObject public var session: RemotePeerSession
    @ObservedObject private var settings = AppSettings.shared

    @State private var controlModeEnabled: Bool = true
    @State private var selectedTier: StreamQualityTier = AppSettings.shared.defaultQualityTier
    @State private var selectedDisplayID: UInt32?
    @State private var remoteLogicalSize: CGSize = .zero
    @State private var hasAutoSizedWindow = false
    @State private var hostNSWindow: NSWindow?
    @State private var showingMessagePrompt = false
    @State private var adminMessageText = ""
    @State private var showingFileImporter = false

    public init(session: RemotePeerSession) {
        self.session = session
    }

    public var body: some View {
        ZStack {
            MinimalTheme.canvasDark
                .ignoresSafeArea()

            if session.state.isConnected {
                InteractiveRemoteCanvasRepresentable(
                    session: session,
                    isControlEnabled: controlModeEnabled,
                    onRemoteLogicalSizeChanged: { logicalSize in
                        let aspectChanged = abs(logicalSize.width - remoteLogicalSize.width) > 2
                            || abs(logicalSize.height - remoteLogicalSize.height) > 2
                        remoteLogicalSize = logicalSize
                        if !hasAutoSizedWindow || aspectChanged {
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
            } else {
                connectionOverlay
            }

            floatingStatusToasts
        }
        .background(WindowAccessor { win in
            if hostNSWindow !== win {
                hostNSWindow = win
            }
        })
        .navigationTitle(session.displayName)
        .toolbar {
            remoteMinimalToolbar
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
        .padding(.top, 8)
    }

    private var currentDisplay: RemoteDisplayDescriptor? {
        guard let list = session.telemetry?.displays, !list.isEmpty else { return nil }
        if let id = selectedDisplayID, let found = list.first(where: { $0.displayID == id }) {
            return found
        }
        return list.first(where: \.isMain) ?? list[0]
    }

    // MARK: - Unified Minimal Toolbar

    @ToolbarContentBuilder
    private var remoteMinimalToolbar: some ToolbarContent {
        // 中央极简遥测胶囊
        ToolbarItem(placement: .principal) {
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
                        ? (selectedTier.usesChroma444 ? "HEVC 4:4:4" : "HEVC")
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
            .padding(.horizontal, 11)
            .padding(.vertical, 4)
            .background(MinimalTheme.cardFill, in: Capsule())
            .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
        }

        // 观察 / 控制切换
        ToolbarItem(placement: .primaryAction) {
            Picker("模式", selection: $controlModeEnabled) {
                Image(systemName: "eye").tag(false)
                Image(systemName: "cursorarrow").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 68)
            .help(controlModeEnabled ? "当前：键鼠控制模式 (⌃⌥⌘Esc 释放)" : "当前：仅观察模式")
        }

        // HiDPI / 分辨率与虚拟显示屏管理
        ToolbarItem(placement: .primaryAction) {
            Menu {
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

                Button {
                    fitWindowToRemoteAspectRatio(remoteLogicalSize)
                } label: {
                    Label("窗口贴合画面比例", systemImage: "aspectratio")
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
                        ForEach(disp.availableModes.prefix(18)) { mode in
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
            } label: {
                Image(systemName: "display")
            }
            .help("HiDPI 分辨率切换与默认分辨率绑定")
        }

        // 5M 带宽与 HEVC 4:4:4 原画画质菜单
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Section("HEVC 4:4:4 全色度画质档位") {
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

                Toggle("弱网按窗口缩小像素 (关闭以保持 Retina 原生锐利文字)", isOn: Binding(
                    get: { settings.adaptiveResolutionEnabled },
                    set: { session.setAdaptiveViewportEnabled($0) }
                ))

                Toggle("HEVC (H.265) 硬编省流", isOn: Binding(
                    get: { settings.preferHEVC },
                    set: { val in
                        settings.preferHEVC = val
                        session.setRemoteWindowActive(true, tier: selectedTier, displayID: selectedDisplayID)
                    }
                ))

                Button("请求关键帧刷新") {
                    session.requestKeyFrame()
                }
            } label: {
                Image(systemName: "speedometer")
            }
            .help("5M 窄带宽画质控制")
        }

        // 剪贴板、文件与 ARD 管控合一菜单
        ToolbarItem(placement: .primaryAction) {
            Menu {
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

                Divider()

                Section("快捷键") {
                    Button("Spotlight (⌘Space)") { sendRemoteShortcut(keyCode: 49, modifiers: .maskCommand) }
                    Button("调度中心 (⌃↑)") { sendRemoteShortcut(keyCode: 126, modifiers: .maskControl) }
                    Button("切换应用 (⌘Tab)") { sendRemoteShortcut(keyCode: 48, modifiers: .maskCommand) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .help("剪贴板、文件传输与 ARD 远程管控")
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
        guard remoteSize.width > 100, remoteSize.height > 100 else { return }
        guard let window = hostNSWindow else { return }
        let screenFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let aspect = remoteSize.width / remoteSize.height
        let maxW = screenFrame.width * 0.84
        let maxH = screenFrame.height * 0.82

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

private struct WindowAccessor: NSViewRepresentable {
    let onWindowResolved: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onWindowResolved(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onWindowResolved(nsView.window)
        }
    }
}
