import ARDCore
import CoreGraphics
import Foundation
import Network

/// 合一应用的后台被控端服务器：
/// - 广播 Bonjour (_macard._tcp)
/// - 处理 HMAC-SHA256 挑战响应鉴权
/// - 智能聚合多控制端流档位（无观察者时 0% CPU，有观察者时自适应窗口像素 + 5M 带宽背压防卡顿）
/// - 分发键鼠输入、HiDPI 切换、双向剪贴板、Shell 命令、窗帘模式与流式文件接收
public final class AgentHostServer: ObservableObject, @unchecked Sendable {
    public static let shared = AgentHostServer()

    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var activePort: UInt16 = 0
    @Published public private(set) var connectedClientNames: [String] = []
    @Published public private(set) var lastError: String?
    @Published public private(set) var locallyPaused = EmergencyPauseStore.shared.isPaused

    private static let serverQueueKey = DispatchSpecificKey<UInt8>()
    private let serverQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.macard.agent.server", qos: .userInteractive)
        q.setSpecific(key: serverQueueKey, value: 1)
        return q
    }()
    private var listener: NWListener?
    private var clients: [UUID: ClientSession] = [:]
    private var admission = ConnectionAdmission()
    private var listeningPort: UInt16?
    private lazy var videoListener = UDPVideoListener(queue: serverQueue) { [weak self] id in
        self?.clients.values.first { $0.isAuthenticated && $0.udp?.id == id }?.udp
    }
    private var telemetryTimer: DispatchSourceTimer?
    private var clipboardToken: UUID?

    private let capturer = AdaptiveScreenCapturer()
    private let inputInjector = InputInjector()
    private var activeCaptureDisplayID: UInt32?
    private var requestedCapture = StreamConfigRequest(tier: .idle)
    private var captureEpoch: UInt64 = 0
    private var inputOwner = RemoteInputOwner()
    private var emergencyPause = EmergencyPauseStore.shared.isPaused
    private var displayTransitionID: UUID?
    private var isSwitchingDisplay: Bool { displayTransitionID != nil }
    private var videoStartupStatus: VideoStartupStatus?
    private var displayRecovery = SessionDisplayRecovery.idle
    private var privacyShieldVirtualActive = false
    private var isolationPaused = false
    private var manualPhysicalDisplayOverride = false
    private var activeVideoTier: StreamQualityTier { requestedCapture.tier }
    private var lastObservedScreenRecordingGranted: Bool = CGPreflightScreenCaptureAccess()
    private var didPromptScreenCaptureThisSession: Bool = false
    private let backpressureLock = NSLock()
    private var canEncodeVideoFrame = false

    private init() {
        let manager = VirtualDisplayAndPowerManager.shared
        manager.onPrivacyIsolationChanged = { [weak self] in
            self?.serverQueue.async { [weak self] in self?.isolationChangedOnQueue() }
        }
        inputInjector.canInject = { !manager.privacyIsolation.blocksRemoteAccess }
        capturer.onStartupStatus = { [weak self] status, epoch in
            self?.serverQueue.async { [weak self] in
                guard let self, self.captureEpoch == epoch, self.activeVideoTier != .idle, !self.isSwitchingDisplay else { return }
                if let status, status.failed {
                    self.failVideoStartup(status)
                } else {
                    // 进度由周期遥测带回，避免为每个快速阶段重新枚举显示模式。
                    self.videoStartupStatus = status
                }
            }
        }
        capturer.onVideoPacket = { [weak self] packet, displayID, epoch, displayTime in
            self?.broadcastVideoPacket(packet, displayID: displayID, epoch: epoch, displayTime: displayTime)
        }
        capturer.canAcceptFrameForEncoding = { [weak self] in
            guard let self else { return true }
            return !manager.privacyIsolation.blocksRemoteAccess && self.backpressureLock.withLock { self.canEncodeVideoFrame }
        }
        capturer.onPhysicalDisplayUnavailable = { [weak self] epoch in
            self?.handlePhysicalDisplayUnavailable(epoch: epoch)
        }
        CurtainOverlayController.shared.onExcludedWindowsChanged = { [weak self] windowIDs in
            self?.capturer.updateExcludedWindows(windowIDs)
        }
        CurtainOverlayController.shared.onLocalEmergencyUnlock = { [weak self] in
            self?.handleLocalEmergencyPhysicalUnlock()
        }
        inputInjector.onCopyShortcutTriggered = {
            ClipboardSyncEngine.shared.triggerImmediateCheck()
        }
    }

    /// 只有暂停前处于独占模式、且用户仍有交互订阅时才恢复。迟到的通知不打开新会话。
    private func isolationChangedOnQueue() {
        guard !emergencyPause, !isSwitchingDisplay, privacyShieldVirtualActive,
              clients.values.contains(where: { $0.isInteractive }) else { return }
        switch VirtualDisplayAndPowerManager.shared.privacyIsolation {
        case .checking:
            guard !isolationPaused else { return }
            isolationPaused = true
            videoStartupStatus = VideoStartupStatus("正在检查远端显示器隔离，已暂停画面和输入")
            pauseVideoOnQueue()
            broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
        case .isolated:
            guard isolationPaused else { return }
            isolationPaused = false
            videoStartupStatus = nil
            reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
            broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
        case .failed:
            isolationPaused = false
            failVideoStartup(VideoStartupStatus("远端有新显示器或镜像，无法确认隐私隔离。已停止远控，请在被控端检查显示器", failed: true))
        case .inactive:
            break
        }
    }

    private func releaseInput(_ id: UUID) {
        inputOwner.release(id, reset: inputInjector.resetAllInputState)
        notifyAvailableControllers()
    }

    private func notifyAvailableControllers() {
        guard inputOwner.protectedOwner == nil else { return }
        for client in clients.values where client.busyNotified { client.setBusy(false) }
    }

    private func invalidateInput(_ client: ClientSession) {
        releaseInput(client.id)
        client.feedback = InputFeedbackFence()
        client.setBusy(false)
        client.inputTarget = InputTarget()
        client.udpRetry.resetBoundary()
        if client.usesTransferProtocol {
            client.sendControl(.inputTarget(ready: false, message: nil))
        }
    }

    private func invalidateCapture() {
        captureEpoch &+= 1
        inputInjector.invalidatePendingInput()
        activeCaptureDisplayID = nil
        for client in clients.values {
            invalidateInput(client)
            client.needsKeyFrame = true
            client.hasSentKeyFrame = false
            client.deferredKeyFrame = false
        }
    }

    private func pauseVideoOnQueue() {
        requestedCapture = StreamConfigRequest(tier: .idle)
        invalidateCapture()
        refreshGlobalBackpressureOnQueue()
        capturer.stopCapture()
    }

    /// 挂载和卸载在同一拓扑队列执行。即使尚未发布虚拟屏 ID，退订也必须排队恢复。
    private func restoreLocalDisplaysOnQueue() {
        guard let transition = displayRecovery.begin() else { return }
        displayTransitionID = transition
        isolationPaused = false
        privacyShieldVirtualActive = false
        VirtualDisplayAndPowerManager.shared.preventDisplayIdleSleep(false)
        VirtualDisplayAndPowerManager.shared.disableVirtualDisplayAsync(reporting: { [weak self] restored in
            self?.serverQueue.async { [weak self] in
                guard let self, self.displayTransitionID == transition,
                      self.displayRecovery.finish(transition, restored: restored) else { return }
                self.displayTransitionID = nil
                CurtainOverlayController.shared.setActive(false)
                self.reconcileAfterDisplayRestoreOnQueue()
            }
        }, whenRecovered: { [weak self] in
            self?.serverQueue.async { [weak self] in
                guard let self, self.displayRecovery.confirm(transition) else { return }
                self.reconcileAfterDisplayRestoreOnQueue()
            }
        })
    }

    /// 恢复期间可能有新的交互订阅、切回预览或彻底断开。只按此刻仍有效的请求决定是否重新开流。
    private func reconcileAfterDisplayRestoreOnQueue() {
        guard !emergencyPause, !isSwitchingDisplay, videoStartupStatus?.failed != true,
              clients.values.contains(where: { $0.isAuthenticated && $0.streamRequest.tier != .idle }) else { return }
        reconcileCaptureStreamOnQueue(forceKeyFrame: true)
        broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
    }

    /// 恢复被控机本地操作，但不自动改抓物理桌面。
    private func failVideoStartup(_ status: VideoStartupStatus) {
        videoStartupStatus = status
        pauseVideoOnQueue()
        broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
        if privacyShieldVirtualActive || VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive {
            restoreLocalDisplaysOnQueue()
        }
    }

    private func handleLocalEmergencyPhysicalUnlock() {
        serverQueue.async { [weak self] in
            guard let self else { return }
            self.emergencyPause = true
            self.isolationPaused = false
            DispatchQueue.main.async { self.locallyPaused = true }
            self.manualPhysicalDisplayOverride = true
            self.videoStartupStatus = VideoStartupStatus("被控端已紧急解锁，需在该 Mac 菜单栏允许恢复远程控制", failed: true)
            self.pauseVideoOnQueue()
            for client in self.clients.values {
                client.clipboard.reset()
                client.cancelCommands()
                client.files.cancelAll(error: "本机已紧急解锁")
            }
            self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
            self.restoreLocalDisplaysOnQueue()
        }
    }

    /// 只能由本机菜单解除。重连、刷新、旧的异步挂载结果都不能解除紧急暂停。
    public func resumeAfterLocalUnlock() {
        guard locallyPaused, CurtainOverlayController.shared.allowRemoteCurtainAgain() else { return }
        serverQueue.async {
            self.emergencyPause = false
            self.manualPhysicalDisplayOverride = false
            self.videoStartupStatus = nil
            DispatchQueue.main.async { self.locallyPaused = false }
            self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
            self.reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
        }
    }

    /// 当检测到远程物理屏幕关闭电源、合盖或休眠无帧时，不主动点亮物理屏幕，异步挂载原生 2K HiDPI 虚拟显示屏接管主桌面
    private func handlePhysicalDisplayUnavailable(epoch: UInt64) {
        serverQueue.async { [weak self] in
            guard let self, self.captureEpoch == epoch, !self.isSwitchingDisplay, !self.emergencyPause,
                  !self.manualPhysicalDisplayOverride, self.activeVideoTier != .idle else { return }
            guard CGPreflightScreenCaptureAccess() else { return }
            guard !VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive else { return }
            let hasInteractiveViewers = self.clients.values.contains {
                $0.isAuthenticated && $0.streamRequest.tier != .idle && $0.streamRequest.tier != .wallPreview
            }
            let hasAnyViewers = self.clients.values.contains {
                $0.isAuthenticated && $0.streamRequest.tier != .idle
            }
            guard hasAnyViewers else { return }

            // 使用虚拟显示屏接管时：存在交互式远控会话即同步休眠物理屏并禁止被控机外部物理操作
            let applyPrivacyShield = hasInteractiveViewers
            self.activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: applyPrivacyShield, resetClientDisplaySelection: true)
        }
    }

    /// 在专用虚拟屏队列异步挂载独占 2K HiDPI 虚拟主屏并离线所有物理显示器，随后激活外部物理键鼠禁控，0ms 阻塞 serverQueue
    private func activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: Bool, resetClientDisplaySelection: Bool) {
        guard CGPreflightScreenCaptureAccess() else { return }
        guard !emergencyPause, !manualPhysicalDisplayOverride, !isSwitchingDisplay,
              !VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive else { return }
        let activationID = UUID()
        displayRecovery = .idle
        displayTransitionID = activationID
        videoStartupStatus = VideoStartupStatus("正在等待远端虚拟屏上线")
        pauseVideoOnQueue()
        privacyShieldVirtualActive = applyPrivacyShield
        VirtualDisplayAndPowerManager.shared.preventDisplayIdleSleep(false)

        VirtualDisplayAndPowerManager.shared.enableVirtualDisplayAsync(role: .primaryTakeover) { [weak self] ok, vID, message in
            self?.serverQueue.async {
                guard let self, self.displayTransitionID == activationID else { return }
                self.displayTransitionID = nil
                let stillHasViewers = self.clients.values.contains { $0.isAuthenticated && $0.streamRequest.tier != .idle }
                guard stillHasViewers, CGPreflightScreenCaptureAccess() else {
                    self.reconcileCaptureStreamOnQueue(forceKeyFrame: false)
                    return
                }
                // 拓扑队列已限时等待 WindowServer。失败后不能立即再次进入自动挂载。
                guard ok, vID != 0 else {
                    self.failVideoStartup(VideoStartupStatus(message, failed: true))
                    return
                }
                self.videoStartupStatus = VideoStartupStatus("远端虚拟屏已上线，正在启动采集")
                for client in self.clients.values where client.isAuthenticated {
                    let request = client.streamRequest
                    if resetClientDisplaySelection || (request.displayID != nil && request.displayID != vID) {
                        client.streamRequest = StreamConfigRequest(
                            tier: request.tier, displayID: nil,
                            viewportPixelWidth: request.viewportPixelWidth,
                            viewportPixelHeight: request.viewportPixelHeight,
                            preferHEVC: request.preferHEVC, forceKeyFrame: true,
                            wantsEmbeddedCursor: request.wantsEmbeddedCursor, extendedInput: request.extendedInput
                        )
                    }
                }
                self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
                self.reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
            }
        }
    }

    public func syncWithSettings() {
        if AppSettings.shared.agentEnabled {
            start(port: AppSettings.shared.listenPort)
        } else {
            stop()
        }
    }

    public func start(port: UInt16 = AppSettings.shared.listenPort) {
        serverQueue.async { [weak self] in
            self?.startOnQueue(port: port)
        }
    }

    public func stop() {
        serverQueue.async { [weak self] in
            _ = self?.stopOnQueue()
        }
    }

    /// 进程退出时同步停止被控服务并恢复物理显示器拓扑，确保虚拟屏镜像无残留
    @discardableResult
    public func stopSynchronously() -> Bool {
        let restored = DispatchQueue.getSpecific(key: Self.serverQueueKey) != nil
            ? stopOnQueue() : serverQueue.sync { stopOnQueue() }
        // 主线程的退出路径不能依赖下一轮 RunLoop 才解除本地事件拦截。
        if Thread.isMainThread { CurtainOverlayController.shared.setActive(false) }
        return restored
    }

    public func disconnectAllClients() {
        serverQueue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values {
                client.close(notify: false)
            }
            self.clients.removeAll()
            self.onClientSetChangedOnQueue()
        }
    }

    // MARK: - Server Lifecycle

    private func startOnQueue(port: UInt16) {
        if listeningPort == port, listener != nil {
            return
        }
        stopOnQueue()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true // 关闭 Nagle 算法，消除键鼠与小视频帧 40ms 攒包延迟
        tcpOptions.enableFastOpen = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true
        // 标记为实时交互视频流 QoS (DSCP CS4/AF41)，启用 Wi-Fi WMM 视频高优先级空口队列，大幅提升传输速度与抗抖动
        params.serviceClass = .interactiveVideo

        let newListener: NWListener
        do {
            if let nwPort = NWEndpoint.Port(rawValue: port) {
                newListener = try NWListener(using: params, on: nwPort)
            } else {
                newListener = try NWListener(using: params)
            }
        } catch {
            // 指定端口被占用时自动回退系统分配端口
            guard let fallback = try? NWListener(using: params) else {
                DispatchQueue.main.async {
                    self.lastError = "无法启动被控监听服务: \(error.localizedDescription)"
                    self.isListening = false
                }
                return
            }
            newListener = fallback
        }

        let hostTitle = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        var txt = NWTXTRecord()
        txt["deviceId"] = AppSettings.shared.deviceId
        txt["host"] = hostTitle
        txt["chip"] = SystemMetricsAndShellService.shared.cachedChipModel
        txt["os"] = SystemMetricsAndShellService.shared.cachedOSVersion
        newListener.service = NWListener.Service(
            name: hostTitle,
            type: ARDConstants.bonjourServiceType,
            txtRecord: txt
        )

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener, self.listener === newListener else { return }
            switch state {
            case .ready:
                let boundPort = newListener.port?.rawValue ?? port
                self.videoListener.start(port: boundPort) { [weak self] _ in
                    guard let self else { return }
                    for client in self.clients.values { self.offerUDPIfNeeded(to: client) }
                }
                DispatchQueue.main.async {
                    self.isListening = true
                    self.activePort = boundPort
                    self.lastError = nil
                }
            case let .failed(err):
                self.listeningPort = nil
                DispatchQueue.main.async {
                    self.isListening = false
                    self.lastError = err.localizedDescription
                }
            case .cancelled:
                self.listeningPort = nil
                DispatchQueue.main.async {
                    self.isListening = false
                }
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self, weak newListener] conn in
            guard let self, let newListener, self.listener === newListener else { conn.cancel(); return }
            self.acceptConnectionOnQueue(conn)
        }

        listener = newListener
        listeningPort = port
        newListener.start(queue: serverQueue)
        VirtualDisplayAndPowerManager.shared.setPreventSystemIdleSleep(true)
    }

    @discardableResult
    private func stopOnQueue() -> Bool {
        telemetryTimer?.cancel()
        telemetryTimer = nil

        if let token = clipboardToken {
            ClipboardSyncEngine.shared.unsubscribe(token)
            clipboardToken = nil
        }

        for client in clients.values {
            client.close(notify: false)
        }
        clients.removeAll()
        inputOwner.release(reset: inputInjector.resetAllInputState)
        requestedCapture = StreamConfigRequest(tier: .idle)
        invalidateCapture()
        displayTransitionID = nil
        isolationPaused = false
        displayRecovery = .idle
        videoStartupStatus = nil
        privacyShieldVirtualActive = false
        manualPhysicalDisplayOverride = false
        didPromptScreenCaptureThisSession = false
        refreshGlobalBackpressureOnQueue()

        videoListener.stop()
        listener?.cancel()
        listener = nil
        listeningPort = nil

        capturer.stopCapture()
        inputInjector.resetAllInputState()
        let restored = VirtualDisplayAndPowerManager.shared.disableVirtualDisplay()
        CurtainOverlayController.shared.setActive(false)
        VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(false)
        VirtualDisplayAndPowerManager.shared.setPreventSystemIdleSleep(false)
        DisplayHiDPIManager.shared.restoreInitialModesIfNeeded()

        DispatchQueue.main.async {
            self.isListening = false
            self.connectedClientNames = []
        }
        return restored
    }

    // MARK: - Client Session Handling

    private func acceptConnectionOnQueue(_ connection: NWConnection) {
        let source = ConnectionAdmission.source(of: connection.endpoint)
        let waiting = clients.values.filter { !$0.isAuthenticated }
        guard admission.mayConnect(source, total: clients.count, pending: waiting.count,
                                   fromSource: waiting.filter({ $0.source == source }).count,
                                   at: ProcessInfo.processInfo.systemUptime) else {
            connection.cancel()
            return
        }
        let sessionId = UUID()
        let nonce = AuthCrypto.generateNonce()
        let session = ClientSession(id: sessionId, connection: connection, challengeNonce: nonce, queue: serverQueue)

        session.onFrame = { [weak self] client, frame in
            self?.handleClientFrameOnQueue(client: client, frame: frame)
        }
        session.onDisconnect = { [weak self] id in
            guard let self else { return }
            self.releaseInput(id)
            if self.clients.removeValue(forKey: id)?.isAuthenticated == true {
                self.onClientSetChangedOnQueue()
            }
        }

        clients[sessionId] = session
        session.start()

        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        session.sendControl(.helloChallenge(
            nonce: nonce,
            serverDeviceId: AppSettings.shared.deviceId,
            serverHostName: hostName,
            protocolVersion: ARDConstants.protocolVersion
        ))
    }

    private func handleClientFrameOnQueue(client: ClientSession, frame: WireFrame) {
        guard clients[client.id] === client, !client.rejecting else { return }
        if !client.isAuthenticated && frame.channel != .control { client.close(); return }
        switch frame.channel {
        case .control:
            guard let envelope = try? ControlEnvelope.decode(from: frame.payload) else {
                if !client.isAuthenticated { client.close() }
                return
            }
            if !client.isAuthenticated {
                guard case .authResponse = envelope else { client.close(); return }
            }
            handleControlEnvelopeOnQueue(client: client, envelope: envelope)

        case .input:
            guard client.isInteractive, !emergencyPause, !isSwitchingDisplay, !isolationPaused,
                  !VirtualDisplayAndPowerManager.shared.privacyIsolation.blocksRemoteAccess,
                  activeVideoTier != .idle, client.inputTarget.ready,
                  let displayID = activeCaptureDisplayID, client.hasSentKeyFrame,
                  let packet = InputPacket.deserialize(frame.payload) else { return }
            if inputOwner.isBusy(for: client.id) {
                client.setBusy(true)
                return
            }
            let previous = inputOwner.protectedOwner
            guard inputOwner.accept(packet, from: client.id, reset: inputInjector.resetAllInputState) else { return }
            if previous != nil && inputOwner.protectedOwner == nil { notifyAvailableControllers() }
            if let id = packet.feedbackID, client.supportsExtendedInput {
                let epoch = captureEpoch
                inputInjector.inject(packet, targetDisplayID: displayID) { [weak self, weak client] instant in
                    self?.serverQueue.async { [weak self, weak client] in
                        guard let self, let client, self.clients[client.id] === client, self.captureEpoch == epoch,
                              client.inputTarget.ready else { return }
                        client.feedback.posted(id, at: instant)
                    }
                }
            } else {
                inputInjector.inject(packet, targetDisplayID: displayID)
            }

        case .fileChunk:
            guard client.isAuthenticated else { return }
            guard let chunk = FileChunkPacket.deserialize(frame.payload) else { return }
            guard !emergencyPause else { return }
            client.files.write(chunk)

        case .video:
            break
        }
    }

    private func handleControlEnvelopeOnQueue(client: ClientSession, envelope: ControlEnvelope) {
        if emergencyPause && client.isAuthenticated {
            switch envelope {
            case .ping, .streamConfig, .videoTransport: break
            case .fileOffer(let offer):
                client.sendControl(.fileStatus(FileTransferStatus(transferId: offer.transferId, finished: true,
                                                                   errorMessage: "本机已紧急解锁")))
                return
            case .shellRequest(let request):
                client.sendControl(.shellResponse(ShellCommandResponse(requestId: request.requestId, exitCode: -1,
                    stdout: "", stderr: "本机已紧急解锁", durationMs: 0)))
                return
            case .adminAction, .setDisplayMode, .requestReauthorization:
                client.sendControl(.adminActionResult(success: false, message: "本机已紧急解锁，远程操作已暂停"))
                return
            default: return
            }
        }
        switch envelope {
        case let .authResponse(clientDeviceId, clientName, hmacHex):
            guard !client.isAuthenticated else { return }
            guard clientDeviceId != AppSettings.shared.deviceId else {
                client.reject("已禁止连接本机自身")
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard admission.isAvailable(client.source, at: now) else {
                client.reject("配对请求过多，请稍后重试")
                return
            }
            let pin = AppSettings.shared.agentConfiguration.accessPasscode
            let ok = !pin.isEmpty && AuthCrypto.verifyResponse(
                expectedPasscode: pin,
                nonce: client.challengeNonce,
                clientDeviceId: clientDeviceId,
                responseHex: hmacHex
            )
            if ok {
                admission.authenticated(client.source)
                client.didAuthenticate(passcode: pin)
                client.clientDeviceId = clientDeviceId
                client.clientName = clientName
                onClientSetChangedOnQueue()
                let telemetry = currentTelemetrySnapshotOnQueue()
                client.sendControl(.authResult(accepted: true, reason: nil, telemetry: telemetry))
            } else {
                admission.rejected(client.source, at: now)
                client.reject("访问配对码错误")
            }

        case let .ping(ts):
            guard client.isAuthenticated else { return }
            client.sendControl(.pong(timestampMs: ts))

        case let .videoTransport(message):
            guard client.isAuthenticated else { return }
            if case let .request(version) = message {
                guard version == VideoTransportMessage.version, !client.supportsUDP else { return }
                client.supportsUDP = true
                offerUDPIfNeeded(to: client)
            } else {
                client.udp?.handle(message)
            }

        case let .streamConfig(req):
            guard client.isAuthenticated else { return }
            let previous = client.streamRequest
            client.streamRequest = req
            client.supportsExtendedInput = req.extendedInput == true
            if let enabled = req.clipboardSyncEnabled {
                client.usesTransferProtocol = true
                client.clipboardEnabled = enabled
            }
            if !client.canSyncClipboard { client.clipboard.reset() }
            guard !emergencyPause else {
                client.sendControl(.telemetryUpdate(currentTelemetrySnapshotOnQueue()))
                return
            }
            if req.tier == .idle {
                client.hasSentKeyFrame = false
                client.deferredKeyFrame = false
                client.udp?.fallback(reason: .unsubscribed)
            } else {
                offerUDPIfNeeded(to: client)
            }
            client.needsKeyFrame = true
            let restart = req.restartVideo == true && req.tier != .idle
            if restart || previous.tier != req.tier || previous.displayID != req.displayID {
                invalidateInput(client)
                client.hasSentKeyFrame = false
            }
            // 周期补发、退订、过时的模式回调都不能撤销明确的终态。
            let newViewer = previous.tier == .idle || previous.tier == .wallPreview
            if videoStartupStatus?.failed == true, req.tier != .idle, req.tier != .wallPreview,
               restart || newViewer || previous.tier != req.tier || previous.preferHEVC != req.preferHEVC {
                videoStartupStatus = nil
            }
            reconcileCaptureStreamOnQueue(forceKeyFrame: req.forceKeyFrame || req.tier != .idle,
                                          forceRestart: restart)

        case let .receivedKeyFrame(timestampUs):
            guard client.isAuthenticated, client.hasSentKeyFrame else { return }
            if client.udp == nil, let delay = client.udpRetry.confirm(timestampUs) {
                scheduleUDPProbe(for: client, at: min(client.retryUDPAfter, .now() + delay))
            }
            guard client.inputTarget.confirm(timestampUs) else { return }
            client.sendControl(.inputTarget(ready: true, message: nil))

        case .releaseInput:
            guard client.isAuthenticated else { return }
            releaseInput(client.id)
            client.feedback = InputFeedbackFence()

        case .requestKeyFrame:
            guard client.isAuthenticated else { return }
            if !CGPreflightScreenCaptureAccess() {
                reconcileCaptureStreamOnQueue(forceKeyFrame: false)
                return
            }
            if !lastObservedScreenRecordingGranted {
                lastObservedScreenRecordingGranted = true
                broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
                reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
                return
            }
            guard client.streamRequest.tier != .idle, activeVideoTier != .idle else { return }
            client.needsKeyFrame = true
            // 在途帧可能全是 P 帧。合并刷新请求，等最后一个 TCP 发送或 UDP ACK 后补一次。
            client.deferredKeyFrame = true
            refreshGlobalBackpressureOnQueue()

        case let .setDisplayMode(req):
            guard client.isAuthenticated else { return }
            // 正在切换至独占虚拟屏或已离线隐藏物理屏期间，忽略针对已离线旧物理屏 ID 的过时分辨率指令
            guard !isSwitchingDisplay, !isolationPaused, !VirtualDisplayAndPowerManager.shared.privacyIsolation.blocksRemoteAccess, videoStartupStatus?.failed != true else { return }
            if let vID = VirtualDisplayAndPowerManager.shared.virtualDisplayID, req.displayID != vID {
                return
            }
            if let activeCaptureDisplayID, activeCaptureDisplayID != req.displayID {
                client.sendControl(.adminActionResult(success: false, message: "只能调整当前采集屏幕的分辨率"))
                return
            }
            let (ok, msg) = DisplayHiDPIManager.shared.applyDisplayMode(displayID: req.displayID, modeID: req.modeID)
            let telemetry = currentTelemetrySnapshotOnQueue()
            client.sendControl(.displayModeResult(success: ok, message: msg, telemetry: telemetry))
            broadcastTelemetryOnQueue(telemetry)
            guard ok else { return }
            invalidateCapture()
            serverQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.activeVideoTier != .idle else { return }
                self.reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
            }

        case let .clipboardPreference(enabled):
            guard client.isAuthenticated else { return }
            client.clipboardEnabled = enabled
            if !enabled { client.clipboard.reset() }

        case let .clipboardChunk(chunk):
            guard client.isAuthenticated else { return }
            guard client.canSyncClipboard, client.usesTransferProtocol else {
                client.clipboard.reset()
                client.sendControl(.clipboardAck(id: chunk.id, nextOffset: 0, accepted: false))
                return
            }
            client.clipboard.receive(chunk) { message, lifetime, complete in
                ClipboardSyncEngine.shared.applyRemoteClipboard(message, lifetime: lifetime, completion: complete)
            }

        case let .clipboardAck(id, offset, accepted):
            guard client.canSyncClipboard else { client.clipboard.reset(); return }
            client.clipboard.acknowledge(id: id, nextOffset: offset, accepted: accepted)

        case let .clipboardSync(clipMsg):
            guard client.canSyncClipboard, !client.usesTransferProtocol else { return }
            ClipboardSyncEngine.shared.applyRemoteClipboard(clipMsg)

        case .requestReauthorization:
            guard client.isAuthenticated else { return }
            client.sendControl(.adminActionResult(success: true, message: "已请求被控端安全恢复显示器并重新授权"))
            DispatchQueue.main.async { [weak self, weak client] in
                guard let self, let client, !self.locallyPaused else { return }
                let (ok, message) = PermissionsManager.shared.resetLocalTCCAndReauthorize()
                if !ok {
                    self.serverQueue.async { [weak client] in
                        client?.sendControl(.adminActionResult(success: false, message: message))
                    }
                }
            }

        case let .shellRequest(req):
            guard client.isAuthenticated else { return }
            client.execute(req)

        case let .cancelShell(id):
            guard client.isAuthenticated else { return }
            client.cancelCommand(id)

        case let .adminAction(req):
            guard client.isAuthenticated else { return }
            if req.action != .wakeDisplay && req.action != .disableVirtualDisplay && req.action != .disableCurtain {
                guard !isolationPaused, !VirtualDisplayAndPowerManager.shared.privacyIsolation.blocksRemoteAccess,
                      !inputOwner.isBusy(for: client.id) else {
                    client.sendControl(.adminActionResult(success: false, message: "显示器正在检查或其他主控正在操作，请稍后重试"))
                    return
                }
            }
            let clientId = client.id

            // 高频系统桌面导航指令（调度中心 / App / 桌面 / 应用程序窗口）：零延迟直接派发，不弹横幅打扰远控视野
            switch req.action {
            case .missionControl, .openAppLauncher, .showDesktop, .applicationWindows:
                DispatchQueue.main.async { [weak self] in
                    let (ok, msg) = SystemMetricsAndShellService.shared.performAdminAction(req) { _, _, _ in }
                    if !ok, !msg.isEmpty {
                        self?.serverQueue.async {
                            self?.clients[clientId]?.sendControl(.adminActionResult(success: false, message: msg))
                        }
                    }
                }
                return
            default:
                break
            }

            switch req.action {
            case .sleepDisplay, .enableVirtualDisplayMain, .enableVirtualDisplayExtended, .enableCurtain:
                guard CGPreflightScreenCaptureAccess() else {
                    client.sendControl(.adminActionResult(
                        success: false,
                        message: "远程主机尚未开启屏幕录制权限，已暂缓黑屏防窥以免锁死物理屏幕"
                    ))
                    client.sendControl(.telemetryUpdate(currentTelemetrySnapshotOnQueue()))
                    return
                }
            default:
                break
            }

            let previousVirtualID = VirtualDisplayAndPowerManager.shared.virtualDisplayID
            let switchToPhysical = req.action == .disableVirtualDisplay || req.action == .wakeDisplay
            let switchToVirtual = req.action == .sleepDisplay || req.action == .enableVirtualDisplayMain || req.action == .enableVirtualDisplayExtended
            let transition = (switchToVirtual || switchToPhysical) ? UUID() : nil
            if let transition {
                guard !isSwitchingDisplay else {
                    client.sendControl(.adminActionResult(success: false, message: "正在切换远程显示器，请稍后重试"))
                    return
                }
                displayTransitionID = transition
                displayRecovery = .idle
                isolationPaused = false
                manualPhysicalDisplayOverride = switchToPhysical
                privacyShieldVirtualActive = switchToVirtual
                videoStartupStatus = VideoStartupStatus("正在切换远端显示器")
                pauseVideoOnQueue()
            }
            let perform: @Sendable () -> Void = { [weak self] in
                let (ok, msg) = SystemMetricsAndShellService.shared.performAdminAction(req) { [weak self] enabled, text, stealthBlack in
                    CurtainOverlayController.shared.setActive(enabled, message: text, stealthPureBlack: stealthBlack)
                    self?.serverQueue.asyncAfter(deadline: .now() + 0.12) {
                        guard let self else { return }
                        self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
                    }
                }
                self?.serverQueue.async { [weak self] in
                    guard let self else { return }
                    if let transition {
                        guard self.displayTransitionID == transition else { return }
                        self.displayTransitionID = nil
                    }
                    self.clients[clientId]?.sendControl(.adminActionResult(success: ok, message: msg))
                    guard transition != nil else { return }
                    guard ok else {
                        self.failVideoStartup(VideoStartupStatus(msg, failed: true))
                        return
                    }
                    for session in self.clients.values where session.isAuthenticated {
                        let request = session.streamRequest
                        if switchToVirtual || session.id == clientId || (previousVirtualID != nil && request.displayID == previousVirtualID) {
                            session.streamRequest = StreamConfigRequest(
                                tier: request.tier, displayID: nil,
                                viewportPixelWidth: request.viewportPixelWidth, viewportPixelHeight: request.viewportPixelHeight,
                                preferHEVC: request.preferHEVC, forceKeyFrame: true,
                                wantsEmbeddedCursor: request.wantsEmbeddedCursor, extendedInput: request.extendedInput
                            )
                        }
                    }
                    self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
                    self.reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
                }
            }
            if transition != nil {
                VirtualDisplayAndPowerManager.shared.enqueueDisplayAction(perform)
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: perform)
            }

        case let .fileOffer(offer):
            guard client.isAuthenticated else { return }
            client.files.begin(offer)

        case let .fileCancel(id):
            guard client.isAuthenticated else { return }
            client.files.cancel(id)

        case let .fileFinish(id):
            guard client.isAuthenticated else { return }
            client.files.finish(id)

        default:
            break
        }
    }

    // UDP 仅承载视频。未完成双向验证、对端版本不支持或 UDP 端口不可用时继续发 TCP。
    private func offerUDPIfNeeded(to client: ClientSession) {
        guard client.isAuthenticated, client.supportsUDP, client.streamRequest.tier != .idle,
              videoListener.isReady, client.udp == nil, client.retryUDPAfter <= .now(),
              clients[client.id] === client else { return }
        let id = UUID()
        client.udpRetry.resetBoundary()
        let codec = VideoDatagramCodec(sessionID: id, passcode: client.sessionPasscode,
                                       challenge: client.challengeNonce, clientID: client.clientDeviceId)
        client.udp = UDPVideoPublisher(
            id: id, codec: codec, queue: serverQueue, previousDiagnostics: client.previousDiagnostics,
            sendControl: { [weak client] message in client?.sendControl(.videoTransport(message)) },
            onFeedback: { [weak self] in self?.refreshGlobalBackpressureOnQueue() },
            onFallback: { [weak self, weak client] wasActive in
                guard let self, let client, client.udp?.id == id else { return }
                client.udpRetry.didFallBack(client.udp?.fallbackReason, at: .now())
                if let snapshot = client.udp?.diagnostics { client.previousDiagnostics = snapshot }
                client.udp = nil
                self.refreshGlobalBackpressureOnQueue()
                guard client.streamRequest.tier != .idle else { return }
                // 破损的引用链不能沿用。TCP 切换标记之后从新的同步帧开始。
                if wasActive {
                    client.needsKeyFrame = true
                    // 若触发回退的正好是大关键帧，发送路径会立即将它交给 TCP，无需再编码一张。
                    self.serverQueue.async { [weak self, weak client] in
                        guard let self, let client, self.clients[client.id] === client, client.needsKeyFrame,
                              client.streamRequest.tier != .idle else { return }
                        self.capturer.requestKeyFrame()
                    }
                }
                // 不在持续丢包的路径上反复切换。重试使用新的会话 ID 和密钥。
                self.scheduleUDPProbe(for: client, at: .now() + (wasActive ? 60 : 30))
            }
        )
        client.sendControl(.videoTransport(.offer(id: id, version: VideoTransportMessage.version)))
    }

    private func scheduleUDPProbe(for client: ClientSession, at deadline: DispatchTime) {
        client.retryUDPAfter = deadline
        serverQueue.asyncAfter(deadline: deadline) { [weak self, weak client] in
            guard let client, client.retryUDPAfter == deadline else { return }
            self?.offerUDPIfNeeded(to: client)
        }
    }

    // MARK: - Multi-Client Stream Arbitration & Backpressure

    private func onClientSetChangedOnQueue() {
        let authedClients = clients.values.filter(\.isAuthenticated)
        let names = authedClients.map(\.clientName)
        DispatchQueue.main.async {
            self.connectedClientNames = names
        }

        if authedClients.isEmpty {
            inputOwner.release(reset: inputInjector.resetAllInputState)
            privacyShieldVirtualActive = false
            manualPhysicalDisplayOverride = false
            didPromptScreenCaptureThisSession = false
            telemetryTimer?.cancel()
            telemetryTimer = nil
            if let token = clipboardToken {
                ClipboardSyncEngine.shared.unsubscribe(token)
                clipboardToken = nil
            }
        } else {
            ensureTelemetryTimerOnQueue()
            ensureClipboardSubscriptionOnQueue()
        }

        reconcileCaptureStreamOnQueue(forceKeyFrame: false)
    }

    private func reconcileCaptureStreamOnQueue(forceKeyFrame: Bool, forceRestart: Bool = false) {
        guard !emergencyPause else { return }
        let requests = clients.values.filter(\.isAuthenticated).map(\.streamRequest)
        let hasInteractiveRemoteViewers = requests.contains { $0.tier != .idle && $0.tier != .wallPreview }
        let hasAnyViewers = requests.contains { $0.tier != .idle }
        let hasScreenRecording = CGPreflightScreenCaptureAccess()
        let permissionChanged = (hasScreenRecording != lastObservedScreenRecordingGranted)
        lastObservedScreenRecordingGranted = hasScreenRecording

        if !hasAnyViewers || !hasScreenRecording {
            videoStartupStatus = nil
            if !hasAnyViewers { manualPhysicalDisplayOverride = false }
            pauseVideoOnQueue()
            VirtualDisplayAndPowerManager.shared.preventDisplayIdleSleep(false)
            if isSwitchingDisplay || VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive || privacyShieldVirtualActive {
                restoreLocalDisplaysOnQueue()
            } else {
                CurtainOverlayController.shared.setActive(false)
            }
            guard !hasScreenRecording else { return }
            if hasInteractiveRemoteViewers && !didPromptScreenCaptureThisSession {
                didPromptScreenCaptureThisSession = true
                PermissionsManager.shared.requestScreenCaptureAccessOncePerProcess()
            }
            if hasAnyViewers || permissionChanged {
                broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
            }
            return
        }

        guard !isSwitchingDisplay, videoStartupStatus?.failed != true else { return }
        if permissionChanged {
            didPromptScreenCaptureThisSession = false
            broadcastTelemetryOnQueue(currentTelemetrySnapshotOnQueue())
        }

        let manager = VirtualDisplayAndPowerManager.shared
        let usePrivacyVirtual = !manualPhysicalDisplayOverride && (
            AppSettings.shared.agentConfiguration.defaultPrivacyVirtualDisplay || manager.isVirtualDisplayActive
        )
        if displayRecovery.shouldWait(interactive: hasInteractiveRemoteViewers, privacyRequested: usePrivacyVirtual) {
            videoStartupStatus = VideoStartupStatus("物理屏尚未就绪，画面和控制已暂停。请检查远端显示器连接，恢复后将自动继续")
            return
        }

        if hasInteractiveRemoteViewers {
            if usePrivacyVirtual {
                // 使用虚拟显示器期间：物理显示器全程保持硬件黑屏休眠并锁定外部物理键鼠操作
                privacyShieldVirtualActive = true
                if !VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive {
                    activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: true, resetClientDisplaySelection: false)
                    return
                }
                manager.beginPrivacyIsolation()
                // 检查期间也遮住可能被镜像的虚拟屏，仍允许本机紧急解锁。
                CurtainOverlayController.shared.setActive(true, stealthPureBlack: true)
                if manager.privacyIsolation.blocksRemoteAccess {
                    isolationChangedOnQueue()
                    return
                }
                guard manager.privacyIsolation == .isolated else { return }
                isolationPaused = false
                manager.preventDisplayIdleSleep(true)
            } else {
                privacyShieldVirtualActive = false
                if !manualPhysicalDisplayOverride && VirtualDisplayAndPowerManager.shared.needsAutomaticVirtualDisplay() {
                    activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: true, resetClientDisplaySelection: false)
                    return
                }
            }
        } else {
            // 仅有主控台「屏幕墙」低帧率被动预览：异步恢复已离线隐藏的物理屏并解除外部键鼠禁控，仅在无头/合盖时保留虚拟屏兜底
            manualPhysicalDisplayOverride = false
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(false)
            if privacyShieldVirtualActive {
                pauseVideoOnQueue()
                restoreLocalDisplaysOnQueue()
                return
            }
            if CurtainOverlayController.shared.isActive {
                CurtainOverlayController.shared.setActive(false)
            }
            if VirtualDisplayAndPowerManager.shared.needsAutomaticVirtualDisplay() {
                activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: false, resetClientDisplaySelection: true)
                return
            }
        }

        let merged = StreamConfigRequest.merged(
            requests,
            fallbackDisplayID: VirtualDisplayAndPowerManager.shared.virtualDisplayID,
            forceKeyFrame: forceKeyFrame
        )
        let next = merged ?? StreamConfigRequest(tier: .idle)
        if forceRestart || !requestedCapture.hasSameCaptureParameters(as: next) {
            invalidateCapture()
        }
        requestedCapture = next
        // 断开或退订的客户端可能没有后续发送回调，必须立即移除其积压。
        refreshGlobalBackpressureOnQueue()
        if let merged {
            capturer.applyConfiguration(merged, forceRestartStream: forceRestart, captureEpoch: captureEpoch)
        } else {
            inputInjector.resetAllInputState()
            capturer.stopCapture()
        }
    }

    private func broadcastVideoPacket(_ packet: VideoPacket, displayID: UInt32, epoch: UInt64,
                                      displayTime: DispatchTime?) {
        // 零冗余一步直封为 WireFrame，省去 2 次整帧大内存分配与拷贝
        let frameData = packet.encodeDirectlyAsWireFrame()
        serverQueue.async { [weak self] in
            guard let self, self.activeVideoTier != .idle, self.captureEpoch == epoch,
                  !self.emergencyPause, !self.isSwitchingDisplay, !self.isolationPaused,
                  !VirtualDisplayAndPowerManager.shared.privacyIsolation.blocksRemoteAccess else { return }
            if self.activeCaptureDisplayID != displayID {
                guard packet.hasKeyFrameData else { self.capturer.requestKeyFrame(); return }
                for client in self.clients.values where client.inputTarget.ready { self.invalidateInput(client) }
                self.activeCaptureDisplayID = displayID
            }
            var someoneNeedsInitialKeyFrame = false
            for client in self.clients.values where client.isAuthenticated && client.streamRequest.tier != .idle {
                let sent = client.sendVideoRawFrame(frameData, isKeyFrame: packet.isKeyFrame, tier: self.activeVideoTier) { [weak self] in
                    self?.refreshGlobalBackpressureOnQueue()
                }
                if sent, !client.needsKeyFrame, client.supportsExtendedInput {
                    for id in client.feedback.match(displayTime: displayTime, now: .now()) {
                        client.sendControl(.inputFeedback(id: id, timestampUs: packet.timestampUs))
                    }
                }
                if sent, !client.needsKeyFrame, packet.hasKeyFrameData, client.udp == nil {
                    client.udpRetry.sentTCPSyncFrame(packet.timestampUs)
                }
                if sent, !client.needsKeyFrame, packet.hasKeyFrameData, client.streamRequest.tier != .wallPreview {
                    let conflict = client.inputTarget.conflict
                    client.inputTarget.observeKeyFrame(timestampUs: packet.timestampUs, displayID: displayID,
                        requested: client.streamRequest.displayID, needsReceipt: client.usesTransferProtocol)
                    if !conflict && client.inputTarget.conflict {
                        let message = "当前共享画面来自其他显示器，已暂停输入。请改选自动或当前共享屏幕"
                        client.sendControl(client.usesTransferProtocol ? .inputTarget(ready: false, message: message)
                                            : .adminActionResult(success: false, message: message))
                    }
                }
                if !sent {
                    someoneNeedsInitialKeyFrame = true
                }
            }
            self.refreshGlobalBackpressureOnQueue()
            if someoneNeedsInitialKeyFrame {
                self.capturer.requestKeyFrame()
            }
        }
    }

    private func refreshGlobalBackpressureOnQueue() {
        let byteLimit = activeVideoTier.maxInFlightBytesWatermark
        let frameLimit = activeVideoTier.maxInFlightFramesWatermark
        if activeVideoTier != .idle {
            var requestIDR = false
            for client in clients.values where client.deferredKeyFrame && client.isAuthenticated
                && client.streamRequest.tier != .idle && client.inFlightVideoFrames == 0
                && (client.udp?.inFlightFrames ?? 0) == 0 {
                client.deferredKeyFrame = false
                requestIDR = true
            }
            if requestIDR { capturer.requestKeyFrame() }
        }
        let canEncode = activeVideoTier != .idle && clients.values.allSatisfy { client in
            guard client.isAuthenticated, client.streamRequest.tier != .idle else { return true }
            let frames = client.inFlightVideoFrames + (client.udp?.inFlightFrames ?? 0)
            let bytes = client.inFlightVideoBytes + (client.udp?.inFlightBytes ?? 0)
            return frames < frameLimit && bytes < byteLimit && client.udp?.canAcceptFrameForEncoding != false
        }
        let resumed = backpressureLock.withLock {
            let changed = canEncode && !canEncodeVideoFrame
            canEncodeVideoFrame = canEncode
            return changed
        }
        if resumed { capturer.encodingCapacityAvailable() }
    }

    private func ensureTelemetryTimerOnQueue() {
        guard telemetryTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: serverQueue)
        t.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(300))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let snapshot = self.currentTelemetrySnapshotOnQueue()
            let previouslyGranted = self.lastObservedScreenRecordingGranted
            self.lastObservedScreenRecordingGranted = snapshot.screenRecordingGranted
            self.broadcastTelemetryOnQueue(snapshot)
            // 被控端授予屏幕录制权限后自动恢复虚拟屏挂载与视频采集，无需控制端重连
            if !previouslyGranted && snapshot.screenRecordingGranted {
                self.didPromptScreenCaptureThisSession = false
                self.reconcileCaptureStreamOnQueue(forceKeyFrame: true, forceRestart: true)
            } else if previouslyGranted && !snapshot.screenRecordingGranted {
                self.reconcileCaptureStreamOnQueue(forceKeyFrame: false, forceRestart: false)
            }
        }
        t.resume()
        telemetryTimer = t
    }

    private func ensureClipboardSubscriptionOnQueue() {
        guard clipboardToken == nil else { return }
        clipboardToken = ClipboardSyncEngine.shared.subscribe { [weak self] msg in
            self?.serverQueue.async {
                guard let self else { return }
                guard !self.emergencyPause else { return }
                for client in self.clients.values where client.canSyncClipboard {
                    if client.usesTransferProtocol {
                        client.clipboard.send(msg)
                    } else {
                        client.sendControl(.clipboardSync(msg))
                    }
                }
            }
        }
    }

    private func currentTelemetrySnapshotOnQueue() -> SystemTelemetry {
        let authedCount = clients.values.filter(\.isAuthenticated).count
        var telemetry = SystemMetricsAndShellService.shared.collectTelemetry(
            curtainActive: CurtainOverlayController.shared.isActive,
            activeControllers: authedCount,
            videoStartupStatus: emergencyPause ? VideoStartupStatus("被控端已紧急解锁，需在该 Mac 菜单栏允许恢复远程控制", failed: true) : videoStartupStatus
        )
        telemetry.transferVersion = 1
        telemetry.supportsExtendedInput = true
        telemetry.supportsOrderlyRestart = true
        telemetry.supportsShellCancellation = true
        telemetry.clipboardSyncEnabled = AppSettings.shared.agentConfiguration.clipboardSyncEnabled
        return telemetry
    }

    private func broadcastTelemetryOnQueue(_ telemetry: SystemTelemetry) {
        for client in clients.values where client.isAuthenticated {
            var snapshot = telemetry
            if client.streamRequest.tier != .idle {
                var diagnostics = client.udp?.diagnostics ?? client.previousDiagnostics
                if client.udp?.isActive != true {
                    diagnostics.ackMs = nil
                    diagnostics.queueMs = nil
                    diagnostics.inFlightFrames = client.inFlightVideoFrames
                    diagnostics.inFlightBytes = client.inFlightVideoBytes
                    diagnostics.queuedFrames = 0
                }
                diagnostics.encoding = capturer.encodingDiagnostics
                snapshot.videoSenderDiagnostics = diagnostics
            }
            client.sendControl(.telemetryUpdate(snapshot))
        }
    }
}

// MARK: - Per-Client Connection Wrapper

final class ClientSession: @unchecked Sendable {
    let id: UUID
    let connection: NWConnection
    let challengeNonce: String
    let queue: DispatchQueue

    private(set) var isAuthenticated = false
    private(set) var sessionPasscode = ""
    private(set) var rejecting = false
    private var authenticationTimer: DispatchSourceTimer?
    let source: String
    var clientDeviceId: String = ""
    var clientName: String = "未知控制端"
    var streamRequest = StreamConfigRequest(tier: .idle)
    var needsKeyFrame = true
    var deferredKeyFrame = false
    var hasSentKeyFrame = false
    var inputTarget = InputTarget()
    var feedback = InputFeedbackFence()
    var supportsExtendedInput = false
    private(set) var busyNotified = false
    var isInteractive: Bool { isAuthenticated && streamRequest.tier != .idle && streamRequest.tier != .wallPreview }

    func setBusy(_ busy: Bool) {
        guard busyNotified != busy else { return }
        busyNotified = busy
        if supportsExtendedInput {
            sendControl(.inputBusy(busy))
        } else if busy {
            sendControl(.adminActionResult(success: false, message: "其他主控正在操作，请稍后重试"))
        }
    }

    var usesTransferProtocol = false
    var clipboardEnabled = true
    var canSyncClipboard: Bool {
        isAuthenticated && clipboardEnabled && streamRequest.tier != .idle && streamRequest.tier != .wallPreview
            && AppSettings.shared.agentConfiguration.clipboardSyncEnabled && clientDeviceId != AppSettings.shared.deviceId
    }
    lazy var clipboard = ClipboardTransfer(queue: queue) { [weak self] envelope in
        self?.sendControl(envelope)
    }
    var supportsUDP = false
    var udp: UDPVideoPublisher?
    var previousDiagnostics = VideoSenderDiagnostics()
    var retryUDPAfter = DispatchTime.now()
    var udpRetry = UDPVideoRetry()

    var onFrame: ((ClientSession, WireFrame) -> Void)?
    var onDisconnect: ((UUID) -> Void)?

    private let decoder = WireFrameDecoder()
    private var isClosed = false
    private(set) var inFlightVideoFrames = 0
    private(set) var inFlightVideoBytes = 0
    lazy var files = IncomingFileReceiver(queue: queue) { [weak self] status in
        self?.sendControl(.fileStatus(status))
    }

    init(id: UUID, connection: NWConnection, challengeNonce: String, queue: DispatchQueue) {
        self.id = id
        self.connection = connection
        self.source = ConnectionAdmission.source(of: connection.endpoint)
        self.challengeNonce = challengeNonce
        self.queue = queue
    }

    private var commands: [UUID: Task<Void, Never>] = [:]

    func execute(_ request: ShellCommandRequest) {
        let id = request.requestId
        guard commands[id] == nil else { return }
        guard commands.count < 8 else {
            sendControl(.shellResponse(ShellCommandResponse(requestId: id, exitCode: -1, stdout: "",
                                                            stderr: "运行中的任务过多", durationMs: 0)))
            return
        }
        commands[id] = Task { [weak self] in
            let response = await SystemMetricsAndShellService.shared.executeShell(request)
            self?.queue.async { [weak self] in
                guard let self, self.commands.removeValue(forKey: id) != nil else { return }
                self.sendControl(.shellResponse(response))
            }
        }
    }

    func cancelCommand(_ id: UUID) { commands[id]?.cancel() }
    func cancelCommands() { for task in commands.values { task.cancel() } }

    func didAuthenticate(passcode: String) {
        authenticationTimer?.cancel()
        authenticationTimer = nil
        sessionPasscode = passcode
        isAuthenticated = true
    }

    func reject(_ reason: String) {
        rejecting = true
        sendControl(.authResult(accepted: false, reason: reason, telemetry: nil))
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.close() }
    }

    func start(authenticationTimeout: TimeInterval = ConnectionAdmission.authenticationTimeout) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + authenticationTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isAuthenticated else { return }
            self.close()
        }
        authenticationTimer = timer
        timer.resume()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    func close(notify: Bool = true) {
        guard !isClosed else { return }
        isClosed = true
        authenticationTimer?.cancel()
        authenticationTimer = nil
        sessionPasscode = ""
        cancelCommands()
        udp?.stop()
        udp = nil
        clipboard.reset()
        files.cancelAll()
        connection.cancel()
        if notify { onDisconnect?(id) }
        onDisconnect = nil
        onFrame = nil
    }

    func sendControl(_ envelope: ControlEnvelope) {
        guard !isClosed, let frame = try? envelope.encodeFrame() else { return }
        connection.send(content: frame.encode(), completion: .contentProcessed { _ in })
    }

    /// 保持每个订阅者的参考链。UDP 仅切分视频载荷，TCP 复用已有的完整封包。
    func sendVideoRawFrame(_ encodedFrame: Data, isKeyFrame: Bool, tier: StreamQualityTier,
                           onFlightComplete: @escaping () -> Void) -> Bool {
        guard !isClosed else { return true }
        // 配置变更或回退时已经请求了 IDR，不对每个过渡帧重复发起请求。
        if needsKeyFrame && !isKeyFrame { return true }
        // 仅当某客户端极端断网积压超过 30 帧（约 1 秒死连接）时才做紧急保护丢弃
        if !isKeyFrame && inFlightVideoFrames >= 30 {
            needsKeyFrame = true
            return false
        }
        if let udp, udp.isActive {
            if udp.send(encodedFrame.dropFirst(WireFrame.headerSize), tier: tier) {
                if isKeyFrame { didSendKeyFrame() }
                return true
            }
            if udp.isActive {
                // 已经进编码器的尾帧仍可能碰到硬上限。保持 UDP，排空后补一帧新的 IDR。
                needsKeyFrame = true
                deferredKeyFrame = true
                return true
            }
            // 真正的回退已通知对端。当前关键帧可直接交 TCP，P 帧必须等待新关键帧。
            guard isKeyFrame else { return true }
        }
        if isKeyFrame { didSendKeyFrame() }
        let byteCount = encodedFrame.count
        inFlightVideoFrames += 1
        inFlightVideoBytes += byteCount
        connection.send(content: encodedFrame, completion: .contentProcessed { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.inFlightVideoFrames = max(0, self.inFlightVideoFrames - 1)
                self.inFlightVideoBytes = max(0, self.inFlightVideoBytes - byteCount)
                onFlightComplete()
            }
        })
        return true
    }

    private func didSendKeyFrame() {
        needsKeyFrame = false
        deferredKeyFrame = false
        hasSentKeyFrame = true
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] content, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let data = content, !data.isEmpty {
                do {
                    let limit = self.isAuthenticated ? WireFrame.maxPayloadSize : ConnectionAdmission.handshakeBytes
                    let frames = try self.decoder.feed(data, payloadLimit: limit)
                    for frame in frames {
                        self.onFrame?(self, frame)
                        if self.isClosed || self.rejecting { return }
                    }
                } catch {
                    self.close()
                    return
                }
            }

            if isComplete || error != nil {
                self.close()
                return
            }

            self.receiveLoop()
        }
    }
}
