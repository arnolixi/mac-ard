import ARDCore
import Combine
import Foundation
import Network

/// 手动保存的远程服务器条目（支持跨网段/公网 IP 或域名直连）
public struct SavedManualHost: Codable, Hashable, Identifiable {
    public var id: String { "\(host):\(port)" }
    public var alias: String
    public var host: String
    public var port: UInt16
    public var savedPasscode: String

    public init(alias: String, host: String, port: UInt16, savedPasscode: String = "") {
        self.alias = alias
        self.host = host
        self.port = port
        self.savedPasscode = savedPasscode
    }
}

/// 单台远程（或本机回环）Mac 会话模型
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
    @Published public var isLocalMachine: Bool
    @Published public var isBonjourDiscovered: Bool
    @Published public var manualHostPort: (String, UInt16)?

    @Published public private(set) var state: ConnectionState = .disconnected
    @Published public private(set) var telemetry: SystemTelemetry?
    @Published public private(set) var currentMbps: Double = 0.0
    @Published public private(set) var pingRTTMs: Int = 0
    @Published public private(set) var activeVideoCodec: VideoCodecKind = .hevc
    @Published public private(set) var activeEncodedResolution: String = "-"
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

    public let videoFeed = VideoFrameBroadcaster()

    private var endpoint: NWEndpoint
    private let ioQueue = DispatchQueue(label: "com.macard.client.peer", qos: .userInteractive)
    private var connection: NWConnection?
    private let decoder = WireFrameDecoder()
    private var pingTimer: DispatchSourceTimer?
    private var rxBytesAccumulator: Int = 0
    private var clipboardSubId: UUID?

    // 订阅状态合并：屏幕墙预览 vs 独立高清远控窗
    private var wallPreviewSubscribed = false
    private var remoteWindowSubscribed = false
    private var hasAppliedPreferredResolution = false
    private var userInitiatedDisconnect = false
    private var hasAuthenticatedOnce = false
    private var autoReconnectAttempts = 0
    private var autoReconnectWorkItem: DispatchWorkItem?
    private var remoteWindowTier: StreamQualityTier = AppSettings.shared.defaultQualityTier
    private var remoteWindowDisplayID: UInt32?
    private var remoteWindowViewportPixels: CGSize = .zero
    private var viewportDebounceWorkItem: DispatchWorkItem?

    private var pendingShellCallbacks: [UUID: (ShellCommandResponse) -> Void] = [:]
    private var pendingFileCallbacks: [UUID: (FileTransferStatus) -> Void] = [:]

    public init(
        id: String,
        displayName: String,
        subtitle: String,
        endpoint: NWEndpoint,
        isLocalMachine: Bool,
        isBonjourDiscovered: Bool,
        manualHostPort: (String, UInt16)? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.endpoint = endpoint
        self.isLocalMachine = isLocalMachine
        self.isBonjourDiscovered = isBonjourDiscovered
        self.manualHostPort = manualHostPort

        let savedKey = "macard.passcode.\(id)"
        if isLocalMachine {
            self.passcodeInput = AppSettings.shared.accessPasscode
        } else {
            self.passcodeInput = UserDefaults.standard.string(forKey: savedKey) ?? ""
        }
        self.preferredResolution = AppSettings.shared.preferredResolution(for: id)

        self.videoFeed.onNeedsKeyFrame = { [weak self] in
            self?.requestKeyFrame()
        }
    }

    public func updateEndpoint(_ newEndpoint: NWEndpoint, name: String, sub: String) {
        self.endpoint = newEndpoint
        self.displayName = name
        self.subtitle = sub
    }

    // MARK: - Connection Lifecycle

    public func connect(passcodeOverride: String? = nil) {
        if let override = passcodeOverride, !override.isEmpty {
            passcodeInput = override
        } else if isLocalMachine {
            passcodeInput = AppSettings.shared.accessPasscode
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
        state = .connecting
        let ep = endpoint
        let pin = passcodeInput.trimmingCharacters(in: .whitespaces)

        ioQueue.async { [weak self] in
            self?.startConnectionOnQueue(endpoint: ep, passcode: pin)
        }
    }

    public func disconnect() {
        userInitiatedDisconnect = true
        autoReconnectWorkItem?.cancel()
        autoReconnectWorkItem = nil
        ioQueue.async { [weak self] in
            self?.teardownOnQueue(newState: .disconnected)
        }
    }

    // MARK: - Adaptive Stream Subscription (Wall vs Remote Window)

    public func setWallPreviewSubscribed(_ subscribed: Bool) {
        wallPreviewSubscribed = subscribed
        syncStreamConfig()
    }

    public func setRemoteWindowActive(
        _ active: Bool,
        tier: StreamQualityTier? = nil,
        displayID: UInt32? = nil,
        viewportPixels: CGSize? = nil
    ) {
        let switchedDisplay = (displayID != nil && displayID != remoteWindowDisplayID)
        if active && (!remoteWindowSubscribed || switchedDisplay) {
            hasAppliedPreferredResolution = false
        }
        remoteWindowSubscribed = active
        if let tier { remoteWindowTier = tier }
        if let displayID { remoteWindowDisplayID = displayID }
        if let viewportPixels { remoteWindowViewportPixels = viewportPixels }

        updateClipboardBinding(remoteWindowActive: active)
        syncStreamConfig(forceKeyFrame: active)
        if active {
            applyPreferredResolutionIfNeeded()
        }
    }

    /// 计算该主机实际生效的默认连接分辨率（单机绑定优先；若未单独指定，则远程主机回退至全局默认）
    public var effectivePreferredResolution: PreferredResolutionSpec? {
        if let hostSpecific = preferredResolution {
            return hostSpecific
        }
        return isLocalMachine ? nil : AppSettings.shared.globalDefaultResolution
    }

    /// 打开远控窗口建立会话后，自动将远程显示器切换至用户设定的默认分辨率/HiDPI 档位（同一次会话仅自动触发一次，不干扰用户后续临时手动调整）
    public func applyPreferredResolutionIfNeeded() {
        guard remoteWindowSubscribed, state.isConnected, !hasAppliedPreferredResolution else { return }
        guard let displays = telemetry?.displays, !displays.isEmpty else { return }
        guard let spec = effectivePreferredResolution else {
            hasAppliedPreferredResolution = true
            return
        }

        let targetDisp: RemoteDisplayDescriptor
        if let targetID = remoteWindowDisplayID, let matched = displays.first(where: { $0.displayID == targetID }) {
            targetDisp = matched
        } else {
            targetDisp = displays.first(where: \.isMain) ?? displays[0]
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
        guard AppSettings.shared.adaptiveResolutionEnabled else { return }
        let dx = abs(pixelSize.width - remoteWindowViewportPixels.width)
        let dy = abs(pixelSize.height - remoteWindowViewportPixels.height)
        // 仅在窗口拉伸变化超过 48 像素时防抖更新远程编码分辨率，避免频繁重建编码器
        guard dx >= 48 || dy >= 48 else { return }
        remoteWindowViewportPixels = pixelSize

        viewportDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.remoteWindowSubscribed else { return }
            self.syncStreamConfig(forceKeyFrame: false)
        }
        viewportDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    public func setAdaptiveViewportEnabled(_ enabled: Bool) {
        AppSettings.shared.adaptiveResolutionEnabled = enabled
        syncStreamConfig(forceKeyFrame: true)
    }

    public func requestKeyFrame() {
        sendControl(.requestKeyFrame)
    }

    // MARK: - Remote Actions (Input, HiDPI, Shell, Admin, File Transfer)

    public func sendInput(_ packet: InputPacket) {
        guard state.isConnected else { return }
        let frame = WireFrame(channel: .input, payload: packet.serialize()).encode()
        ioQueue.async { [weak self] in
            self?.connection?.send(content: frame, completion: .contentProcessed { _ in })
        }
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
        sendControl(.adminAction(AdminActionRequest(action: kind, message: message)))
    }

    public func executeShellCommand(_ command: String, timeout: Double = 30) async -> ShellCommandResponse {
        guard state.isConnected else {
            return ShellCommandResponse(
                requestId: UUID(),
                exitCode: -1,
                stdout: "",
                stderr: "主机未连接，无法执行命令",
                durationMs: 0
            )
        }

        let req = ShellCommandRequest(command: command, timeoutSeconds: timeout)
        return await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self, self.connection != nil else {
                    continuation.resume(returning: ShellCommandResponse(
                        requestId: req.requestId,
                        exitCode: -1,
                        stdout: "",
                        stderr: "连接已断开",
                        durationMs: 0
                    ))
                    return
                }
                self.pendingShellCallbacks[req.requestId] = { res in
                    continuation.resume(returning: res)
                }
                self.sendControlOnQueue(.shellRequest(req))
            }
        }
    }

    /// 限速流式投递文件到远程 ~/Downloads（令牌桶限速约 1.8 Mbps，绝不挤爆 5M 视频带宽）
    public func sendFileToRemote(fileURL: URL) async -> Result<String, Error> {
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
        defer { try? handle.close() }

        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let offer = FileTransferOffer(fileName: fileURL.lastPathComponent, totalBytes: totalBytes)

        await MainActor.run {
            self.fileTransferProgress = 0.01
        }

        let statusTask = Task<FileTransferStatus, Never> { [weak self] in
            await withCheckedContinuation { continuation in
                guard let self else {
                    continuation.resume(returning: FileTransferStatus(
                        transferId: offer.transferId,
                        finished: true,
                        savedPath: nil,
                        errorMessage: "会话已释放"
                    ))
                    return
                }
                self.ioQueue.async { [weak self] in
                    self?.pendingFileCallbacks[offer.transferId] = { st in
                        continuation.resume(returning: st)
                    }
                    self?.sendControlOnQueue(.fileOffer(offer))
                }
            }
        }

        let chunkSize = 32 * 1024 // 32 KB 分块
        var sentBytes: Int64 = 0
        while true {
            let chunkData = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if chunkData.isEmpty { break }

            let pkt = FileChunkPacket(transferId: offer.transferId, data: chunkData)
            let frameData = WireFrame(channel: .fileChunk, payload: pkt.serialize()).encode()

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.ioQueue.async { [weak self] in
                    guard let conn = self?.connection else {
                        cont.resume()
                        return
                    }
                    conn.send(content: frameData, completion: .contentProcessed { _ in
                        cont.resume()
                    })
                }
            }

            sentBytes += Int64(chunkData.count)
            let progress = totalBytes > 0 ? min(0.99, Double(sentBytes) / Double(totalBytes)) : 0.5
            await MainActor.run {
                self.fileTransferProgress = progress
            }

            // 限速：每发 32KB 休眠约 130ms -> 约 240 KB/s (~1.9 Mbps)，给视频流留足 3 Mbps 以上带宽
            try? await Task.sleep(nanoseconds: 130_000_000)
        }

        sendControl(.fileFinish(transferId: offer.transferId))
        let finalStatus = await statusTask.value

        await MainActor.run {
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

    private func syncStreamConfig(forceKeyFrame: Bool = false) {
        guard state.isConnected else { return }

        let req: StreamConfigRequest
        if remoteWindowSubscribed {
            let vpW = AppSettings.shared.adaptiveResolutionEnabled ? Int(remoteWindowViewportPixels.width) : 0
            let vpH = AppSettings.shared.adaptiveResolutionEnabled ? Int(remoteWindowViewportPixels.height) : 0
            req = StreamConfigRequest(
                tier: remoteWindowTier,
                displayID: remoteWindowDisplayID,
                viewportPixelWidth: vpW,
                viewportPixelHeight: vpH,
                preferHEVC: AppSettings.shared.preferHEVC,
                forceKeyFrame: forceKeyFrame
            )
        } else if wallPreviewSubscribed {
            req = StreamConfigRequest(
                tier: .wallPreview,
                displayID: nil,
                viewportPixelWidth: 800,
                viewportPixelHeight: 500,
                preferHEVC: AppSettings.shared.preferHEVC,
                forceKeyFrame: forceKeyFrame
            )
        } else {
            req = StreamConfigRequest(tier: .idle)
        }

        sendControl(.streamConfig(req))
    }

    private func updateClipboardBinding(remoteWindowActive: Bool) {
        if remoteWindowActive && !isLocalMachine {
            guard clipboardSubId == nil else { return }
            clipboardSubId = ClipboardSyncEngine.shared.subscribe { [weak self] msg in
                self?.sendControl(.clipboardSync(msg))
            }
        } else if let sub = clipboardSubId {
            ClipboardSyncEngine.shared.unsubscribe(sub)
            clipboardSubId = nil
        }
    }

    private func startConnectionOnQueue(endpoint: NWEndpoint, passcode: String) {
        teardownOnQueue(newState: nil)
        decoder.reset()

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

        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                DispatchQueue.main.async {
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
        receiveLoopOnQueue(conn: conn, passcode: passcode)
    }

    private func receiveLoopOnQueue(conn: NWConnection, passcode: String) {
        // 1MB 大吞吐接收窗口，减少高清大帧跨内核态异步调度切分与拼包开销
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024 * 1024) { [weak self] content, _, isComplete, error in
            guard let self, self.connection === conn else { return }

            if let data = content, !data.isEmpty {
                self.rxBytesAccumulator += data.count
                do {
                    let frames = try self.decoder.feed(data)
                    for frame in frames {
                        self.handleIncomingFrameOnQueue(frame, passcode: passcode)
                    }
                } catch {
                    self.teardownOnQueue(newState: .failed("协议解析异常: \(error.localizedDescription)"))
                    return
                }
            }

            if isComplete || error != nil {
                let reason = error?.localizedDescription ?? "远程主机已断开连接"
                let nextState: ConnectionState
                if case .failed = self.state {
                    nextState = self.state
                } else {
                    nextState = .failed(reason)
                }
                self.teardownOnQueue(newState: nextState)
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
            guard let packet = VideoPacket.deserialize(frame.payload) else { return }
            videoFeed.broadcast(packet)
            let resLabel = "\(packet.encodedWidth)×\(packet.encodedHeight)"
            let codec = packet.codec
            DispatchQueue.main.async {
                if self.activeEncodedResolution != resLabel {
                    self.activeEncodedResolution = resLabel
                }
                if self.activeVideoCodec != codec {
                    self.activeVideoCodec = codec
                }
            }

        case .input, .fileChunk:
            break
        }
    }

    private func handleControlOnQueue(_ env: ControlEnvelope, passcode: String) {
        switch env {
        case let .helloChallenge(nonce, serverDeviceId, serverHostName, _):
            let myDeviceId = AppSettings.shared.deviceId
            // 客户端硬性拦截连接本机自身（即使手动输入了本机的局域网 IP 也会立即阻断）
            if serverDeviceId == myDeviceId {
                DispatchQueue.main.async {
                    self.userInitiatedDisconnect = true
                    self.hasAuthenticatedOnce = false
                }
                teardownOnQueue(newState: .failed("已禁止连接本机自身"))
                return
            }
            let myHost = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let hmac = AuthCrypto.computeResponse(passcode: passcode, nonce: nonce, clientDeviceId: myDeviceId)
            sendControlOnQueue(.authResponse(clientDeviceId: myDeviceId, clientName: myHost, hmacHex: hmac))

            DispatchQueue.main.async {
                self.isLocalMachine = false
                if !serverHostName.isEmpty && self.manualHostPort != nil {
                    self.displayName = serverHostName
                }
            }

        case let .authResult(accepted, reason, initialTelemetry):
            if accepted {
                startBandwidthAndPingTimerOnQueue()
                DispatchQueue.main.async {
                    self.hasAuthenticatedOnce = true
                    self.autoReconnectAttempts = 0
                    self.hasAppliedPreferredResolution = false
                    self.state = .connected
                    if let initialTelemetry {
                        self.telemetry = initialTelemetry
                    }
                    self.syncStreamConfig(forceKeyFrame: true)
                    self.applyPreferredResolutionIfNeeded()
                }
            } else {
                DispatchQueue.main.async {
                    self.hasAuthenticatedOnce = false
                }
                teardownOnQueue(newState: .failed(reason ?? "鉴权被拒绝"))
            }

        case let .pong(sentMs):
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let rtt = max(1, Int(nowMs - sentMs))
            DispatchQueue.main.async {
                self.pingRTTMs = rtt
            }

        case let .telemetryUpdate(t):
            DispatchQueue.main.async {
                self.telemetry = t
                self.applyPreferredResolutionIfNeeded()
            }

        case let .displayModeResult(_, message, updatedTelemetry):
            DispatchQueue.main.async {
                if let updatedTelemetry {
                    self.telemetry = updatedTelemetry
                }
                self.showBanner(message)
            }

        case let .clipboardSync(clip):
            guard !isLocalMachine else { return }
            ClipboardSyncEngine.shared.applyRemoteClipboard(clip)

        case let .shellResponse(res):
            if let cb = pendingShellCallbacks.removeValue(forKey: res.requestId) {
                cb(res)
            }

        case let .adminActionResult(_, message):
            DispatchQueue.main.async {
                self.showBanner(message)
            }

        case let .fileStatus(st):
            if st.finished, let cb = pendingFileCallbacks.removeValue(forKey: st.transferId) {
                cb(st)
            }

        default:
            break
        }
    }

    private func startBandwidthAndPingTimerOnQueue() {
        pingTimer?.cancel()
        rxBytesAccumulator = 0
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(150))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let bytes = self.rxBytesAccumulator
            self.rxBytesAccumulator = 0
            let mbps = (Double(bytes) * 8.0) / 1_000_000.0

            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            self.sendControlOnQueue(.ping(timestampMs: nowMs))

            DispatchQueue.main.async {
                self.currentMbps = mbps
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
        pingTimer?.cancel()
        pingTimer = nil

        let pendingShells = pendingShellCallbacks
        pendingShellCallbacks.removeAll()
        for (reqId, cb) in pendingShells {
            cb(ShellCommandResponse(requestId: reqId, exitCode: -1, stdout: "", stderr: "连接已关闭", durationMs: 0))
        }

        let pendingFiles = pendingFileCallbacks
        pendingFileCallbacks.removeAll()
        for (tfId, cb) in pendingFiles {
            cb(FileTransferStatus(transferId: tfId, finished: true, savedPath: nil, errorMessage: "连接已关闭"))
        }

        connection?.cancel()
        connection = nil
        videoFeed.clearCache()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateClipboardBinding(remoteWindowActive: false)
            self.currentMbps = 0
            self.fileTransferProgress = nil
            if let newState {
                self.state = newState
                // 若远程节点曾成功连接且正打开远控窗口（如对方正在自更新重启），自动进行最多 8 次平滑重连恢复画面
                if case .failed = newState,
                   !self.userInitiatedDisconnect,
                   self.hasAuthenticatedOnce,
                   (self.remoteWindowSubscribed || self.wallPreviewSubscribed),
                   self.autoReconnectAttempts < 8 {
                    self.autoReconnectAttempts += 1
                    let delay = min(5.0, 1.2 * Double(self.autoReconnectAttempts))
                    self.autoReconnectWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, !self.userInitiatedDisconnect, !self.state.isConnected else { return }
                        self.connect()
                    }
                    self.autoReconnectWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                }
            }
        }
    }

    private func showBanner(_ text: String) {
        statusBannerMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            if self?.statusBannerMessage == text {
                self?.statusBannerMessage = nil
            }
        }
    }

    private func savePasscodeToDefaults() {
        guard !isLocalMachine else { return }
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
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmedHost.lowercased()
        if lower == "127.0.0.1" || lower == "localhost" || lower == "::1" || lower == "0.0.0.0" {
            return nil
        }
        let cleanAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trimmedHost : alias
        let peerId = "manual:\(trimmedHost):\(port)"
        let nwHost = NWEndpoint.Host(trimmedHost)
        let nwPort = NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: ARDConstants.defaultPort)
        let endpoint = NWEndpoint.hostPort(host: nwHost, port: nwPort)

        if let existing = peers.first(where: { $0.id == peerId }) {
            existing.updateEndpoint(endpoint, name: cleanAlias, sub: "\(trimmedHost):\(port)")
            if !passcode.isEmpty {
                existing.passcodeInput = passcode
            }
            if let preferredResolution {
                existing.preferredResolution = preferredResolution
            }
            persistManualHosts()
            return existing
        }

        let session = RemotePeerSession(
            id: peerId,
            displayName: cleanAlias,
            subtitle: "\(trimmedHost):\(port)",
            endpoint: endpoint,
            isLocalMachine: false,
            isBonjourDiscovered: false,
            manualHostPort: (trimmedHost, port)
        )
        if !passcode.isEmpty {
            session.passcodeInput = passcode
        }
        if let preferredResolution {
            session.preferredResolution = preferredResolution
        }
        peers.append(session)
        persistManualHosts()
        return session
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
            // 彻底过滤本机节点，不在发现列表或屏幕墙中显示自己
            if isLocal {
                continue
            }

            let peerId = deviceId.isEmpty ? "bonjour:\(hostTitle)" : deviceId
            activeBonjourIds.insert(peerId)

            let nameLabel = hostTitle
            let subParts = [chip, osVer].filter { !$0.isEmpty }
            let subtitle = subParts.isEmpty ? "局域网 Bonjour 自动发现" : subParts.joined(separator: " · ")

            if let existing = peers.first(where: { $0.id == peerId }) {
                existing.isBonjourDiscovered = true
                existing.isLocalMachine = false
                existing.updateEndpoint(result.endpoint, name: nameLabel, sub: subtitle)
            } else {
                let session = RemotePeerSession(
                    id: peerId,
                    displayName: nameLabel,
                    subtitle: subtitle,
                    endpoint: result.endpoint,
                    isLocalMachine: false,
                    isBonjourDiscovered: true
                )
                peers.append(session)
            }
        }

        // 移除已下线的纯 Bonjour 节点及任何历史本机节点
        peers.removeAll { peer in
            if peer.isLocalMachine {
                peer.disconnect()
                selectedPeerIDs.remove(peer.id)
                return true
            }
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
            _ = addManualHost(alias: item.alias, host: item.host, port: item.port, passcode: item.savedPasscode)
        }
    }

    private func persistManualHosts() {
        let items: [SavedManualHost] = peers.compactMap { peer in
            guard let (host, port) = peer.manualHostPort else { return nil }
            return SavedManualHost(alias: peer.displayName, host: host, port: port, savedPasscode: peer.passcodeInput)
        }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: savedHostsKey)
        }
    }
}
