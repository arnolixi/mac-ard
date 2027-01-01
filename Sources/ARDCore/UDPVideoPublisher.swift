import Foundation
import Network

/// 单个 TCP 会话的一次 UDP 协商。会话状态只在控制队列读写，分片发送在独立队列执行。
public final class UDPVideoPublisher {
    public let id: UUID
    public private(set) var isActive = false
    public private(set) var fallbackReason: UDPVideoFallbackReason?
    public var inFlightFrames: Int { outstanding.count }
    public private(set) var inFlightBytes = 0
    private var measurements = VideoSenderDiagnostics()

    public var diagnostics: VideoSenderDiagnostics {
        var result = measurements
        result.queuedFrames = unsent.frames
        result.inFlightFrames = inFlightFrames
        result.inFlightBytes = inFlightBytes
        return result
    }

    /// 在控制队列、编码之前查询。已发完但尚未 ACK 的帧只占用重组窗口，不占用本地发送预算。
    public var canAcceptFrameForEncoding: Bool {
        !isActive || (unsent.allowsEncoding
            && inFlightFrames < UDPVideoLimits.windowFrames - 2
            && inFlightBytes < UDPVideoLimits.windowBytes - VideoDatagramCodec.maxFrameBytes)
    }

    private struct PendingFrame {
        let sequence: UInt64
        let payload: Data
        let wireSeconds: Double
        let enqueuedAt: DispatchTime
        var deadline: DispatchTime { enqueuedAt + .milliseconds(800) }
        var sentOnWire = false
        var repaired = false
    }

    private let codec: VideoDatagramCodec
    private let queue: DispatchQueue
    private let sendControl: (VideoTransportMessage) -> Void
    private let onFeedback: () -> Void
    private let onFallback: (Bool) -> Void
    private var connection: NWConnection?
    private var mediaQueue: DispatchQueue?
    private var sender: PacedUDPVideoSender?
    private var stopped = false
    private var lastProbe: UInt64 = 0
    private var sequence: UInt64 = 0
    private var acknowledged: UInt64 = 0
    private var outstanding: [PendingFrame] = []
    private var ackTimer: DispatchSourceTimer?

    private var unsent: UDPVideoQueueBudget {
        outstanding.reduce(into: UDPVideoQueueBudget()) { queued, frame in
            if !frame.sentOnWire {
                queued.include(bytes: frame.payload.count, seconds: frame.wireSeconds)
            }
        }
    }

    public init(id: UUID, codec: VideoDatagramCodec, queue: DispatchQueue,
                previousDiagnostics: VideoSenderDiagnostics = .init(),
                sendControl: @escaping (VideoTransportMessage) -> Void,
                onFeedback: @escaping () -> Void, onFallback: @escaping (Bool) -> Void) {
        self.id = id
        self.codec = codec
        self.queue = queue
        self.sendControl = sendControl
        self.onFeedback = onFeedback
        self.onFallback = onFallback
        measurements.queueRejections = previousDiagnostics.queueRejections
        measurements.fallbackCount = previousDiagnostics.fallbackCount
        measurements.lastFallbackReason = previousDiagnostics.lastFallbackReason
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.isActive else { return }
            self.fallback(reason: .handshakeTimeout)
        }
    }

    func accept(_ connection: NWConnection, first: Data, mediaQueue: DispatchQueue) -> Bool {
        guard !stopped, self.connection == nil,
              case let .probe(n)? = codec.open(first, from: .controller) else { return false }
        self.connection = connection
        self.mediaQueue = mediaQueue
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.scheduleFallback(.connectionFailure)
            default: break
            }
        }
        respond(to: n, on: connection)
        receiveProbe()
        return true
    }

    private func receiveProbe() {
        connection?.receiveMessage { [weak self] data, _, _, error in
            self?.queue.async { [weak self] in
                guard let self, let connection = self.connection else { return }
                guard error == nil else { self.fallback(reason: .connectionFailure); return }
                if let data, case let .probe(number)? = self.codec.open(data, from: .controller) {
                    self.respond(to: number, on: connection)
                }
                self.receiveProbe()
            }
        }
    }

    private func respond(to number: UInt64, on connection: NWConnection) {
        guard number > lastProbe, let data = codec.seal(.probeAck(number)) else { return }
        lastProbe = number
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.scheduleFallback(.sendFailure) }
        })
    }

    public func handle(_ message: VideoTransportMessage) {
        guard !stopped else { return }
        switch message {
        case let .ready(id, probe) where id == self.id:
            guard !isActive, let connection, let mediaQueue, probe > 0, probe <= lastProbe else { return }
            sender = PacedUDPVideoSender(connection: connection, codec: codec, queue: mediaQueue,
                onFrameSent: { [weak self] through, startedAt in
                    self?.queue.async { [weak self] in
                        guard let self, self.isActive,
                              let index = self.outstanding.firstIndex(where: { $0.sequence == through }) else { return }
                        self.outstanding[index].sentOnWire = true
                        self.measurements.queueMs = startedAt.videoMilliseconds(since: self.outstanding[index].enqueuedAt)
                        if through > self.acknowledged {
                            self.sendControl(.sent(id: self.id, through: through, bytes: self.outstanding[index].payload.count))
                        }
                        self.retireAcknowledgedFrames()
                        self.onFeedback()
                    }
                }, onSendFailure: { [weak self] reason in self?.scheduleFallback(reason) })
            isActive = true
            // 所有先前 TCP 帧都位于这个标记之前，之后的视频从 UDP 序号 1 开始。
            sendControl(.began(id: id))

        case let .ack(id, through) where id == self.id:
            guard isActive, through <= sequence, through > acknowledged else { return }
            if let frame = outstanding.first(where: { $0.sequence == through }) {
                measurements.ackMs = DispatchTime.now().videoMilliseconds(since: frame.enqueuedAt)
            }
            acknowledged = through
            retireAcknowledgedFrames()
            onFeedback()

        case let .repair(id, number, indices) where id == self.id:
            guard isActive, let mediaQueue, let sender,
                  (1...UDPVideoLimits.maxRepairFragments).contains(indices.count), Set(indices).count == indices.count,
                  let index = outstanding.firstIndex(where: { $0.sequence == number }),
                  !outstanding[index].repaired else { return }
            let payload = outstanding[index].payload
            let last = (payload.count - 1) / VideoDatagramCodec.fragmentBytes
            guard indices.allSatisfy({ (0...last).contains($0) }) else { return }
            outstanding[index].repaired = true
            mediaQueue.async { [weak self] in
                if !sender.repair(payload, sequence: number, indices: indices) {
                    self?.scheduleFallback(.repairQueueFailure)
                }
            }

        case let .fallback(id) where id == self.id: fallback(reason: .peerRequested)
        default: break
        }
    }

    // 回环上 ACK 可能早于最后一批发送回调。两者都收到才释放，防止控制队列高估发包队列余量。
    private func retireAcknowledgedFrames() {
        guard let first = outstanding.first, first.sentOnWire, first.sequence <= acknowledged else { return }
        while let frame = outstanding.first, frame.sentOnWire, frame.sequence <= acknowledged {
            inFlightBytes -= frame.payload.count
            outstanding.removeFirst()
        }
        scheduleAckTimeout()
    }

    /// 若返回 false 且仍处于 active，仅本地队列暂满，待此前的 ACK 到齐后从 IDR 续传。
    /// 单帧本身就超限时，继续排队不能解决问题，才按原协议切回 TCP。
    public func send(_ payload: Data, tier: StreamQualityTier) -> Bool {
        guard isActive, let sender, let mediaQueue else { return false }
        guard let budget = PacedUDPVideoSender.transferBudget(payloadBytes: payload.count, tier: tier) else {
            fallback(reason: payload.count > VideoDatagramCodec.maxFrameBytes ? .frameTooLarge : .invalidFrame)
            return false
        }
        guard budget.seconds <= budget.maxQueuedSeconds else {
            fallback(reason: .frameOverBudget)
            return false
        }
        guard outstanding.count < UDPVideoLimits.windowFrames,
              inFlightBytes + payload.count <= UDPVideoLimits.windowBytes,
              unsent.canAppend(bytes: payload.count, seconds: budget.seconds, limit: budget.maxQueuedSeconds)
        else {
            measurements.queueRejections += 1
            return false
        }
        sequence += 1
        let number = sequence
        outstanding.append(PendingFrame(
            sequence: number,
            payload: payload,
            wireSeconds: budget.seconds,
            enqueuedAt: .now()
        ))
        inFlightBytes += payload.count
        if outstanding.count == 1 { scheduleAckTimeout() }
        mediaQueue.async { [weak self] in
            if !sender.enqueue(payload, sequence: number, tier: tier) {
                self?.scheduleFallback(.sendQueueFailure)
            }
        }
        return true
    }

    private func scheduleAckTimeout() {
        guard let first = outstanding.first else {
            ackTimer?.schedule(deadline: .distantFuture)
            return
        }
        if ackTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self, let first = self.outstanding.first else { return }
                guard first.deadline <= .now() else {
                    self.scheduleAckTimeout()
                    return
                }
                self.fallback(reason: .ackTimeout)
            }
            ackTimer = timer
            timer.resume()
        }
        ackTimer?.schedule(deadline: first.deadline)
    }

    private func scheduleFallback(_ reason: UDPVideoFallbackReason) {
        queue.async { [weak self] in self?.fallback(reason: reason) }
    }

    public func fallback(reason: UDPVideoFallbackReason = .unsubscribed) {
        guard !stopped else { return }
        let wasActive = isActive
        fallbackReason = reason
        if reason != .unsubscribed {
            measurements.fallbackCount += 1
            measurements.lastFallbackReason = reason.rawValue
        }
        stop()
        sendControl(.fallback(id: id))
        onFallback(wasActive)
    }

    public func stop() {
        stopped = true
        isActive = false
        ackTimer?.cancel()
        ackTimer = nil
        if let sender, let mediaQueue {
            mediaQueue.async { sender.stop() }
        }
        mediaQueue = nil
        sender = nil
        connection?.cancel()
        connection = nil
        outstanding.removeAll()
        inFlightBytes = 0
    }
}
