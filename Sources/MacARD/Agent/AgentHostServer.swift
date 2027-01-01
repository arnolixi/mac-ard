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
    @Published public private(set) var locallyPaused = false

    private static let serverQueueKey = DispatchSpecificKey<UInt8>()
    private let serverQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.macard.agent.server", qos: .userInteractive)
        q.setSpecific(key: serverQueueKey, value: 1)
        return q
    }()
    private var listener: NWListener?
    private var clients: [UUID: ClientSession] = [:]
    private lazy var videoListener = UDPVideoListener(queue: serverQueue) { [weak self] id in
        self?.clients.values.first { $0.isAuthenticated && $0.udp?.id == id }?.udp
    }
    private var telemetryTimer: DispatchSourceTimer?
    private var clipboardToken: UUID?

    private let capturer = AdaptiveScreenCapturer()
    private let inputInjector = InputInjector()
    private var activeCaptureDisplayID: UInt32?
    private var requestedCaptureDisplayID: UInt32?
    private var captureEpoch: UInt64 = 0
    private var inputOwner = RemoteInputOwner()
    private var emergencyPause = false
    private var displayTransitionID: UUID?
    private var isSwitchingDisplay: Bool { displayTransitionID != nil }
    private var videoStartupStatus: VideoStartupStatus?
    private var restoringDisplays = false
    private var privacyShieldVirtualActive = false
    private var manualPhysicalDisplayOverride = false
    private var activeVideoTier: StreamQualityTier = .idle
    private var lastObservedScreenRecordingGranted: Bool = CGPreflightScreenCaptureAccess()
    private var didPromptScreenCaptureThisSession: Bool = false
    private let backpressureLock = NSLock()
    private var canEncodeVideoFrame = false

    private init() {
        capturer.onStartupStatus = { [weak self] status in
            self?.serverQueue.async { [weak self] in
                guard let self, self.activeVideoTier != .idle, !self.isSwitchingDisplay else { return }
                if let status, status.failed {
                    self.failVideoStartup(status)
                } else {
                    // 进度由周期遥测带回，避免为每个快速阶段重新枚举显示模式。
                    self.videoStartupStatus = status
                }
            }
        }
        capturer.onVideoPacket = { [weak self] packet, displayID, epoch in
            self?.broadcastVideoPacket(packet, displayID: displayID, epoch: epoch)
        }
        capturer.canAcceptFrameForEncoding = { [weak self] in
            guard let self else { return true }
            return self.backpressureLock.withLock { self.canEncodeVideoFrame }
        }
        capturer.onPhysicalDisplayUnavailable = { [weak self] in
            self?.handlePhysicalDisplayUnavailable()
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

    private func invalidateInput(_ client: ClientSession) {
        inputOwner.release(client.id, reset: inputInjector.resetAllInputState)
        client.inputTarget = InputTarget()
        if client.usesTransferProtocol {
            client.sendControl(.inputTarget(ready: false, message: nil))
        }
    }

    private func invalidateCapture() {
        captureEpoch &+= 1
        activeCaptureDisplayID = nil
        for client in clients.values {
            invalidateInput(client)
            client.needsKeyFrame = true
            client.hasSentKeyFrame = false
            client.deferredKeyFrame = false
        }
    }

    private func pauseVideoOnQueue() {
        activeVideoTier = .idle
        requestedCaptureDisplayID = nil
        invalidateCapture()
        refreshGlobalBackpressureOnQueue()
        capturer.stopCapture()
    }

    /// 挂载和卸载在同一拓扑队列执行。即使尚未发布虚拟屏 ID，退订也必须排队恢复。
    private func restoreLocalDisplaysOnQueue() {
        guard !restoringDisplays else { return }
        let transition = UUID()
        displayTransitionID = transition
        restoringDisplays = true
        privacyShieldVirtualActive = false
        VirtualDisplayAndPowerManager.shared.preventDisplayIdleSleep(false)
        VirtualDisplayAndPowerManager.shared.disableVirtualDisplayAsync(reporting: { [weak self] restored in
            CurtainOverlayController.shared.setActive(false)
            self?.serverQueue.async { [weak self] in
                guard let self, self.displayTransitionID == transition else { return }
                self.displayTransitionID = nil
                self.restoringDisplays = false
                if !restored {
                    self.videoStartupStatus = VideoStartupStatus(
                        self.emergencyPause ? "本机已紧急解锁，部分物理屏尚未恢复" : "部分物理屏尚未恢复，请检查远端显示器后重试",
                        failed: true)
                }
                guard self.clients.values.contains(where: { $0.isAuthenticated && $0.streamRequest.tier != .idle }) else { return }
                if self.manualPhysicalDisplayOverride && self.videoStartupStatus?.failed != true {
                    VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(true)
                }
                self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
                self.reconcileCaptureStreamOnQueue(forceKeyFrame: true)
            }
        })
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
            DispatchQueue.main.async { self.locallyPaused = true }
            self.manualPhysicalDisplayOverride = true
            self.videoStartupStatus = VideoStartupStatus("被控端已紧急解锁，需在该 Mac 菜单栏允许恢复远程控制", failed: true)
            self.pauseVideoOnQueue()
            for client in self.clients.values {
                client.clipboard.reset()
                client.closeAllFileHandles(error: "本机已紧急解锁")
            }
            self.broadcastTelemetryOnQueue(self.currentTelemetrySnapshotOnQueue())
            self.restoreLocalDisplaysOnQueue()
        }
    }

    /// 只能由本机菜单解除。重连、刷新、旧的异步挂载结果都不能解除紧急暂停。
    public func resumeAfterLocalUnlock() {
        guard locallyPaused else { return }
        CurtainOverlayController.shared.allowRemoteCurtainAgain()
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
    private func handlePhysicalDisplayUnavailable() {
        serverQueue.async { [weak self] in
            guard let self, !self.isSwitchingDisplay, !self.emergencyPause, !self.manualPhysicalDisplayOverride,
                  self.activeVideoTier != .idle else { return }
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
                            preferHEVC: request.preferHEVC, forceKeyFrame: true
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
            self?.stopOnQueue()
        }
    }

    /// 进程退出时同步停止被控服务并恢复物理显示器拓扑，确保虚拟屏镜像无残留
    public func stopSynchronously() {
        if DispatchQueue.getSpecific(key: Self.serverQueueKey) != nil {
            stopOnQueue()
        } else {
            serverQueue.sync {
                self.stopOnQueue()
            }
        }
    }

    public func disconnectAllClients() {
        serverQueue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values {
                client.close()
            }
            self.clients.removeAll()
            self.onClientSetChangedOnQueue()
        }
    }

    // MARK: - Server Lifecycle

    private func startOnQueue(port: UInt16) {
        if isListening, activePort == port, listener != nil {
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
                DispatchQueue.main.async {
                    self.isListening = false
                    self.lastError = err.localizedDescription
                }
            case .cancelled:
                DispatchQueue.main.async {
                    self.isListening = false
                }
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnectionOnQueue(conn)
        }

        listener = newListener
        newListener.start(queue: serverQueue)
        VirtualDisplayAndPowerManager.shared.setPreventSystemIdleSleep(true)
    }

    private func stopOnQueue() {
        telemetryTimer?.cancel()
        telemetryTimer = nil

        if let token = clipboardToken {
            ClipboardSyncEngine.shared.unsubscribe(token)
            clipboardToken = nil
        }

        for client in clients.values {
            client.close()
        }
        clients.removeAll()
        requestedCaptureDisplayID = nil
        invalidateCapture()
        displayTransitionID = nil
        restoringDisplays = false
        videoStartupStatus = nil
        privacyShieldVirtualActive = false
        manualPhysicalDisplayOverride = false
        didPromptScreenCaptureThisSession = false
        activeVideoTier = .idle
        refreshGlobalBackpressureOnQueue()

        videoListener.stop()
        listener?.cancel()
        listener = nil

        capturer.stopCapture()
        inputInjector.resetAllInputState()
        VirtualDisplayAndPowerManager.shared.disableVirtualDisplay()
        CurtainOverlayController.shared.setActive(false)
        VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(false)
        VirtualDisplayAndPowerManager.shared.setPreventSystemIdleSleep(false)
        DisplayHiDPIManager.shared.restoreInitialModesIfNeeded()

        DispatchQueue.main.async {
            self.isListening = false
            self.connectedClientNames = []
        }
    }

    // MARK: - Client Session Handling

    private func acceptConnectionOnQueue(_ connection: NWConnection) {
        let sessionId = UUID()
        let nonce = AuthCrypto.generateNonce()
        let session = ClientSession(id: sessionId, connection: connection, challengeNonce: nonce, queue: serverQueue)

        session.onFrame = { [weak self] client, frame in
            self?.handleClientFrameOnQueue(client: client, frame: frame)
        }
        session.onDisconnect = { [weak self] id in
            guard let self else { return }
            self.inputOwner.release(id, reset: self.inputInjector.resetAllInputState)
            self.clients.removeValue(forKey: id)
            self.onClientSetChangedOnQueue()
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
        switch frame.channel {
        case .control:
            guard let envelope = try? ControlEnvelope.decode(from: frame.payload) else { return }
            handleControlEnvelopeOnQueue(client: client, envelope: envelope)

        case .input:
            guard client.isAuthenticated, client.streamRequest.tier != .idle, client.streamRequest.tier != .wallPreview,
                  !emergencyPause, !isSwitchingDisplay, activeVideoTier != .idle, client.inputTarget.ready,
                  let displayID = activeCaptureDisplayID, client.hasSentKeyFrame,
                  let packet = InputPacket.deserialize(frame.payload),
                  inputOwner.accept(packet, from: client.id, reset: inputInjector.resetAllInputState) else { return }
            inputInjector.inject(packet, targetDisplayID: displayID)

        case .fileChunk:
            guard client.isAuthenticated else { return }
            guard let chunk = FileChunkPacket.deserialize(frame.payload) else { return }
            client.writeIncomingFileChunk(chunk)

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
            case .adminAction, .setDisplayMode:
                client.sendControl(.adminActionResult(success: false, message: "本机已紧急解锁，远程操作已暂停"))
                return
            default: return
            }
        }
        switch envelope {
        case let .authResponse(clientDeviceId, clientName, hmacHex):
            guard !client.isAuthenticated else { return }
            // 服务端硬性拒绝自己连接自己
            if clientDeviceId == AppSettings.shared.deviceId {
                client.sendControl(.authResult(accepted: false, reason: "已禁止连接本机自身", telemetry: nil))
                serverQueue.asyncAfter(deadline: .now() + 0.1) {
                    client.close()
                }
                return
            }
            let ok = AuthCrypto.verifyResponse(
                expectedPasscode: AppSettings.shared.accessPasscode,
                nonce: client.challengeNonce,
                clientDeviceId: clientDeviceId,
                responseHex: hmacHex
            )
            if ok {
                client.isAuthenticated = true
                client.clientDeviceId = clientDeviceId
                client.clientName = clientName
                onClientSetChangedOnQueue()
                let telemetry = currentTelemetrySnapshotOnQueue()
                client.sendControl(.authResult(accepted: true, reason: nil, telemetry: telemetry))
            } else {
                client.sendControl(.authResult(accepted: false, reason: "访问配对码错误", telemetry: nil))
                serverQueue.asyncAfter(deadline: .now() + 0.2) {
                    client.close()
                }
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
                client.udp?.fallback()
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
            guard client.isAuthenticated, client.hasSentKeyFrame, client.inputTarget.confirm(timestampUs) else { return }
            client.sendControl(.inputTarget(ready: true, message: nil))

        case .releaseInput:
            guard client.isAuthenticated else { return }
            inputOwner.release(client.id, reset: inputInjector.resetAllInputState)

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
            guard !isSwitchingDisplay, videoStartupStatus?.failed != true else { return }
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

        case let .shellRequest(req):
            guard client.isAuthenticated else { return }
            let clientId = client.id
            Task { [weak self] in
                let res = await SystemMetricsAndShellService.shared.executeShell(req)
                self?.serverQueue.async { [weak self] in
                    self?.clients[clientId]?.sendControl(.shellResponse(res))
                }
            }

        case let .adminAction(req):
            guard client.isAuthenticated else { return }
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
                                preferHEVC: request.preferHEVC, forceKeyFrame: true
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
            if let err = client.beginIncomingFile(offer) {
                client.sendControl(.fileStatus(FileTransferStatus(
                    transferId: offer.transferId,
                    finished: true,
                    savedPath: nil,
                    errorMessage: err
                )))
            } else {
                client.sendControl(.fileStatus(FileTransferStatus(transferId: offer.transferId, finished: false)))
            }

        case let .fileCancel(id):
            guard client.isAuthenticated else { return }
            client.cancelIncomingFile(id)

        case let .fileFinish(transferId):
            guard client.isAuthenticated else { return }
            let status = client.finishIncomingFile(transferId: transferId)
            client.sendControl(.fileStatus(status))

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
        let codec = VideoDatagramCodec(sessionID: id, passcode: AppSettings.shared.accessPasscode,
                                       challenge: client.challengeNonce, clientID: client.clientDeviceId)
        client.udp = UDPVideoPublisher(
            id: id, codec: codec, queue: serverQueue,
            sendControl: { [weak client] message in client?.sendControl(.videoTransport(message)) },
            onFeedback: { [weak self] in self?.refreshGlobalBackpressureOnQueue() },
            onFallback: { [weak self, weak client] wasActive in
                guard let self, let client, client.udp?.id == id else { return }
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
                client.retryUDPAfter = .now() + (wasActive ? 60 : 30)
                self.serverQueue.asyncAfter(deadline: client.retryUDPAfter) { [weak self, weak client] in
                    if let client { self?.offerUDPIfNeeded(to: client) }
                }
            }
        )
        client.sendControl(.videoTransport(.offer(id: id, version: VideoTransportMessage.version)))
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

        if hasInteractiveRemoteViewers {
            let usePrivacyVirtual = !manualPhysicalDisplayOverride && (AppSettings.shared.defaultPrivacyVirtualDisplay
                || VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive)
            if usePrivacyVirtual {
                // 使用虚拟显示器期间：物理显示器全程保持硬件黑屏休眠并锁定外部物理键鼠操作
                privacyShieldVirtualActive = true
                if !VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive {
                    activateVirtualDisplayNonBlockingOnQueue(applyPrivacyShield: true, resetClientDisplaySelection: false)
                    return
                }
                VirtualDisplayAndPowerManager.shared.preventDisplayIdleSleep(true)
                // 虚拟屏已就绪后再确保物理屏背光归零与外部输入锁定生效
                CurtainOverlayController.shared.setActive(true, stealthPureBlack: true)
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
        if forceRestart || requestedCaptureDisplayID != merged?.displayID || activeVideoTier != merged?.tier {
            invalidateCapture()
        }
        requestedCaptureDisplayID = merged?.displayID
        activeVideoTier = merged?.tier ?? .idle
        // 断开或退订的客户端可能没有后续发送回调，必须立即移除其积压。
        refreshGlobalBackpressureOnQueue()
        if let merged {
            capturer.applyConfiguration(merged, forceRestartStream: forceRestart, captureEpoch: captureEpoch)
        } else {
            inputInjector.resetAllInputState()
            capturer.stopCapture()
        }
    }

    private func broadcastVideoPacket(_ packet: VideoPacket, displayID: UInt32, epoch: UInt64) {
        // 零冗余一步直封为 WireFrame，省去 2 次整帧大内存分配与拷贝
        let frameData = packet.encodeDirectlyAsWireFrame()
        serverQueue.async { [weak self] in
            guard let self, self.activeVideoTier != .idle, self.captureEpoch == epoch,
                  !self.emergencyPause, !self.isSwitchingDisplay else { return }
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
        backpressureLock.withLock { canEncodeVideoFrame = canEncode }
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
        telemetry.clipboardSyncEnabled = AppSettings.shared.clipboardSyncEnabled
        return telemetry
    }

    private func broadcastTelemetryOnQueue(_ telemetry: SystemTelemetry) {
        for client in clients.values where client.isAuthenticated {
            client.sendControl(.telemetryUpdate(telemetry))
        }
    }
}

// MARK: - Per-Client Connection Wrapper

private final class ClientSession {
    let id: UUID
    let connection: NWConnection
    let challengeNonce: String
    let queue: DispatchQueue

    var isAuthenticated = false
    var clientDeviceId: String = ""
    var clientName: String = "未知控制端"
    var streamRequest = StreamConfigRequest(tier: .idle)
    var needsKeyFrame = true
    var deferredKeyFrame = false
    var hasSentKeyFrame = false
    var inputTarget = InputTarget()
    var usesTransferProtocol = false
    var clipboardEnabled = true
    var canSyncClipboard: Bool {
        isAuthenticated && clipboardEnabled && streamRequest.tier != .idle && streamRequest.tier != .wallPreview
            && AppSettings.shared.clipboardSyncEnabled && clientDeviceId != AppSettings.shared.deviceId
    }
    lazy var clipboard = ClipboardTransfer(queue: queue) { [weak self] envelope in
        self?.sendControl(envelope)
    }
    var supportsUDP = false
    var udp: UDPVideoPublisher?
    var retryUDPAfter = DispatchTime.now()

    var onFrame: ((ClientSession, WireFrame) -> Void)?
    var onDisconnect: ((UUID) -> Void)?

    private let decoder = WireFrameDecoder()
    private var isClosed = false
    private(set) var inFlightVideoFrames = 0
    private(set) var inFlightVideoBytes = 0
    private static let maxAllowedFileBytes: Int64 = 16 * 1024 * 1024 * 1024 // 16 GB 单文件保护上限
    private var incomingFiles: [UUID: IncomingFileContext] = [:]

    private struct IncomingFileContext {
        let fileURL: URL
        let handle: FileHandle
        let expectedBytes: Int64
        var receivedBytes: Int64 = 0
        let timeout: DispatchSourceTimer
    }

    init(id: UUID, connection: NWConnection, challengeNonce: String, queue: DispatchQueue) {
        self.id = id
        self.connection = connection
        self.challengeNonce = challengeNonce
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.cleanupAndNotify()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        udp?.stop()
        udp = nil
        clipboard.reset()
        closeAllFileHandles()
        connection.cancel()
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

    // MARK: - Streaming File Receiver

    func beginIncomingFile(_ offer: FileTransferOffer) -> String? {
        guard incomingFiles[offer.transferId] == nil, incomingFiles.count < 8 else {
            return "文件正在接收或并发任务过多"
        }
        guard offer.totalBytes >= 0, offer.totalBytes <= Self.maxAllowedFileBytes else {
            return "文件大小非法或超过上限"
        }
        guard let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            return "无法定位被控端 Downloads 目录"
        }
        let cleanName = URL(fileURLWithPath: offer.fileName).lastPathComponent
        let safeName = cleanName.isEmpty ? "RemoteFile_\(Int(Date().timeIntervalSince1970))" : cleanName
        var destURL = downloadsDir.appendingPathComponent(safeName)

        // 自动避免覆盖同名文件
        let ext = destURL.pathExtension
        let stem = destURL.deletingPathExtension().lastPathComponent
        var suffix = 1
        while FileManager.default.fileExists(atPath: destURL.path) {
            let candidate = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
            destURL = downloadsDir.appendingPathComponent(candidate)
            suffix += 1
        }

        do {
            try Data().write(to: destURL, options: .withoutOverwriting)
        } catch {
            return "无法创建接收文件: \(error.localizedDescription)"
        }
        guard let handle = try? FileHandle(forWritingTo: destURL) else {
            try? FileManager.default.removeItem(at: destURL)
            return "无法创建接收文件: \(destURL.lastPathComponent)"
        }
        let timeout = DispatchSource.makeTimerSource(queue: queue)
        timeout.setEventHandler { [weak self] in
            self?.cancelIncomingFile(offer.transferId, error: "接收文件超时")
        }
        timeout.schedule(deadline: .now() + 30)
        timeout.resume()
        incomingFiles[offer.transferId] = IncomingFileContext(
            fileURL: destURL,
            handle: handle,
            expectedBytes: offer.totalBytes, timeout: timeout
        )
        return nil
    }

    func cancelIncomingFile(_ id: UUID, error: String? = nil) {
        guard let ctx = incomingFiles.removeValue(forKey: id) else { return }
        ctx.timeout.cancel()
        try? ctx.handle.close()
        try? FileManager.default.removeItem(at: ctx.fileURL)
        if let error {
            sendControl(.fileStatus(FileTransferStatus(transferId: id, finished: true, errorMessage: error)))
        }
    }

    func writeIncomingFileChunk(_ chunk: FileChunkPacket) {
        guard var ctx = incomingFiles[chunk.transferId] else { return }
        let nextTotal = ctx.receivedBytes + Int64(chunk.data.count)
        guard !chunk.data.isEmpty, nextTotal <= ctx.expectedBytes else {
            cancelIncomingFile(chunk.transferId, error: "接收字节数与文件声明大小不符")
            return
        }
        do {
            try ctx.handle.write(contentsOf: chunk.data)
            ctx.receivedBytes = nextTotal
            ctx.timeout.schedule(deadline: .now() + 30)
            incomingFiles[chunk.transferId] = ctx
        } catch {
            cancelIncomingFile(chunk.transferId, error: "写入磁盘失败: \(error.localizedDescription)")
        }
    }

    func finishIncomingFile(transferId: UUID) -> FileTransferStatus {
        guard let ctx = incomingFiles.removeValue(forKey: transferId) else {
            return FileTransferStatus(transferId: transferId, finished: true, savedPath: nil, errorMessage: "未找到传输上下文")
        }
        ctx.timeout.cancel()
        if ctx.receivedBytes != ctx.expectedBytes {
            try? ctx.handle.close()
            try? FileManager.default.removeItem(at: ctx.fileURL)
            return FileTransferStatus(
                transferId: transferId,
                finished: true,
                savedPath: nil,
                errorMessage: "文件校验不完整 (\(ctx.receivedBytes)/\(ctx.expectedBytes) 字节)"
            )
        }
        do {
            try ctx.handle.synchronize()
            try ctx.handle.close()
            return FileTransferStatus(transferId: transferId, finished: true, savedPath: ctx.fileURL.path, errorMessage: nil)
        } catch {
            try? ctx.handle.close()
            try? FileManager.default.removeItem(at: ctx.fileURL)
            return FileTransferStatus(transferId: transferId, finished: true, savedPath: nil, errorMessage: error.localizedDescription)
        }
    }

    func closeAllFileHandles(error: String? = nil) {
        for id in Array(incomingFiles.keys) { cancelIncomingFile(id, error: error) }
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] content, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let data = content, !data.isEmpty {
                do {
                    let frames = try self.decoder.feed(data)
                    for frame in frames {
                        self.onFrame?(self, frame)
                    }
                } catch {
                    self.cleanupAndNotify()
                    return
                }
            }

            if isComplete || error != nil {
                self.cleanupAndNotify()
                return
            }

            self.receiveLoop()
        }
    }

    private func cleanupAndNotify() {
        guard !isClosed else { return }
        isClosed = true
        udp?.stop()
        udp = nil
        clipboard.reset()
        closeAllFileHandles()
        connection.cancel()
        onDisconnect?(id)
    }
}
