import Foundation
import Network

/// 每次 offer 创建新的接收器。只接收视频和探测应答，不将 UDP 数据交给控制协议。
public final class UDPVideoReceiver {
    public let id: UUID
    private let codec: VideoDatagramCodec
    private let queue: DispatchQueue
    private let sendControl: (VideoTransportMessage) -> Void
    private let onVideo: (VideoPacket, Int) -> Void
    private let onFallback: () -> Void
    private var connection: NWConnection?
    private var probe: UInt64 = 0
    private var lastProbeAck: UInt64 = 0
    private var probeWorkItem: DispatchWorkItem?
    private var probeSentTimes: [UInt64: TimeInterval] = [:]
    private var estimatedRTT: TimeInterval = 0
    private var active = false
    private var reassembler: UDPVideoReassembler
    private var earlyFrames: [Data] = []
    private var earlyBytes = 0
    private var repairTimer: DispatchSourceTimer?

    /// 仅读取当前控制队列上的快照，重试协商时保留本连接的累计值。
    public var diagnostics: VideoReceiverDiagnostics {
        var result = reassembler.diagnostics
        result.isActive = active
        return result
    }

    public init(id: UUID, codec: VideoDatagramCodec, queue: DispatchQueue,
                previousDiagnostics: VideoReceiverDiagnostics = .init(),
                sendControl: @escaping (VideoTransportMessage) -> Void,
                onVideo: @escaping (VideoPacket, Int) -> Void, onFallback: @escaping () -> Void) {
        self.id = id
        self.codec = codec
        self.queue = queue
        self.sendControl = sendControl
        self.onVideo = onVideo
        self.onFallback = onFallback
        reassembler = UDPVideoReassembler(previousDiagnostics: previousDiagnostics)
        reassembler.diagnostics.udpRTTMs = nil
    }

    public func start(to endpoint: NWEndpoint) {
        let connection = NWConnection(to: endpoint, using: videoUDPParameters())
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection != nil else { return }
            switch state {
            case .ready:
                guard self.probe == 0 else { return }
                // 预先挂起多个接收请求，给大关键帧连续到达的分片留出余量。
                for _ in 0..<8 { self.receiveNext() }
                self.sendProbe()
            case .failed, .cancelled: self.fallback(.connectionFailure)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.active else { return }
            self.fallback(self.lastProbeAck == 0 ? .probeTimeout : .handshakeTimeout)
        }
    }

    public func updateRTT(_ rttSeconds: TimeInterval) {
        guard rttSeconds.isFinite, rttSeconds > 0 else { return }
        estimatedRTT = min(0.500, max(0.001, rttSeconds))
    }

    private func scheduleProbe(after delay: TimeInterval) {
        probeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.sendProbe()
        }
        probeWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func sendProbe() {
        probeWorkItem = nil
        guard let connection else { return }
        if active && probe - lastProbeAck >= 2 { fallback(.keepaliveTimeout); return }
        probe += 1
        let serial = probe
        guard let data = codec.seal(.probe(serial)) else { fallback(.sendFailure); return }
        probeSentTimes[serial] = ProcessInfo.processInfo.systemUptime
        if probeSentTimes.count > 8, let oldest = probeSentTimes.keys.min() {
            probeSentTimes.removeValue(forKey: oldest)
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.fallback(.sendFailure) }
        })
        // 初次协商未收到首个应答前可重试；激活后桌面静止时用低频探测保持 UDP 映射。
        if active {
            scheduleProbe(after: 10)
        } else if lastProbeAck == 0 {
            scheduleProbe(after: 0.3)
        }
    }

    private func receiveNext() {
        connection?.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.connection != nil else { return }
            guard error == nil else { self.fallback(.connectionFailure); return }
            self.receiveNext()
            guard let data, let message = self.codec.open(data, from: .agent) else { return }
            switch message {
            case let .probeAck(number):
                guard number > self.lastProbeAck, number <= self.probe else { return }
                if let sentAt = self.probeSentTimes.removeValue(forKey: number) {
                    // 展示真实探测样本，补片算法另用原来的限幅平滑值，避免混入 TCP ping。
                    let elapsed = max(0, ProcessInfo.processInfo.systemUptime - sentAt)
                    self.reassembler.diagnostics.udpRTTMs = elapsed * 1000
                    let sample = min(0.500, max(0.001, elapsed))
                    self.estimatedRTT = self.estimatedRTT > 0 ? (self.estimatedRTT * 0.7 + sample * 0.3) : sample
                }
                let first = self.lastProbeAck == 0
                self.lastProbeAck = number
                if first {
                    self.probeWorkItem?.cancel()
                    self.probeWorkItem = nil
                    self.sendControl(.ready(id: self.id, probe: number))
                }
            case .fragment:
                guard self.lastProbeAck != 0 else { return }
                let result = self.reassembler.receive(message, now: ProcessInfo.processInfo.systemUptime)
                self.process(result)
            case .probe: break
            }
        }
    }

    public func handle(_ message: VideoTransportMessage) {
        guard connection != nil else { return }
        switch message {
        case let .began(id) where id == self.id:
            guard !active, lastProbeAck != 0 else { return }
            active = true
            // 重置握手期可能在途的探测序号基线，避免高延迟下激活瞬间误判丢包回退。
            lastProbeAck = probe
            scheduleProbe(after: 10)
            // UDP 可能比 TCP 切换标记先到。必须先交付此前的所有 TCP 参考帧。
            if !earlyFrames.isEmpty {
                let frames = earlyFrames
                earlyFrames = []
                earlyBytes = 0
                deliver(frames)
            }
        case let .sent(id, through, bytes) where id == self.id && active:
            let result = reassembler.noteSent(through: through, totalBytes: bytes, now: ProcessInfo.processInfo.systemUptime)
            process(result)
        case let .fallback(id) where id == self.id:
            reassembler.diagnostics.recordFallback(.peerRequested)
            stop()
            onFallback()
        default: break
        }
    }

    private func process(_ result: UDPVideoReassembler.Result) {
        switch result {
        case .failed: fallback(reassembler.failureReason ?? .invalidFrame); return
        case .waiting: break
        case let .frames(frames):
            if active {
                deliver(frames)
            } else {
                earlyBytes += frames.reduce(0) { $0 + $1.count }
                earlyFrames.append(contentsOf: frames)
            }
        }
        if !active && (earlyFrames.count > UDPVideoLimits.windowFrames
            || earlyBytes + reassembler.reservedBytes > UDPVideoLimits.windowBytes) {
            fallback(.windowExceeded)
            return
        }
        updateRepairTimer()
    }

    private func deliver(_ frames: [Data]) {
        for frame in frames {
            guard let packet = VideoPacket.deserialize(frame), !packet.naluData.isEmpty,
                  packet.encodedWidth > 0, packet.encodedHeight > 0 else { fallback(.invalidFrame); return }
            onVideo(packet, frame.count)
        }
        sendControl(.ack(id: id, through: reassembler.lastDeliveredSequence))
    }

    private func updateRepairTimer() {
        guard connection != nil, reassembler.hasPendingFrames else {
            repairTimer?.cancel()
            repairTimer = nil
            return
        }
        guard repairTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(6), repeating: .milliseconds(6), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.connection != nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.reassembler.tick(now: now) == .failed {
                self.fallback(self.reassembler.failureReason ?? .assemblyTimeout)
            } else if self.active, let repair = self.reassembler.takeRepairRequest(now: now, rtt: self.estimatedRTT) {
                self.sendControl(.repair(id: self.id, sequence: repair.sequence, indices: repair.indices))
            }
        }
        repairTimer = timer
        timer.resume()
    }

    private func fallback(_ reason: UDPVideoFallbackReason) {
        guard connection != nil else { return }
        reassembler.diagnostics.recordFallback(reason)
        stop()
        sendControl(.fallback(id: id))
        onFallback()
    }

    public func stop() {
        active = false
        probeWorkItem?.cancel()
        probeWorkItem = nil
        probeSentTimes.removeAll()
        connection?.cancel()
        connection = nil
        repairTimer?.cancel()
        repairTimer = nil
        reassembler = UDPVideoReassembler(previousDiagnostics: reassembler.diagnostics)
        earlyFrames.removeAll()
        earlyBytes = 0
    }
}
