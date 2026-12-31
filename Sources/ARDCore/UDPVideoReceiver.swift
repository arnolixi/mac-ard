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
    private var active = false
    private var reassembler = UDPVideoReassembler()
    private var earlyFrames: [Data] = []
    private var earlyBytes = 0
    private var repairTimer: DispatchSourceTimer?

    public init(id: UUID, codec: VideoDatagramCodec, queue: DispatchQueue,
                sendControl: @escaping (VideoTransportMessage) -> Void,
                onVideo: @escaping (VideoPacket, Int) -> Void, onFallback: @escaping () -> Void) {
        self.id = id
        self.codec = codec
        self.queue = queue
        self.sendControl = sendControl
        self.onVideo = onVideo
        self.onFallback = onFallback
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
            case .failed, .cancelled: self.fallback()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.active else { return }
            self.fallback()
        }
    }

    private func sendProbe() {
        guard let connection else { return }
        if active && probe - lastProbeAck >= 2 { fallback(); return }
        probe += 1
        guard let data = codec.seal(.probe(probe)) else { fallback(); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.fallback() }
        })
        // 初次协商可重试。桌面完全静止时用低频探测保持 UDP 映射。
        queue.asyncAfter(deadline: .now() + (active ? 10 : 0.3)) { [weak self] in
            self?.sendProbe()
        }
    }

    private func receiveNext() {
        connection?.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.connection != nil else { return }
            guard error == nil else { self.fallback(); return }
            self.receiveNext()
            guard let data, let message = self.codec.open(data, from: .agent) else { return }
            switch message {
            case let .probeAck(number):
                guard number > self.lastProbeAck, number <= self.probe else { return }
                let first = self.lastProbeAck == 0
                self.lastProbeAck = number
                if first { self.sendControl(.ready(id: self.id, probe: number)) }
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
            stop()
            onFallback()
        default: break
        }
    }

    private func process(_ result: UDPVideoReassembler.Result) {
        switch result {
        case .failed: fallback(); return
        case .waiting: break
        case let .frames(frames):
            if active {
                deliver(frames)
            } else {
                earlyBytes += frames.reduce(0) { $0 + $1.count }
                guard earlyFrames.count + frames.count <= 8,
                      earlyBytes <= 2 * VideoDatagramCodec.maxFrameBytes else { fallback(); return }
                earlyFrames.append(contentsOf: frames)
            }
        }
        updateRepairTimer()
    }

    private func deliver(_ frames: [Data]) {
        for frame in frames {
            guard let packet = VideoPacket.deserialize(frame), !packet.naluData.isEmpty,
                  packet.encodedWidth > 0, packet.encodedHeight > 0 else { fallback(); return }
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
                self.fallback()
            } else if self.active, let repair = self.reassembler.takeRepairRequest(now: now) {
                self.sendControl(.repair(id: self.id, sequence: repair.sequence, indices: repair.indices))
            }
        }
        repairTimer = timer
        timer.resume()
    }

    private func fallback() {
        guard connection != nil else { return }
        stop()
        sendControl(.fallback(id: id))
        onFallback()
    }

    public func stop() {
        active = false
        connection?.cancel()
        connection = nil
        repairTimer?.cancel()
        repairTimer = nil
        reassembler = UDPVideoReassembler()
        earlyFrames.removeAll()
        earlyBytes = 0
    }
}
