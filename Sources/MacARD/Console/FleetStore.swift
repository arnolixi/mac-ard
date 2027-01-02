import ARDCore
import Combine
import CoreGraphics
import Foundation
import Network

private extension SystemTelemetry {
    var blocksVideoRecovery: Bool {
        !screenRecordingGranted || videoStartupStatus?.failed == true
    }
}

/// 高频实时视频流指标（1Hz 刷新）：独立于 RemotePeerSession 订阅，避免每秒触发远控窗口 Toolbar 与弹出菜单重建关闭
public final class VideoLiveMetrics: ObservableObject, @unchecked Sendable {
    @Published public fileprivate(set) var videoRates: VideoReceptionStats.Rates = .zero
    @Published public fileprivate(set) var videoUsesUDP: Bool = false
    @Published public fileprivate(set) var inputFeedback: InputFeedbackTracker.Summary?
    @Published public fileprivate(set) var videoReceiverDiagnostics: VideoReceiverDiagnostics?
    @Published public fileprivate(set) var videoFormat: VideoReceptionStats.Format?
    @Published public fileprivate(set) var firstFrameTimedOut = false
    @Published public fileprivate(set) var pingRTTMs: Int = 0

    public init() {}
}

/// 单台远程 Mac 会话模型
public final class RemotePeerSession: ObservableObject, Identifiable, @unchecked Sendable {
    public enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case authenticating
        case connected
        case failed(String)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    public let id: String
    @Published public var displayName: String
    @Published public var subtitle: String
    @Published public var isBonjourDiscovered: Bool
    @Published public var manualHostPort: (String, UInt16)?

    @Published public private(set) var state: ConnectionState = .disconnected
    @Published public private(set) var telemetry: SystemTelemetry?
    public let liveMetrics = VideoLiveMetrics()
    public var videoRates: VideoReceptionStats.Rates { liveMetrics.videoRates }
    public var videoUsesUDP: Bool { liveMetrics.videoUsesUDP }
    public var videoFormat: VideoReceptionStats.Format? { liveMetrics.videoFormat }
    var waitingForRemoteFrame: Bool {
        videoFormat == nil || (remoteWindowSubscribed && !usesAdaptiveViewport && videoFormat?.looksLikeWallPreview == true)
    }
    public var pingRTTMs: Int { liveMetrics.pingRTTMs }
    @Published public private(set) var statusBannerMessage: String?
    @Published public private(set) var fileTransferProgress: Double?

    @Published public var passcodeInput: String {
        didSet { savePasscodeToDefaults() }
    }

    /// 该远程主机专属的连接默认分辨率（nil 表示跟随全局默认设置）
    @Published public var preferredResolution: PreferredResolutionSpec? {
        didSet {
            AppSettings.shared.setPreferredResolution(preferredResolution, for: id)
            hasAppliedPreferredResolution = false
            if remoteWindowSubscribed {
                applyPreferredResolutionIfNeeded()
            }
        }
    }

    @Published public var devicePreferences: DevicePreferences {
        didSet {
            guard devicePreferences != oldValue else { return }
            AppSettings.shared.setDevicePreferences(devicePreferences, for: id)
            refreshDevicePreferences()
        }
    }
    @Published public private(set) var videoSettings: DevicePreferences.VideoSettings
    @Published public private(set) var selectedDisplayID: UInt32?
    @Published public private(set) var isClipboardSyncEnabled = false
    @Published public private(set) var inputTargetReady = true
    @Published public private(set) var presentationReady = false
    @Published public private(set) var inputBusy = false
    public var supportsExtendedInput: Bool { telemetry?.supportsExtendedInput == true }

    /// 只接受主画布的渲染状态，网络收到关键帧本身不能作为可以点击的依据。
    func setPresentationReady(_ ready: Bool) {
        let next = ready && state.isConnected && remoteWindowSubscribed
        guard presentationReady != next else { return }
        presentationReady = next
        if !next { cancelPendingPaste() }
    }

    func noteFrameSubmitted(timestampUs: UInt64, at instant: DispatchTime) {
        ioQueue.async { [weak self] in
            guard let self, self.authenticated, self.extendedInputAvailable, self.videoSubscriptionOnQueue != nil else { return }
            self.feedback.submitted(timestampUs: timestampUs, at: instant)
        }
    }
    private var globalSettingsObserver: AnyCancellable?

    public var automaticDisplay: RemoteDisplayDescriptor? {
        guard let info = telemetry else { return nil }
        let displays = info.displays
        return displays.first { $0.displayID == info.virtualDisplayID }
            ?? displays.first(where: \.isMain) ?? displays.first
    }

    public var currentDisplay: RemoteDisplayDescriptor? {
        telemetry?.displays.first { $0.displayID == selectedDisplayID } ?? automaticDisplay
    }

    public let videoFeed = VideoFrameBroadcaster()

    private var endpoint: NWEndpoint
    private let ioQueue = DispatchQueue(label: "com.macard.client.peer", qos: .userInteractive)
    private var connection: NWConnection?
    // 用户关窗后可以在同一个主线程周期内重新打开。旧连接已排到主线程的回调也必须失效。
    private(set) var connectionGeneration: UInt64 = 0
    private var generationOnQueue: UInt64 = 0
    private let decoder = WireFrameDecoder()
    private var pingTimer: DispatchSourceTimer?
    private var videoStats = VideoReceptionStats()
    private var udpReceiver: UDPVideoReceiver?
    private var previousDiagnostics: VideoReceiverDiagnostics?
    private var shellCancellationAvailable = false
    private var extendedInputAvailable = false
    private var feedback = InputFeedbackTracker()
    private var videoChallenge: String?
    private var authenticated = false
    private var videoSubscriptionOnQueue: UInt64?
    private var requiresRemoteFrameOnQueue = false
    private var recordingDeniedOnQueue = false
    private var receivedVideoOnQueue = false
    private var videoRecoveryBlockedOnQueue = false
    private var receivingUDP = false
    private var clipboardSubId: UUID?

    // 订阅状态合并：屏幕墙预览 vs 独立高清远控窗
    private var remoteWindows: Set<UUID> = []
    private var wallPreviewSubscribed = false
    @Published public private(set) var remoteWindowSubscribed = false
    private var videoSubscription: UInt64 = 0
    private var hasAppliedPreferredResolution = false
    private var userInitiatedDisconnect = false
    private var hasAuthenticatedOnce = false
    private var autoReconnectAttempts = 0
    private var autoReconnectWorkItem: DispatchWorkItem?
    private var remoteWindowViewportPixels: CGSize = .zero
    private var viewportDebounceWorkItem: DispatchWorkItem?
    private var firstFrameRecoveryTask: Task<Void, Never>?
    private var previewRecoveryWorkItem: DispatchWorkItem?
    private var previewUpgradeRetries = 0

    private var usesAdaptiveViewport: Bool {
        videoSettings.adaptiveResolution
    }

    private var pendingShellCallbacks: [UUID: (ShellCommandResponse) -> Void] = [:]
    private var uploads: [UUID: FileUpload] = [:]
    private var usesTransferProtocol = false
    private var clipboardEnabledOnQueue = false
    private lazy var clipboard = ClipboardTransfer(queue: ioQueue) { [weak self] envelope in
        self?.sendControlOnQueue(envelope)
    }
    private var pasteID: UUID?
    private var heldInput: [(InputPacket, ClipboardSyncMessage?)] = []

    public init(
        id: String,
        displayName: String,
        subtitle: String,
        endpoint: NWEndpoint,
        isBonjourDiscovered: Bool,
        manualHostPort: (String, UInt16)? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.endpoint = endpoint
        self.isBonjourDiscovered = isBonjourDiscovered
        self.manualHostPort = manualHostPort

        let savedKey = "macard.passcode.\(id)"
        self.passcodeInput = UserDefaults.standard.string(forKey: savedKey) ?? ""
        let settings = AppSettings.shared
        self.preferredResolution = settings.preferredResolution(for: id)
        let preferences = settings.devicePreferences(for: id)
        self.devicePreferences = preferences
        self.videoSettings = settings.videoSettings(for: preferences)
        self.isClipboardSyncEnabled = preferences.allowsClipboard(globalEnabled: settings.clipboardSyncEnabled)
        self.globalSettingsObserver = settings.$defaultQualityTier
            .combineLatest(settings.$preferHEVC, settings.$adaptiveResolutionEnabled, settings.$clipboardSyncEnabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDevicePreferences() }

        self.videoFeed.onNeedsKeyFrame = { [weak self] in
            self?.requestKeyFrame()
        }
    }

    public private(set) var connectionAlias = ""
    private var originalDisplayName: String?

    fileprivate func setConnectionAlias(_ alias: String) {
        originalDisplayName = originalDisplayName ?? displayName
        connectionAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        displayName = connectionAlias.isEmpty ? (originalDisplayName ?? displayName) : connectionAlias
    }

    fileprivate func matchesManualEndpoint(_ candidate: NWEndpoint) -> Bool {
        manualHostPort != nil && endpoint == candidate
    }

    public func updateEndpoint(_ newEndpoint: NWEndpoint, name: String, sub: String) {
        self.endpoint = newEndpoint
        self.originalDisplayName = name
        self.displayName = connectionAlias.isEmpty ? name : connectionAlias
        self.subtitle = sub
    }

    // MARK: - Connection Lifecycle

    // 同一设备可以有多个窗口。重复挂载和迟到的关闭通知不能影响其他窗口。
    func openRemoteWindow(_ id: UUID) {
        guard remoteWindows.insert(id).inserted else { return }
        if remoteWindows.count == 1 { setRemoteWindowActive(true) }
        if !state.isConnected { connect() }
    }

    func closeRemoteWindow(_ id: UUID) {
        guard remoteWindows.remove(id) != nil, remoteWindows.isEmpty else { return }
        // 不经 setRemoteWindowActive(false)，避免关窗时先切回屏幕墙并触发一次显示器切换。
        remoteWindowSubscribed = false
        remoteWindowViewportPixels = .zero
        disconnect()
    }

    public func connect(passcodeOverride: String? = nil) {
        if let override = passcodeOverride, !override.isEmpty {
            passcodeInput = override
        }

        guard !passcodeInput.trimmingCharacters(in: .whitespaces).isEmpty else {
            state = .failed("请输入访问配对码")
            return
        }

        if state == .connecting || state == .authenticating || state == .connected {
            return
        }

        userInitiatedDisconnect = false
        autoReconnectWorkItem?.cancel()
        autoReconnectWorkItem = nil
        connectionGeneration &+= 1
        let generation = connectionGeneration
        state = .connecting
        resetVideoSubscription()
        let ep = endpoint
        let pin = passcodeInput.trimmingCharacters(in: .whitespaces)

        ioQueue.async { [weak self] in
            self?.startConnectionOnQueue(endpoint: ep, passcode: pin, generation: generation)
        }
    }

    public func disconnect() {
        userInitiatedDisconnect = true
        connectionGeneration &+= 1
        videoSubscription &+= 1
        autoReconnectWorkItem?.cancel()
        autoReconnectWorkItem = nil
        autoReconnectAttempts = 0
        hasAuthenticatedOnce = false
        selectedDisplayID = nil
        state = .disconnected
        clearConnectionState()
        ioQueue.async { [self] in
            releaseInputOnQueue()
            videoSubscriptionOnQueue = nil
            teardownOnQueue(newState: nil)
        }
    }

    private func clearConnectionState() {
        telemetry = nil
        statusBannerMessage = nil
        fileTransferProgress = nil
        inputTargetReady = false
        remoteCopyChangeCount = nil
        updateClipboardBinding(remoteWindowActive: false)
        clearVideoMetrics()
        liveMetrics.pingRTTMs = 0
        viewportDebounceWorkItem?.cancel()
        viewportDebounceWorkItem = nil
        monitorPreviewUpgrade(reset: true)
    }

    // MARK: - Adaptive Stream Subscription (Wall vs Remote Window)

    public func setWallPreviewSubscribed(_ subscribed: Bool) {
        guard subscribed != wallPreviewSubscribed else { return }
        wallPreviewSubscribed = subscribed
        if !remoteWindowSubscribed {
            resetVideoSubscription()
            syncStreamConfig()
        }
    }

    public func setRemoteWindowActive(_ active: Bool) {
        if active != remoteWindowSubscribed {
            remoteWindowSubscribed = active
            resetVideoSubscription()
            if active { hasAppliedPreferredResolution = false }
        }
        viewportDebounceWorkItem?.cancel()
        updateClipboardBinding(remoteWindowActive: active)
        syncStreamConfig(forceKeyFrame: active)
        monitorFirstFrame()
        monitorPreviewUpgrade(reset: true)
        if active { applyPreferredResolutionIfNeeded() }
    }

    /// 同一条 TCP 连接可以多次从待机或屏幕墙切入远控。首帧与缓存属于当前订阅。
    private func resetVideoSubscription() {
        videoSubscription &+= 1
        let subscription = remoteWindowSubscribed || wallPreviewSubscribed ? videoSubscription : nil
        let requiresRemote = remoteWindowSubscribed && !usesAdaptiveViewport
        clearVideoMetrics()
        // 在新订阅发包前重置接收门控和格式去重，确保同尺寸的新 IDR 也会发布。
        ioQueue.async { [weak self] in
            guard let self else { return }
            if subscription == nil {
                self.udpReceiver?.stop()
                self.previousDiagnostics = nil
                self.udpReceiver = nil
            }
            self.videoSubscriptionOnQueue = subscription
            self.requiresRemoteFrameOnQueue = requiresRemote
            self.resetVideoReceptionOnQueue()
        }
    }

    private func clearVideoMetrics() {
        presentationReady = false
        inputBusy = false
        liveMetrics.inputFeedback = nil
        cancelFirstFrameRecovery()
        liveMetrics.videoFormat = nil
        liveMetrics.videoRates = .zero
        liveMetrics.videoUsesUDP = false
        liveMetrics.videoReceiverDiagnostics = nil
    }

    private func resetVideoReceptionOnQueue() {
        feedback.reset()
        receivedVideoOnQueue = false
        receivingUDP = false
        videoStats = VideoReceptionStats()
        videoFeed.clearCache()
    }

    private func updateRecoveryOnQueue(_ info: SystemTelemetry?) {
        videoRecoveryBlockedOnQueue = info?.blocksVideoRecovery == true
        let denied = info?.screenRecordingGranted == false
        if denied && !recordingDeniedOnQueue { resetVideoReceptionOnQueue() }
        recordingDeniedOnQueue = denied
    }

    public func selectDisplay(_ displayID: UInt32?) {
        guard selectedDisplayID != displayID else { return }
        selectedDisplayID = displayID
        resetVideoSubscription()
        monitorFirstFrame()
        hasAppliedPreferredResolution = false
        syncStreamConfig(forceKeyFrame: true)
        applyPreferredResolutionIfNeeded()
    }

    private func updateDisplays(_ info: SystemTelemetry) {
        let prevVirtualID = telemetry?.virtualDisplayID
        let clipboardChanged = telemetry?.clipboardSyncEnabled != info.clipboardSyncEnabled
        if !info.screenRecordingGranted && telemetry?.screenRecordingGranted != false {
            clearVideoMetrics()
        }
        telemetry = info
        if clipboardChanged { updateClipboardBinding(remoteWindowActive: remoteWindowSubscribed) }
        monitorFirstFrame()
        monitorPreviewUpgrade()
        // 当远程主机刚挂载出新的虚拟显示屏时，重置默认分辨率应用标记以便按需应用在虚拟屏上
        if info.virtualDisplayID != nil && info.virtualDisplayID != prevVirtualID {
            hasAppliedPreferredResolution = false
        }
        // 物理屏断开或虚拟屏被移除时，清除失效的显示器 ID，同时修正输入目标。
        if let selectedDisplayID, !info.displays.contains(where: { $0.displayID == selectedDisplayID }) {
            selectDisplay(nil)
        }
    }

    private func refreshDevicePreferences() {
        let settings = AppSettings.shared
        let newVideo = settings.videoSettings(for: devicePreferences)
        let clipboardEnabled = devicePreferences.allowsClipboard(globalEnabled: settings.clipboardSyncEnabled)
        if isClipboardSyncEnabled != clipboardEnabled {
            isClipboardSyncEnabled = clipboardEnabled
            updateClipboardBinding(remoteWindowActive: remoteWindowSubscribed)
            if state.isConnected && remoteWindowSubscribed {
                sendControl(.clipboardPreference(enabled: clipboardEnabled))
            }
        }
        guard newVideo != videoSettings else { return }
        let codecChanged = newVideo.preferHEVC != videoSettings.preferHEVC
        let viewportModeChanged = newVideo.adaptiveResolution != videoSettings.adaptiveResolution
        videoSettings = newVideo
        guard remoteWindowSubscribed || (wallPreviewSubscribed && codecChanged) else { return }
        viewportDebounceWorkItem?.cancel()
        if remoteWindowSubscribed && viewportModeChanged {
            resetVideoSubscription()
            monitorFirstFrame()
        }
        syncStreamConfig(forceKeyFrame: true)
        monitorPreviewUpgrade(reset: true)
    }

    /// 计算该主机实际生效的默认连接分辨率（单机绑定优先；若未单独指定则回退至全局默认）
    public var effectivePreferredResolution: PreferredResolutionSpec? {
        preferredResolution ?? AppSettings.shared.globalDefaultResolution
    }

    /// 打开远控窗口建立会话后，自动将远程显示器切换至用户设定的默认分辨率/HiDPI 档位（同一次会话仅自动触发一次，不干扰用户后续临时手动调整）
    public func applyPreferredResolutionIfNeeded() {
        guard remoteWindowSubscribed, state.isConnected, !hasAppliedPreferredResolution else { return }
        guard let targetDisp = currentDisplay else { return }
        guard let spec = effectivePreferredResolution else {
            hasAppliedPreferredResolution = true
            return
        }

        hasAppliedPreferredResolution = true
        guard let bestMode = spec.bestMatch(in: targetDisp.availableModes) else {
            showBanner("远程显示器不支持预设的默认分辨率 \(spec.displayName)")
            return
        }

        // 若远程显示器已处于该目标模式，静默完成不闪屏
        if bestMode.isCurrent {
            return
        }

        switchDisplayHiDPIMode(displayID: targetDisp.displayID, modeID: bestMode.modeID)
    }

    public func updateRemoteViewportPixels(_ pixelSize: CGSize) {
        let dx = abs(pixelSize.width - remoteWindowViewportPixels.width)
        let dy = abs(pixelSize.height - remoteWindowViewportPixels.height)
        // 仅在窗口拉伸变化超过 48 像素时防抖更新远程编码分辨率，避免频繁重建编码器
        guard dx >= 48 || dy >= 48 else { return }
        remoteWindowViewportPixels = pixelSize
        guard usesAdaptiveViewport else { return }

        viewportDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.remoteWindowSubscribed, self.usesAdaptiveViewport else { return }
            self.syncStreamConfig(forceKeyFrame: false)
        }
        viewportDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    public func requestKeyFrame() {
        sendControl(.requestKeyFrame)
    }

    /// 手动刷新要求新的采集会话。自动修复参考链仍只请求关键帧。
    public func refreshVideoStream() {
        guard state.isConnected, remoteWindowSubscribed else { return }
        resetVideoSubscription()
        syncStreamConfig(forceKeyFrame: true, restartVideo: true)
        monitorFirstFrame()
    }

    /// 通过已鉴权的控制通道唤醒远程物理屏并直接在远程主机打开对应的「隐私与安全性」授权面板
    public func openRemotePrivacySettings(pane: String, title: String) {
        guard state.isConnected else { return }
        let safePane = pane.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        guard !safePane.isEmpty else { return }
        let cmd = "/usr/bin/caffeinate -u -t 2 >/dev/null 2>&1 || true; /usr/bin/open \"x-apple.systempreferences:com.apple.preference.security?\(safePane)\""
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self else { return }
            let res = await self.executeShellCommand(cmd, timeout: 10)
            await MainActor.run {
                guard self.connectionGeneration == generation else { return }
                if res.exitCode == 0 {
                    self.showBanner("已在远程主机打开「\(title)」系统设置，请在远程屏幕完成授权")
                } else {
                    self.showBanner("无法打开远程设置: \(res.stderr.isEmpty ? "exit \(res.exitCode)" : res.stderr)")
                }
            }
        }
    }

    /// 由被控端自行停止采集、恢复显示器后再重启。旧端仍可打开原生授权面板。
    public func resetRemoteStaleTCCAndReauthorize(preferAccessibilityPane: Bool = false) {
        guard state.isConnected else { return }
        guard telemetry?.supportsOrderlyRestart == true else {
            let name = preferAccessibilityPane ? "Accessibility" : "ScreenCapture"
            openRemotePrivacySettings(pane: "Privacy_" + name, title: "隐私与安全性")
            showBanner("旧版被控端请在本机菜单重新授权，避免强制退出后显示器未恢复")
            return
        }
        sendControl(.requestReauthorization)
    }

    // MARK: - Remote Actions (Input, HiDPI, Shell, Admin, File Transfer)

    public func sendInput(_ packet: InputPacket) {
        guard state.isConnected else { return }
        if !presentationReady || inputBusy || !inputTargetReady || waitingForRemoteFrame {
            // 允许已发出的事件配对释放，其余输入在恢复前不排队、不延后重放。
            switch packet.kind {
            case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp: break
            case .flagsChanged where packet.modifiers == 0: break
            default: return
            }
        }
        let command = packet.kind == .keyDown && CGEventFlags(rawValue: packet.modifiers).contains(.maskCommand)
        var snapshot: ClipboardSyncMessage?
        if command && remoteWindowSubscribed && clipboardAvailable {
            if packet.keyCode == 8 || packet.keyCode == 7 {
                // 远端刚执行了复制或剪切。回传尚未到达时，不能用本地旧内容覆盖远端。
                remoteCopyChangeCount = ClipboardSyncEngine.shared.changeCount
            } else if packet.keyCode == 9 && remoteCopyChangeCount != ClipboardSyncEngine.shared.changeCount {
                guard let message = ClipboardSyncEngine.shared.currentMessage() else {
                    showBanner("剪贴板为空、格式不支持或超过 1.5 MB，已取消粘贴")
                    return
                }
                snapshot = message
            }
        }
        ioQueue.async { [weak self, snapshot] in self?.enqueueInput(packet, clipboard: snapshot) }
    }

    private var remoteCopyChangeCount: Int?

    private func enqueueInput(_ packet: InputPacket, clipboard message: ClipboardSyncMessage?) {
        guard authenticated else { return }
        if pasteID != nil {
            if packet.kind == .mouseMove && heldInput.last?.0.kind == .mouseMove { heldInput.removeLast() }
            guard heldInput.count < 128, message == nil || !heldInput.contains(where: { $0.1 != nil }) else {
                releaseInputOnQueue()
                publishForConnection { self.showBanner("粘贴等待期间输入过多，已取消待处理操作") }
                return
            }
            heldInput.append((packet, message))
            return
        }
        guard let message else { sendInputOnQueue(packet); return }
        guard clipboardEnabledOnQueue else { return }
        guard usesTransferProtocol else {
            sendControlOnQueue(.clipboardSync(message))
            publishForConnection { self.showBanner("旧版被控端无法确认剪贴板写入，已取消粘贴。请更新被控端") }
            return
        }
        let id = UUID()
        pasteID = id
        clipboard.send(message) { [weak self] ok in self?.finishPaste(id, packet: packet, applied: ok) }
        ioQueue.asyncAfter(deadline: .now() + 12) { [weak self] in
            self?.finishPaste(id, packet: packet, applied: false)
        }
    }

    private func finishPaste(_ id: UUID, packet: InputPacket, applied: Bool) {
        guard pasteID == id else { return }
        let queued = heldInput
        discardPendingPaste()
        if applied {
            sendInputOnQueue(packet)
        } else {
            publishForConnection { self.showBanner("未确认远端剪贴板写入，已取消粘贴") }
        }
        for (input, message) in queued { enqueueInput(input, clipboard: message) }
    }

    private func sendInputOnQueue(_ packet: InputPacket) {
        var outgoing = packet
        if extendedInputAvailable {
            switch packet.kind {
            case .mouseMove, .leftMouseDrag, .rightMouseDrag, .otherMouseDrag,
                 .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown:
                outgoing.feedbackID = feedback.begin(at: .now())
            default: break
            }
        } else if packet.kind == .otherMouseDrag || packet.buttonNumber > 2 {
            // 旧版将任意 otherMouseDown 解释成中键，不可把侧键当中键发送。
            return
        }
        let frame = WireFrame(channel: .input, payload: outgoing.serialize()).encode()
        connection?.send(content: frame, completion: .contentProcessed { _ in })
    }

    public func cancelPendingPaste() {
        ioQueue.async { [weak self] in self?.releaseInputOnQueue() }
    }

    private func releaseInputOnQueue() {
        discardPendingPaste()
        if authenticated && usesTransferProtocol { sendControlOnQueue(.releaseInput) }
    }

    private func discardPendingPaste() {
        pasteID = nil
        heldInput.removeAll()
    }

    public func switchDisplayHiDPIMode(displayID: UInt32, modeID: Int32) {
        sendControl(.setDisplayMode(SetDisplayModeRequest(displayID: displayID, modeID: modeID)))
    }

    /// 一键在远程 4K 显示器上匹配并切换到 2K HiDPI (2560x1440 / 2560x1600) 模式
    public func switchToRecommended2KHiDPI(displayID: UInt32?) {
        guard let displays = telemetry?.displays, !displays.isEmpty else { return }
        let targetDisp = displays.first(where: { $0.displayID == displayID }) ?? displays[0]
        if let best2K = targetDisp.availableModes.first(where: { $0.isHiDPI && $0.width == 2560 })
            ?? targetDisp.availableModes.first(where: { $0.isHiDPI && ($0.width >= 1920 && $0.width <= 3008) }) {
            switchDisplayHiDPIMode(displayID: targetDisp.displayID, modeID: best2K.modeID)
        } else {
            showBanner("当前远程显示器未报告可用的 2K HiDPI 缩放档位")
        }
    }

    public func sendAdminAction(_ kind: AdminActionKind, message: String? = nil) {
        if kind == .enableVirtualDisplayMain || kind == .disableVirtualDisplay || kind == .sleepDisplay || kind == .wakeDisplay {
            selectedDisplayID = nil
        }
        sendControl(.adminAction(AdminActionRequest(action: kind, message: message)))
    }

    // MARK: - Native Remote Desktop System Actions (Screen Sharing Parity)

    public func triggerMissionControl() {
        sendAdminAction(.missionControl)
    }

    public func triggerAppLauncher() {
        sendAdminAction(.openAppLauncher)
    }

    public func triggerShowDesktop() {
        sendAdminAction(.showDesktop)
    }

    public func triggerApplicationWindows() {
        sendAdminAction(.applicationWindows)
    }

    public func triggerSwitchSpace(left: Bool) {
        let keyCode: UInt16 = left ? 123 : 124
        let generation = connectionGeneration
        let arrowFlags: UInt64 = 0x40000 | 0x200000 | 0x800000 // maskControl | maskNumericPad | maskSecondaryFn
        sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: 0x40000))
        sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: arrowFlags))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            guard self?.connectionGeneration == generation else { return }
            self?.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: arrowFlags))
            self?.sendInput(InputPacket(kind: .flagsChanged, keyCode: 59, modifiers: 0))
        }
    }

    public func triggerSwitchRemoteApp() {
        triggerCommandShortcut(keyCode: 48)
    }

    public func triggerCycleSameAppWindow() {
        triggerCommandShortcut(keyCode: 50)
    }

    public func triggerRemoteSpotlight() {
        triggerCommandShortcut(keyCode: 49)
    }

    private func triggerCommandShortcut(keyCode: UInt16) {
        let generation = connectionGeneration
        let cmdMask: UInt64 = 0x100000 // maskCommand
        sendInput(InputPacket(kind: .flagsChanged, keyCode: 55, modifiers: cmdMask))
        sendInput(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: cmdMask))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard self?.connectionGeneration == generation else { return }
            self?.sendInput(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: cmdMask))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                guard self?.connectionGeneration == generation else { return }
                self?.sendInput(InputPacket(kind: .flagsChanged, keyCode: 55, modifiers: 0))
            }
        }
    }

    public func executeShellCommand(_ command: String, timeout: Double = 30) async -> ShellCommandResponse {
        let limit = timeout.isFinite ? min(300, max(1, timeout)) : 30
        let req = ShellCommandRequest(command: command, timeoutSeconds: limit)
        let id = req.requestId
        let cancellation = TransferCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.ioQueue.async {
                    guard self.authenticated, let connection = self.connection, !cancellation.isCancelled else {
                        continuation.resume(returning: ShellCommandResponse(requestId: id, exitCode: -1, stdout: "",
                            stderr: cancellation.isCancelled ? "任务已取消" : "连接已关闭", durationMs: 0))
                        return
                    }
                    self.pendingShellCallbacks[id] = { continuation.resume(returning: $0) }
                    self.sendControlOnQueue(.shellRequest(req))
                    // 为最后一次输出排空和网络返回留出余量，旧端没有取消协议也能按时结束等待。
                    let expire = DispatchWorkItem { [weak session = self, weak connection] in
                        guard let session, let connection, session.connection === connection else { return }
                        session.finishPendingCommand(id, timeout: limit + 2)
                    }
                    self.ioQueue.asyncAfter(deadline: .now() + limit + 2, execute: expire)
                }
            }
        } onCancel: {
            cancellation.cancel()
            self.ioQueue.async { self.finishPendingCommand(id, timeout: nil) }
        }
    }

    private func finishPendingCommand(_ id: UUID, timeout: Double?) {
        guard let callback = pendingShellCallbacks.removeValue(forKey: id) else { return }
        if shellCancellationAvailable { sendControlOnQueue(.cancelShell(requestId: id)) }
        callback(ShellCommandResponse(requestId: id, exitCode: timeout == nil ? -1 : 124, stdout: "",
            stderr: timeout == nil ? "已取消等待命令结果" : "等待远程命令结果超时", durationMs: Int((timeout ?? 0) * 1000)))
    }

    /// 限速流式投递文件到远程 ~/Downloads（令牌桶限速约 1.8 Mbps，绝不挤爆 5M 视频带宽）
    @MainActor
    public func sendFileToRemote(fileURL: URL) async -> Result<String, Error> {
        await sendFileToRemote(fileURL: fileURL, forConnection: connectionGeneration)
    }

    // 外置盘或云盘打开文件时可能已关窗重连。文件仍归最初选中它的连接所有。
    func sendFileToRemote(fileURL: URL, forConnection generation: UInt64) async -> Result<String, Error> {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { fileURL.stopAccessingSecurityScopedResource() }
        }

        let attrs: [FileAttributeKey: Any]
        let handle: FileHandle
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            return .failure(error)
        }
        // FileUpload 的读取队列可能仍在等待磁盘。由最后一个持有者释放 FileHandle，避免取消时并发 close。

        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let offer = FileTransferOffer(fileName: fileURL.lastPathComponent, totalBytes: totalBytes)

        let current = await MainActor.run {
            guard self.state.isConnected, self.connectionGeneration == generation else { return false }
            self.fileTransferProgress = 0.01
            return true
        }
        guard current else { return .failure(CancellationError()) }

        let cancellation = TransferCancellation()
        let finalStatus: FileTransferStatus = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.ioQueue.async {
                    let cancelled = cancellation.isCancelled
                    guard !cancelled, self.generationOnQueue == generation, self.authenticated, let connection = self.connection else {
                        continuation.resume(returning: FileTransferStatus(transferId: offer.transferId, finished: true,
                            errorMessage: cancelled ? "文件传输已取消" : "连接已关闭"))
                        return
                    }
                    let upload = FileUpload(queue: self.ioQueue, connection: connection, offer: offer,
                                            handle: handle, supportsReady: self.usesTransferProtocol) { progress in
                        self.publishForConnection { self.fileTransferProgress = progress }
                    } completion: { status in
                        self.uploads.removeValue(forKey: offer.transferId)
                        continuation.resume(returning: status)
                    }
                    self.uploads[offer.transferId] = upload
                    upload.start()
                }
            }
        } onCancel: {
            cancellation.cancel()
            self.ioQueue.async { self.uploads[offer.transferId]?.cancel("文件传输已取消") }
        }

        await MainActor.run {
            guard self.state.isConnected, self.connectionGeneration == generation else { return }
            self.fileTransferProgress = nil
            if let path = finalStatus.savedPath {
                self.showBanner("文件已送达远程: \(path)")
            } else if let err = finalStatus.errorMessage {
                self.showBanner("文件传输失败: \(err)")
            }
        }

        if let path = finalStatus.savedPath {
            return .success(path)
        } else {
            return .failure(NSError(
                domain: "MacARDFileTransfer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: finalStatus.errorMessage ?? "传输中断"]
            ))
        }
    }

    // MARK: - Private Networking

    private var canRecoverVideo: Bool {
        state.isConnected && remoteWindowSubscribed && !userInitiatedDisconnect
            && telemetry?.blocksVideoRecovery != true
    }

    private func cancelFirstFrameRecovery() {
        firstFrameRecoveryTask?.cancel()
        firstFrameRecoveryTask = nil
        if liveMetrics.firstFrameTimedOut { liveMetrics.firstFrameTimedOut = false }
    }

    /// 订阅和鉴权可能以任意顺序发生。主线程只启动一个等待任务，周期遥测不会重置重试次数。
    private func monitorFirstFrame() {
        guard canRecoverVideo, videoFormat == nil else {
            cancelFirstFrameRecovery()
            return
        }
        guard firstFrameRecoveryTask == nil else { return }
        firstFrameRecoveryTask = Task { @MainActor [weak self] in
            // 第 2、5 秒以当前设置补发订阅。第 10 秒提示超时，保留任务标记至状态改变。
            do {
                for delay in [2, 3] {
                    try await Task.sleep(for: .seconds(delay))
                    guard let self, !Task.isCancelled, self.canRecoverVideo, self.videoFormat == nil else { return }
                    self.syncStreamConfig(forceKeyFrame: true, firstFrameOnly: true)
                }
                try await Task.sleep(for: .seconds(5))
            } catch { return }
            guard let self, !Task.isCancelled, self.canRecoverVideo, self.videoFormat == nil else { return }
            self.liveMetrics.firstFrameTimedOut = true
        }
    }

    private var needsPreviewUpgrade: Bool {
        canRecoverVideo && !usesAdaptiveViewport
            && videoSettings.tier.maxLongEdgePixels > StreamQualityTier.wallPreview.maxLongEdgePixels
            && videoFormat?.looksLikeWallPreview == true
    }

    /// 若收到过预览小帧且仍未升档，持续按 1.5s 间隔自动重发升档请求（最多 5 次）覆盖远程多屏切换耗时。
    private func monitorPreviewUpgrade(reset: Bool = false) {
        if reset || !needsPreviewUpgrade {
            previewRecoveryWorkItem?.cancel()
            previewRecoveryWorkItem = nil
            if reset { previewUpgradeRetries = 0 }
        }
        guard needsPreviewUpgrade, previewRecoveryWorkItem == nil else { return }

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.needsPreviewUpgrade else { return }
            if self.previewUpgradeRetries >= 5 {
                self.showBanner("视频仍为预览分辨率，请点击刷新或检查被控端版本")
                return
            }
            self.previewUpgradeRetries += 1
            self.syncStreamConfig(forceKeyFrame: true)
            self.previewRecoveryWorkItem = nil
            self.monitorPreviewUpgrade()
        }
        previewRecoveryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func syncStreamConfig(forceKeyFrame: Bool = false, restartVideo: Bool? = nil, firstFrameOnly: Bool = false) {
        guard state.isConnected else { return }

        var config: StreamConfigRequest
        if remoteWindowSubscribed {
            let vpW = usesAdaptiveViewport ? Int(remoteWindowViewportPixels.width) : 0
            let vpH = usesAdaptiveViewport ? Int(remoteWindowViewportPixels.height) : 0
            config = StreamConfigRequest(
                tier: videoSettings.tier,
                displayID: selectedDisplayID,
                viewportPixelWidth: vpW,
                viewportPixelHeight: vpH,
                preferHEVC: videoSettings.preferHEVC,
                forceKeyFrame: forceKeyFrame,
                restartVideo: restartVideo,
                wantsEmbeddedCursor: true,
                extendedInput: supportsExtendedInput ? true : nil
            )
        } else if wallPreviewSubscribed {
            config = StreamConfigRequest(
                tier: .wallPreview,
                displayID: selectedDisplayID,
                viewportPixelWidth: 800,
                viewportPixelHeight: 500,
                preferHEVC: videoSettings.preferHEVC,
                forceKeyFrame: forceKeyFrame
            )
        } else {
            config = StreamConfigRequest(tier: .idle)
        }

        config.clipboardSyncEnabled = remoteWindowSubscribed && isClipboardSyncEnabled
        let req = config
        if firstFrameOnly {
            // 首帧或启动失败消息可能已到达接收队列，但主线程还没更新。已取消的旧任务也不能跨连接发包。
            let task = firstFrameRecoveryTask
            ioQueue.async { [weak self] in
                guard let self, self.authenticated, !self.receivedVideoOnQueue,
                      !self.videoRecoveryBlockedOnQueue, task?.isCancelled == false else { return }
                self.sendControlOnQueue(.streamConfig(req))
            }
        } else {
            sendControl(.streamConfig(req))
        }
    }

    public func pushClipboardNow() {
        guard state.isConnected, remoteWindowSubscribed, clipboardAvailable else { return }
        guard let message = ClipboardSyncEngine.shared.currentMessage() else {
            showBanner("剪贴板为空或内容不支持同步")
            return
        }
        sendClipboard(message)
    }

    private func sendClipboard(_ message: ClipboardSyncMessage) {
        ioQueue.async {
            guard self.authenticated, self.clipboardEnabledOnQueue else { return }
            if self.usesTransferProtocol {
                self.clipboard.send(message)
            } else {
                self.sendControlOnQueue(.clipboardSync(message))
            }
        }
    }

    private var clipboardAvailable: Bool {
        isClipboardSyncEnabled && telemetry?.clipboardSyncEnabled != false
    }

    private func updateClipboardBinding(remoteWindowActive: Bool) {
        let enabled = remoteWindowActive && state.isConnected && clipboardAvailable
        ioQueue.async {
            self.clipboardEnabledOnQueue = enabled
            if !enabled {
                if self.pasteID != nil { self.releaseInputOnQueue() }
                self.clipboard.reset()
            }
        }
        if enabled {
            guard clipboardSubId == nil else { return }
            clipboardSubId = ClipboardSyncEngine.shared.subscribe { [weak self] msg in
                guard let self, self.isClipboardSyncEnabled, self.remoteWindowSubscribed, self.state.isConnected else { return }
                self.sendClipboard(msg)
            }
        } else if let sub = clipboardSubId {
            ClipboardSyncEngine.shared.unsubscribe(sub)
            clipboardSubId = nil
        }
    }

    private func startConnectionOnQueue(endpoint: NWEndpoint, passcode: String, generation: UInt64) {
        teardownOnQueue(newState: nil)
        generationOnQueue = generation

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableFastOpen = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10

        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo

        let conn = NWConnection(to: endpoint, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] st in
            guard let self, let conn, self.connection === conn else { return }
            switch st {
            case .ready:
                self.publishForConnection {
                    if self.state == .connecting {
                        self.state = .authenticating
                    }
                }
            case let .failed(err):
                self.teardownOnQueue(newState: .failed(err.localizedDescription))
            case .cancelled:
                break
            default:
                break
            }
        }

        conn.start(queue: ioQueue)
        ioQueue.asyncAfter(deadline: .now() + 15) { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn, !self.authenticated else { return }
            self.teardownOnQueue(newState: .failed("远程连接或配对超时"))
        }
        receiveLoopOnQueue(conn: conn, passcode: passcode)
    }

    private func receiveLoopOnQueue(conn: NWConnection, passcode: String) {
        // 1MB 大吞吐接收窗口，减少高清大帧跨内核态异步调度切分与拼包开销
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024 * 1024) { [weak self] content, _, isComplete, error in
            guard let self, self.connection === conn else { return }

            if let data = content, !data.isEmpty {
                do {
                    let frames = try self.decoder.feed(data)
                    for frame in frames {
                        guard self.connection === conn else { return }
                        self.handleIncomingFrameOnQueue(frame, passcode: passcode)
                    }
                } catch {
                    self.teardownOnQueue(newState: .failed("协议解析异常: \(error.localizedDescription)"))
                    return
                }
            }

            if isComplete || error != nil {
                let reason = error?.localizedDescription ?? "远程主机已断开连接"
                if self.connection === conn { self.teardownOnQueue(newState: .failed(reason)) }
                return
            }

            self.receiveLoopOnQueue(conn: conn, passcode: passcode)
        }
    }

    private func handleIncomingFrameOnQueue(_ frame: WireFrame, passcode: String) {
        switch frame.channel {
        case .control:
            guard let env = try? ControlEnvelope.decode(from: frame.payload) else { return }
            handleControlOnQueue(env, passcode: passcode)

        case .video:
            guard authenticated, let packet = VideoPacket.deserialize(frame.payload) else { return }
            receiveVideo(packet, bytes: frame.payload.count, viaUDP: false)

        case .input, .fileChunk:
            break
        }
    }

    // 两条媒体路径共用原有解码、统计和预览升档逻辑。只在收到完整视频时标记 UDP。
    private func receiveVideo(_ packet: VideoPacket, bytes: Int, viaUDP: Bool) {
        guard let subscription = videoSubscriptionOnQueue, !recordingDeniedOnQueue,
              receivedVideoOnQueue || packet.hasKeyFrameData else { return }
        // 屏幕墙仍可收到缩略图，正式远控帧必须重新从完整 IDR 开始。
        receivedVideoOnQueue = !requiresRemoteFrameOnQueue || !packet.looksLikeWallPreview
        setVideoPath(udp: viaUDP)
        videoFeed.broadcast(packet)
        if usesTransferProtocol, packet.hasKeyFrameData {
            sendControlOnQueue(.receivedKeyFrame(timestampUs: packet.timestampUs))
        }
        if let format = videoStats.record(packet, payloadBytes: bytes) {
            publishForConnection {
                guard self.videoSubscription == subscription else { return }
                self.liveMetrics.videoFormat = format
                self.cancelFirstFrameRecovery()
                self.monitorPreviewUpgrade()
            }
        }
    }

    private func setVideoPath(udp: Bool) {
        guard receivingUDP != udp, let subscription = videoSubscriptionOnQueue else { return }
        receivingUDP = udp
        publishForConnection { [weak self] in
            guard let self, self.videoSubscription == subscription else { return }
            self.liveMetrics.videoUsesUDP = udp
        }
    }

    private func handleVideoTransport(_ message: VideoTransportMessage, passcode: String) {
        guard authenticated, let connection, let videoChallenge else { return }
        guard case let .offer(id, version) = message else {
            udpReceiver?.handle(message)
            return
        }
        // 使用已认证 TCP 连接实际解析出的远端地址，兼容 Bonjour 和直连的端口映射。
        let target = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard version == VideoTransportMessage.version, udpReceiver == nil,
              case .hostPort = target else {
            sendControlOnQueue(.videoTransport(.fallback(id: id)))
            return
        }
        let codec = VideoDatagramCodec(sessionID: id, passcode: passcode, challenge: videoChallenge,
                                       clientID: AppSettings.shared.deviceId)
        let receiver = UDPVideoReceiver(
            id: id, codec: codec, queue: ioQueue, previousDiagnostics: previousDiagnostics ?? .init(),
            sendControl: { [weak self] message in
                guard let self, self.udpReceiver?.id == id else { return }
                self.sendControlOnQueue(.videoTransport(message))
            },
            onVideo: { [weak self] packet, bytes in
                guard let self, self.udpReceiver?.id == id else { return }
                self.receiveVideo(packet, bytes: bytes, viaUDP: true)
            },
            onFallback: { [weak self] in
                guard let self, self.udpReceiver?.id == id else { return }
                self.previousDiagnostics = self.udpReceiver?.diagnostics
                self.udpReceiver = nil
                self.setVideoPath(udp: false)
            }
        )
        udpReceiver = receiver
        receiver.start(to: target)
    }

    private func handleControlOnQueue(_ env: ControlEnvelope, passcode: String) {
        if !authenticated {
            switch env {
            case .helloChallenge, .authResult: break
            default: return
            }
        }
        switch env {
        case let .helloChallenge(nonce, serverDeviceId, serverHostName, _):
            guard !authenticated else { return }
            videoChallenge = nonce
            let myDeviceId = AppSettings.shared.deviceId
            // 客户端硬性拦截连接本机自身（即使手动输入了本机的局域网 IP 也会立即阻断）
            if serverDeviceId == myDeviceId {
                publishForConnection {
                    self.userInitiatedDisconnect = true
                    self.hasAuthenticatedOnce = false
                }
                teardownOnQueue(newState: .failed("已禁止连接本机自身"))
                return
            }
            let myHost = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let hmac = AuthCrypto.computeResponse(passcode: passcode, nonce: nonce, clientDeviceId: myDeviceId)
            sendControlOnQueue(.authResponse(clientDeviceId: myDeviceId, clientName: myHost, hmacHex: hmac))

            let challengedEndpoint = connection?.endpoint
            publishForConnection {
                if !serverHostName.isEmpty && self.manualHostPort != nil && self.endpoint == challengedEndpoint {
                    self.originalDisplayName = serverHostName
                    if self.connectionAlias.isEmpty { self.displayName = serverHostName }
                }
            }

        case let .authResult(accepted, reason, initialTelemetry):
            guard !authenticated else { return }
            if accepted {
                authenticated = true
                shellCancellationAvailable = initialTelemetry?.supportsShellCancellation == true
                extendedInputAvailable = initialTelemetry?.supportsExtendedInput == true
                usesTransferProtocol = (initialTelemetry?.transferVersion ?? 0) >= 1
                updateRecoveryOnQueue(initialTelemetry)
                startBandwidthAndPingTimerOnQueue()
                sendControlOnQueue(.videoTransport(.request(version: VideoTransportMessage.version)))
                publishForConnection {
                    self.hasAuthenticatedOnce = true
                    self.autoReconnectAttempts = 0
                    self.hasAppliedPreferredResolution = false
                    self.remoteCopyChangeCount = nil
                    self.inputTargetReady = (initialTelemetry?.transferVersion ?? 0) < 1
                    self.state = .connected
                    self.telemetry = initialTelemetry
                    self.updateClipboardBinding(remoteWindowActive: self.remoteWindowSubscribed)
                    if let id = self.selectedDisplayID, initialTelemetry?.displays.contains(where: { $0.displayID == id }) != true {
                        self.selectedDisplayID = nil
                    }
                    self.syncStreamConfig(forceKeyFrame: true)
                    self.monitorFirstFrame()
                    self.applyPreferredResolutionIfNeeded()
                }
            } else {
                publishForConnection {
                    self.hasAuthenticatedOnce = false
                }
                teardownOnQueue(newState: .failed(reason ?? "鉴权被拒绝"))
            }

        case let .videoTransport(message):
            handleVideoTransport(message, passcode: passcode)

        case let .pong(sentMs):
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let rtt = max(1, Int(nowMs - sentMs))
            udpReceiver?.updateRTT(Double(rtt) / 1000.0)
            publishForConnection {
                if self.liveMetrics.pingRTTMs != rtt {
                    self.liveMetrics.pingRTTMs = rtt
                }
            }

        case let .telemetryUpdate(t):
            updateRecoveryOnQueue(t)
            publishForConnection {
                self.updateDisplays(t)
                self.applyPreferredResolutionIfNeeded()
            }

        case let .displayModeResult(_, message, updatedTelemetry):
            if let updatedTelemetry { updateRecoveryOnQueue(updatedTelemetry) }
            publishForConnection {
                if let updatedTelemetry {
                    self.updateDisplays(updatedTelemetry)
                }
                self.showBanner(message)
            }

        case let .inputBusy(busy):
            guard extendedInputAvailable else { return }
            if busy { discardPendingPaste() }
            publishForConnection {
                self.inputBusy = busy && self.remoteWindowSubscribed
            }

        case let .inputFeedback(id, timestampUs):
            guard extendedInputAvailable else { return }
            feedback.acknowledge(id: id, timestampUs: timestampUs, at: .now())

        case let .inputTarget(ready, message):
            guard usesTransferProtocol else { return }
            if !ready { discardPendingPaste() }
            publishForConnection {
                self.inputTargetReady = ready
                if let message { self.showBanner(message) }
            }

        case let .clipboardChunk(chunk):
            guard authenticated, usesTransferProtocol, clipboardEnabledOnQueue else {
                sendControlOnQueue(.clipboardAck(id: chunk.id, nextOffset: 0, accepted: false))
                return
            }
            clipboard.receive(chunk) { message, lifetime, complete in
                ClipboardSyncEngine.shared.applyRemoteClipboard(message, lifetime: lifetime, completion: complete)
            }

        case let .clipboardAck(id, offset, accepted):
            clipboard.acknowledge(id: id, nextOffset: offset, accepted: accepted)

        case let .clipboardSync(clip):
            guard !usesTransferProtocol, clipboardEnabledOnQueue else { return }
            publishForConnection { [weak self] in
                guard let self, self.isClipboardSyncEnabled, self.remoteWindowSubscribed,
                      self.state.isConnected else { return }
                ClipboardSyncEngine.shared.applyRemoteClipboard(clip)
            }

        case let .shellResponse(res):
            if let cb = pendingShellCallbacks.removeValue(forKey: res.requestId) {
                cb(res)
            }

        case let .adminActionResult(_, message):
            publishForConnection {
                self.showBanner(message)
            }

        case let .fileStatus(st):
            uploads[st.transferId]?.receive(st)

        default:
            break
        }
    }

    private func startBandwidthAndPingTimerOnQueue() {
        pingTimer?.cancel()
        videoStats = VideoReceptionStats()
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(150))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let rates = self.videoStats.sample()

            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            self.sendControlOnQueue(.ping(timestampMs: nowMs))

            if let rates, let subscription = self.videoSubscriptionOnQueue {
                let diagnostics = self.udpReceiver?.diagnostics ?? self.previousDiagnostics
                let feedback = self.feedback.summary(at: .now())
                self.publishForConnection {
                    guard self.videoSubscription == subscription else { return }
                    if self.liveMetrics.inputFeedback != feedback { self.liveMetrics.inputFeedback = feedback }
                    if self.liveMetrics.videoReceiverDiagnostics != diagnostics {
                        self.liveMetrics.videoReceiverDiagnostics = diagnostics
                    }
                    if self.liveMetrics.videoRates != rates { self.liveMetrics.videoRates = rates }
                }
            }
        }
        t.resume()
        pingTimer = t
    }

    private func sendControl(_ envelope: ControlEnvelope) {
        ioQueue.async { [weak self] in
            self?.sendControlOnQueue(envelope)
        }
    }

    private func sendControlOnQueue(_ envelope: ControlEnvelope) {
        guard let conn = connection, let frame = try? envelope.encodeFrame() else { return }
        conn.send(content: frame.encode(), completion: .contentProcessed { _ in })
    }

    private func teardownOnQueue(newState: ConnectionState?) {
        authenticated = false
        decoder.reset()
        recordingDeniedOnQueue = false
        videoRecoveryBlockedOnQueue = false
        previousDiagnostics = nil
        shellCancellationAvailable = false
        extendedInputAvailable = false
        videoChallenge = nil
        udpReceiver?.stop()
        udpReceiver = nil
        pingTimer?.cancel()
        pingTimer = nil
        resetVideoReceptionOnQueue()

        let pendingShells = pendingShellCallbacks
        pendingShellCallbacks.removeAll()
        for (reqId, cb) in pendingShells {
            cb(ShellCommandResponse(requestId: reqId, exitCode: -1, stdout: "", stderr: "连接已关闭", durationMs: 0))
        }

        for upload in Array(uploads.values) {
            upload.cancel("连接已关闭", notify: false)
        }
        clipboardEnabledOnQueue = false
        usesTransferProtocol = false
        discardPendingPaste()
        clipboard.reset()

        connection?.cancel()
        connection = nil

        guard let newState else { return }
        publishForConnection { [weak self] in
            guard let self else { return }
            self.state = newState
            self.clearConnectionState()
            guard case .failed = newState, self.shouldReconnect, self.autoReconnectAttempts < 8 else { return }
            self.autoReconnectAttempts += 1
            let delay = min(5.0, 1.2 * Double(self.autoReconnectAttempts))
            self.autoReconnectWorkItem?.cancel()
            let generation = self.connectionGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.connectionGeneration == generation, self.shouldReconnect else { return }
                self.connect()
            }
            self.autoReconnectWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private var shouldReconnect: Bool {
        !userInitiatedDisconnect && hasAuthenticatedOnce && (remoteWindowSubscribed || wallPreviewSubscribed)
    }

    /// 在 ioQueue 取回调所属的连接编号，只在主线程核对当前连接。
    private func publishForConnection(_ update: @escaping () -> Void) {
        let generation = generationOnQueue
        DispatchQueue.main.async { [weak self] in
            guard self?.connectionGeneration == generation else { return }
            update()
        }
    }

    private func showBanner(_ text: String) {
        statusBannerMessage = text
        let generation = connectionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            if self?.connectionGeneration == generation, self?.statusBannerMessage == text {
                self?.statusBannerMessage = nil
            }
        }
    }

    private func savePasscodeToDefaults() {
        UserDefaults.standard.set(passcodeInput, forKey: "macard.passcode.\(id)")
    }
}

/// 控制端车队管理器：统一管理 Bonjour 自动发现主机与手动 IP 远程服务器
public final class FleetStore: ObservableObject {
    public static let shared = FleetStore()

    @Published public private(set) var peers: [RemotePeerSession] = []
    @Published public var selectedPeerIDs: Set<String> = []

    private var browser: NWBrowser?
    private let browseQueue = DispatchQueue(label: "com.macard.bonjour.browser", qos: .utility)
    private let savedHostsKey = "macard.savedManualHosts"
    private let bonjourAliasPrefix = "macard.bonjourAlias."

    private init() {
        loadSavedManualHosts()
    }

    public func startDiscovery() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let desc = NWBrowser.Descriptor.bonjourWithTXTRecord(type: ARDConstants.bonjourServiceType, domain: nil)
        let nwBrowser = NWBrowser(for: desc, using: params)

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchQueue.main.async {
                self?.reconcileBonjourResults(results)
            }
        }
        nwBrowser.start(queue: browseQueue)
        browser = nwBrowser
    }

    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    public func disconnectAllPeers() {
        for peer in peers {
            peer.disconnect()
        }
    }

    public func peer(for id: String) -> RemotePeerSession? {
        peers.first(where: { $0.id == id })
    }

    /// 手动添加跨子网 / 远程公网 Mac 服务器（自动拒绝 localhost / 127.0.0.1 回环地址）
    @discardableResult
    public func addManualHost(
        alias: String,
        host: String,
        port: UInt16,
        passcode: String,
        preferredResolution: PreferredResolutionSpec? = nil
    ) -> RemotePeerSession? {
        guard let address = try? ManualHostAddress(host: host, port: port) else { return nil }
        let session: RemotePeerSession
        if let existing = peers.first(where: { $0.matchesManualEndpoint(address.endpoint) }) {
            session = existing
            if !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                session.setConnectionAlias(alias)
            }
        } else {
            let item = SavedManualHost(alias: alias, host: address.host, port: address.port)
            session = createManualPeer(item, address: address)
        }
        if !passcode.isEmpty {
            session.passcodeInput = passcode
        }
        if let preferredResolution {
            session.preferredResolution = preferredResolution
        }
        persistManualHosts()
        return session
    }

    /// 只更新下次连接所需的信息，正在使用的 NWConnection 和远控窗口保持不变。
    public func updateConnection(
        for peer: RemotePeerSession,
        alias: String,
        host: String,
        port: UInt16,
        passcode: String
    ) throws {
        guard peers.contains(where: { $0 === peer }) else {
            throw ConnectionEditError.missingPeer
        }
        if peer.manualHostPort != nil {
            let address = try ManualHostAddress(host: host, port: port)
            guard !peers.contains(where: { $0 !== peer && $0.matchesManualEndpoint(address.endpoint) }) else {
                throw ConnectionEditError.duplicate
            }
            if !peer.matchesManualEndpoint(address.endpoint) {
                peer.updateEndpoint(address.endpoint, name: address.host, sub: address.subtitle)
                peer.manualHostPort = (address.host, address.port)
            }
        }
        peer.setConnectionAlias(alias)
        peer.passcodeInput = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        if peer.manualHostPort != nil {
            persistManualHosts()
        } else {
            let key = bonjourAliasPrefix + peer.id
            if peer.connectionAlias.isEmpty {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                UserDefaults.standard.set(peer.connectionAlias, forKey: key)
            }
        }
    }

    public func removeManualHost(_ peer: RemotePeerSession) {
        guard !peer.isBonjourDiscovered else { return }
        peer.disconnect()
        peers.removeAll(where: { $0.id == peer.id })
        selectedPeerIDs.remove(peer.id)
        persistManualHosts()
    }

    // MARK: - Private Helpers

    private func reconcileBonjourResults(_ results: Set<NWBrowser.Result>) {
        var activeBonjourIds: Set<String> = []
        let myDeviceId = AppSettings.shared.deviceId

        for result in results {
            var deviceId = ""
            var hostTitle = ""
            var chip = ""
            var osVer = ""

            if case let .bonjour(txt) = result.metadata {
                deviceId = txt["deviceId"] ?? ""
                hostTitle = txt["host"] ?? ""
                chip = txt["chip"] ?? ""
                osVer = txt["os"] ?? ""
            }
            if case let .service(name, _, _, _) = result.endpoint, hostTitle.isEmpty {
                hostTitle = name
            }

            let isLocal = (deviceId == myDeviceId)
            // Bonjour 声明的 ID 不得覆盖本地的直连节点。
            if isLocal || deviceId.hasPrefix("manual:") {
                continue
            }

            let peerId = deviceId.isEmpty ? "bonjour:\(hostTitle)" : deviceId
            activeBonjourIds.insert(peerId)

            let nameLabel = hostTitle
            let subParts = [chip, osVer].filter { !$0.isEmpty }
            let subtitle = subParts.isEmpty ? "局域网 Bonjour 自动发现" : subParts.joined(separator: " · ")

            if let existing = peers.first(where: { $0.id == peerId }) {
                existing.isBonjourDiscovered = true
                existing.updateEndpoint(result.endpoint, name: nameLabel, sub: subtitle)
            } else {
                let session = RemotePeerSession(
                    id: peerId,
                    displayName: nameLabel,
                    subtitle: subtitle,
                    endpoint: result.endpoint,
                    isBonjourDiscovered: true
                )
                session.setConnectionAlias(UserDefaults.standard.string(forKey: bonjourAliasPrefix + peerId) ?? "")
                peers.append(session)
            }
        }

        // 移除已下线的纯 Bonjour 节点
        peers.removeAll { peer in
            if peer.isBonjourDiscovered && peer.manualHostPort == nil && !activeBonjourIds.contains(peer.id) {
                peer.disconnect()
                selectedPeerIDs.remove(peer.id)
                return true
            }
            return false
        }
    }

    private func loadSavedManualHosts() {
        guard let data = UserDefaults.standard.data(forKey: savedHostsKey),
              let saved = try? JSONDecoder().decode([SavedManualHost].self, from: data) else {
            return
        }
        for item in saved {
            guard let address = try? ManualHostAddress(host: item.host, port: item.port),
                  !peers.contains(where: { $0.id == item.id || $0.matchesManualEndpoint(address.endpoint) }) else {
                continue
            }
            let session = createManualPeer(item, address: address)
            let current = UserDefaults.standard.string(forKey: "macard.passcode.\(session.id)")
            if let legacy = item.passcodeForMigration(current: current) {
                session.passcodeInput = legacy
            }
        }
    }

    private func createManualPeer(_ item: SavedManualHost, address: ManualHostAddress) -> RemotePeerSession {
        let session = RemotePeerSession(
            id: item.id,
            displayName: address.host,
            subtitle: address.subtitle,
            endpoint: address.endpoint,
            isBonjourDiscovered: false,
            manualHostPort: (address.host, address.port)
        )
        session.setConnectionAlias(item.connectionAlias)
        peers.append(session)
        return session
    }

    private func persistManualHosts() {
        let items: [SavedManualHost] = peers.compactMap { peer in
            guard let (host, port) = peer.manualHostPort else { return nil }
            return SavedManualHost(id: peer.id, alias: peer.connectionAlias, host: host, port: port)
        }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: savedHostsKey)
        }
    }
}
