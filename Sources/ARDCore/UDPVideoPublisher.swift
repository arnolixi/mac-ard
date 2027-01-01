import Foundation
import Network

/// 单个 TCP 会话的一次 UDP 协商。会话状态只在控制队列读写，分片发送在独立队列执行。
public final class UDPVideoPublisher {
    public let id: UUID
    public private(set) var isActive = false
    public var inFlightFrames: Int { outstanding.count }
    public private(set) var inFlightBytes = 0

    private struct PendingFrame {
        let sequence: UInt64
        let payload: Data
        let wireSeconds: Double
        let deadline: DispatchTime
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
    private var outstanding: [PendingFrame] = []
    private var ackTimer: DispatchSourceTimer?

    public init(id: UUID, codec: VideoDatagramCodec, queue: DispatchQueue,
                sendControl: @escaping (VideoTransportMessage) -> Void,
                onFeedback: @escaping () -> Void, onFallback: @escaping (Bool) -> Void) {
        self.id = id
        self.codec = codec
        self.queue = queue
        self.sendControl = sendControl
        self.onFeedback = onFeedback
        self.onFallback = onFallback
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.isActive else { return }
            self.fallback()
        }
    }

    func accept(_ connection: NWConnection, first: Data, mediaQueue: DispatchQueue) -> Bool {
        guard !stopped, self.connection == nil,
              case let .probe(n)? = codec.open(first, from: .controller) else { return false }
        self.connection = connection
        self.mediaQueue = mediaQueue
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.scheduleFallback()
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
                guard error == nil else { self.fallback(); return }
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
            if error != nil { self?.scheduleFallback() }
        })
    }

    public func handle(_ message: VideoTransportMessage) {
        guard !stopped else { return }
        switch message {
        case let .ready(id, probe) where id == self.id:
            guard !isActive, let connection, let mediaQueue, probe > 0, probe <= lastProbe else { return }
            sender = PacedUDPVideoSender(connection: connection, codec: codec, queue: mediaQueue,
                onSent: { [weak self] through in
                    self?.queue.async { [weak self] in
                        guard let self, self.isActive else { return }
                        for idx in self.outstanding.indices where self.outstanding[idx].sequence <= through {
                            self.outstanding[idx].sentOnWire = true
                        }
                        guard let frame = self.outstanding.first(where: { $0.sequence == through }) else { return }
                        self.sendControl(.sent(id: self.id, through: through, bytes: frame.payload.count))
                    }
                }, onFailure: { [weak self] in self?.scheduleFallback() })
            isActive = true
            // 所有先前 TCP 帧都位于这个标记之前，之后的视频从 UDP 序号 1 开始。
            sendControl(.began(id: id))

        case let .ack(id, through) where id == self.id:
            guard isActive, through <= sequence, let first = outstanding.first, through >= first.sequence else { return }
            while let frame = outstanding.first, frame.sequence <= through {
                inFlightBytes -= frame.payload.count
                outstanding.removeFirst()
            }
            scheduleAckTimeout()
            onFeedback()

        case let .repair(id, number, indices) where id == self.id:
            guard isActive, let mediaQueue, let sender,
                  (1...32).contains(indices.count), Set(indices).count == indices.count,
                  let index = outstanding.firstIndex(where: { $0.sequence == number }),
                  !outstanding[index].repaired else { return }
            let payload = outstanding[index].payload
            let last = (payload.count - 1) / VideoDatagramCodec.fragmentBytes
            guard indices.allSatisfy({ (0...last).contains($0) }) else { return }
            outstanding[index].repaired = true
            mediaQueue.async { [weak self] in
                if !sender.repair(payload, sequence: number, indices: indices) {
                    self?.scheduleFallback()
                }
            }

        case let .fallback(id) where id == self.id: fallback()
        default: break
        }
    }

    /// 在途量要等对端确认后才释放。在控制队列做 O(1) 准入校验，异步投递给 mediaQueue 避免阻塞键鼠输入。
    public func send(_ payload: Data, tier: StreamQualityTier) -> Bool {
        guard isActive, let sender, let mediaQueue else { return false }
        let unsent = outstanding.filter { !$0.sentOnWire }
        let unsentBytes = unsent.reduce(0) { $0 + $1.payload.count }
        let unsentSeconds = unsent.reduce(0.0) { $0 + $1.wireSeconds }
        guard let budget = PacedUDPVideoSender.transferBudget(payloadBytes: payload.count, tier: tier),
              outstanding.count < 12,
              inFlightBytes + payload.count <= 3 * VideoDatagramCodec.maxFrameBytes,
              unsent.count < 4,
              unsentBytes + payload.count <= VideoDatagramCodec.maxFrameBytes,
              unsentSeconds + budget.seconds <= budget.maxQueuedSeconds else {
            fallback()
            return false
        }
        sequence += 1
        let number = sequence
        outstanding.append(PendingFrame(
            sequence: number,
            payload: payload,
            wireSeconds: budget.seconds,
            deadline: .now() + .milliseconds(800)
        ))
        inFlightBytes += payload.count
        if outstanding.count == 1 { scheduleAckTimeout() }
        mediaQueue.async { [weak self] in
            if !sender.enqueue(payload, sequence: number, tier: tier) {
                self?.scheduleFallback()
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
                guard let self, let first = self.outstanding.first, first.deadline <= .now() else { return }
                self.fallback()
            }
            ackTimer = timer
            timer.resume()
        }
        ackTimer?.schedule(deadline: first.deadline)
    }

    private func scheduleFallback() {
        queue.async { [weak self] in self?.fallback() }
    }

    public func fallback() {
        guard !stopped else { return }
        let wasActive = isActive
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
