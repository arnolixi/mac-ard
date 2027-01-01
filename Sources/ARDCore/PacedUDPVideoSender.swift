import Dispatch
import Foundation
import Network

/// 所有入口、定时器与 NWConnection 回调共用调用方指定的串行队列。
public final class PacedUDPVideoSender: @unchecked Sendable {
    private static let fragmentBytes = VideoDatagramCodec.fragmentBytes
    // 按最大数据报加 IPv6 和 UDP 头估算发送时间。
    private static let networkHeaders = 48
    private static let wireBytes = VideoDatagramCodec.maxDatagramBytes + networkHeaders
    private static let wireOverhead = wireBytes - fragmentBytes

    private static func wireSize(_ bytes: Int) -> Int {
        bytes + (bytes + fragmentBytes - 1) / fragmentBytes * wireOverhead
    }

    private final class Frame: @unchecked Sendable {
        let payload: Data
        let sequence: UInt64
        let indices: [Int]?
        let count: Int
        let bytesPerSecond: Int
        let peakBytesPerSecond: Int
        let wireSeconds: TimeInterval
        let deadline: DispatchTime
        let allowsOverlap: Bool
        var cursor = 0
        var startedAt: DispatchTime?

        init(payload: Data, sequence: UInt64, indices: [Int]? = nil, bytesPerSecond: Int, peak: Int,
             allowsOverlap: Bool = false) {
            self.payload = payload
            self.allowsOverlap = allowsOverlap
            self.sequence = sequence
            self.indices = indices
            self.count = indices?.count ?? ((payload.count - 1) / PacedUDPVideoSender.fragmentBytes + 1)
            self.bytesPerSecond = bytesPerSecond
            self.peakBytesPerSecond = peak
            // 给接收方的 600 ms 组帧期限预留余量；补片预留 250 ms 以容忍窄带发包与 Wi-Fi 空口抖动。
            let bytes = indices == nil ? PacedUDPVideoSender.wireSize(payload.count) : count * PacedUDPVideoSender.wireBytes
            self.wireSeconds = Double(bytes) / Double(bytesPerSecond)
            let transferMs = Int((wireSeconds * 1000).rounded(.up))
            self.deadline = .now() + .milliseconds(indices == nil ? max(550, min(580, transferMs + 120)) : 250)
        }
    }

    private final class Batch: @unchecked Sendable {
        var remaining: Int
        let deadline: DispatchTime

        init(count: Int, deadline: DispatchTime) {
            self.remaining = count
            self.deadline = deadline
        }
    }

    static func transferBudget(payloadBytes: Int, tier: StreamQualityTier) -> (bytesPerSecond: Int, seconds: Double, maxQueuedSeconds: Double)? {
        guard tier != .idle, (1...VideoDatagramCodec.maxFrameBytes).contains(payloadBytes) else { return nil }
        let peak = tier.peakBytesPerSecond
        let rate: Int
        let maxQueuedSeconds: Double
        if tier == .lanReference {
            rate = peak * 5 / 2
            maxQueuedSeconds = 0.40
        } else if tier.is5MCappedTier {
            // 严格遵守 ≤ 5 Mbps (625 KB/s) 物理线速上限，杜绝 4~5 倍线速突发冲爆窄带路由器队列。
            let fiveMbpsWireCeiling = 625_000
            rate = min(fiveMbpsWireCeiling, max(peak, 180_000, min(payloadBytes * 3, peak * 6 / 5)))
            maxQueuedSeconds = 0.48
        } else {
            // 编码器给出净码率，发包器按线速扣费。按目标帧率计入每片头部和尾片开销。
            let average = tier.targetAverageBitrate / 8
            let nominalFrame = (average + tier.maxFPS - 1) / tier.maxFPS
            let targetWireRate = wireSize(nominalFrame) * tier.maxFPS
            rate = min(peak, max(targetWireRate, payloadBytes * 5))
            maxQueuedSeconds = 0.48
        }
        let seconds = Double(wireSize(payloadBytes)) / Double(rate)
        return (rate, seconds, maxQueuedSeconds)
    }

    // 每个数据报恰好回调一次。将实际发送与分片、调度分开，便于离线验证。
    typealias SendBatch = ([Data], @escaping @Sendable (Bool) -> Void) -> Void
    private let sendBatch: SendBatch
    private let codec: VideoDatagramCodec
    private let timer: DispatchSourceTimer
    private let onFrameSent: (UInt64, DispatchTime) -> Void
    private let onSendFailure: (UDPVideoFallbackReason) -> Void
    private var frames: [Frame] = []
    private var retransmission: Frame?
    private var pendingRepair: Frame?
    private var lastTierBytesPerSecond = 625_000
    private var nextBurst = DispatchTime.now()
    private var wakeTime = DispatchTime.distantFuture
    private var outstanding = 0
    private var batches: [Batch] = []
    private var stopped = false

    public convenience init(connection: NWConnection, codec: VideoDatagramCodec, queue: DispatchQueue,
                            onSent: @escaping (UInt64) -> Void, onFailure: @escaping () -> Void) {
        self.init(connection: connection, codec: codec, queue: queue, onFrameSent: { sequence, _ in onSent(sequence) },
                  onSendFailure: { _ in onFailure() })
    }

    convenience init(connection: NWConnection, codec: VideoDatagramCodec, queue: DispatchQueue,
                     onFrameSent: @escaping (UInt64, DispatchTime) -> Void,
                     onSendFailure: @escaping (UDPVideoFallbackReason) -> Void) {
        self.init(codec: codec, queue: queue, onFrameSent: onFrameSent, onSendFailure: onSendFailure) { packets, complete in
            connection.batch {
                for packet in packets {
                    connection.send(content: packet, completion: .contentProcessed { error in
                        complete(error == nil)
                    })
                }
            }
        }
    }

    convenience init(codec: VideoDatagramCodec, queue: DispatchQueue, onSent: @escaping (UInt64) -> Void,
                     onFailure: @escaping () -> Void, sendBatch: @escaping SendBatch) {
        self.init(codec: codec, queue: queue, onFrameSent: { sequence, _ in onSent(sequence) },
                  onSendFailure: { _ in onFailure() }, sendBatch: sendBatch)
    }

    init(codec: VideoDatagramCodec, queue: DispatchQueue,
         onFrameSent: @escaping (UInt64, DispatchTime) -> Void,
         onSendFailure: @escaping (UDPVideoFallbackReason) -> Void, sendBatch: @escaping SendBatch) {
        self.codec = codec
        self.onFrameSent = onFrameSent
        self.onSendFailure = onSendFailure
        self.sendBatch = sendBatch
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.pump() }
        timer.activate()
    }

    deinit { timer.cancel() }

    /// 拒绝超限帧时还未提交任何分片，由调用方立即处理回退。
    public func enqueue(_ payload: Data, sequence: UInt64, tier: StreamQualityTier) -> Bool {
        guard !stopped, sequence > 0,
              let budget = Self.transferBudget(payloadBytes: payload.count, tier: tier)
        else { return false }

        let queued = frames.reduce(into: UDPVideoQueueBudget()) {
            $0.include(bytes: $1.payload.count, seconds: $1.wireSeconds)
        }
        guard queued.canAppend(bytes: payload.count, seconds: budget.seconds, limit: budget.maxQueuedSeconds) else { return false }
        let peak = tier.is5MCappedTier ? 625_000 : max(budget.bytesPerSecond, tier.peakBytesPerSecond)
        let frame = Frame(payload: payload, sequence: sequence, bytesPerSecond: budget.bytesPerSecond, peak: peak,
                          allowsOverlap: tier == .lanReference && payload.count >= UDPVideoLimits.largeFrameBytes)
        lastTierBytesPerSecond = budget.bytesPerSecond
        frames.append(frame)
        if frames.count == 1 && retransmission == nil { schedule(nextBurst) }
        return true
    }

    /// 接收方可能已收到上一批补片，内核发送回调却还没到。最多为下一帧保留一次补发。
    public func repair(_ payload: Data, sequence: UInt64, indices: [Int]) -> Bool {
        guard !stopped, sequence > 0, pendingRepair == nil, sequence > (retransmission?.sequence ?? 0),
              (1...VideoDatagramCodec.maxFrameBytes).contains(payload.count),
              (1...UDPVideoLimits.maxRepairFragments).contains(indices.count), Set(indices).count == indices.count,
              indices.allSatisfy({ (0...((payload.count - 1) / Self.fragmentBytes)).contains($0) })
        else { return false }
        let repairRate = max(360_000, frames.first?.bytesPerSecond ?? lastTierBytesPerSecond)
        let repair = Frame(payload: payload, sequence: sequence, indices: indices, bytesPerSecond: repairRate, peak: repairRate)
        if retransmission != nil {
            pendingRepair = repair
            return true
        }
        retransmission = repair
        if outstanding == 0 { schedule(nextBurst) }
        return true
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        timer.cancel()
        frames.removeAll()
        batches.removeAll()
        retransmission = nil
        pendingRepair = nil
    }

    private func fail(_ reason: UDPVideoFallbackReason) {
        guard !stopped else { return }
        stop()
        onSendFailure(reason)
    }

    private func schedule(_ deadline: DispatchTime) {
        wakeTime = deadline
        timer.schedule(deadline: deadline, leeway: .microseconds(80))
    }

    /// 只允许同一张大原画帧复用上一批已经归还的发送名额。最多两批、共 16 包，
    /// 不越过待发的补片或下一帧。上一批的挂起截止时间不能被下一批覆盖。
    private var canOverlap: Bool {
        guard batches.count == 1, outstanding <= UDPVideoLimits.maxPendingDatagrams / 2,
              retransmission == nil, let frame = frames.first else { return false }
        return frame.allowsOverlap && frame.cursor < frame.count
    }

    private func reschedule() {
        guard !stopped else { return }
        if let oldest = batches.first {
            schedule(canOverlap ? min(nextBurst, oldest.deadline) : oldest.deadline)
        } else {
            schedule(retransmission != nil || !frames.isEmpty ? nextBurst : .distantFuture)
        }
    }

    private func pump() {
        guard !stopped, let frame = retransmission ?? frames.first else { return }
        let now = DispatchTime.now()
        guard now >= wakeTime else { schedule(wakeTime); return }
        if let oldest = batches.first {
            guard now < oldest.deadline else { fail(.batchTimeout); return }
            guard canOverlap else { schedule(oldest.deadline); return }
        }
        guard now < frame.deadline else { fail(.sendDeadline); return }
        if frame.cursor == 0 { frame.startedAt = now }

        // 一批约 1 ms 流量，最多 16 个未完成的数据报。调度迟到时不积攒突发额度。
        let burst = min(UDPVideoLimits.maxPendingDatagrams - outstanding, max(1, frame.bytesPerSecond / 1_000_000))
        let end = min(frame.count, frame.cursor + burst)
        var packets: [Data] = []
        packets.reserveCapacity(end - frame.cursor)
        var bytes = 0
        for ordinal in frame.cursor..<end {
            let index = frame.indices?[ordinal] ?? ordinal
            let start = frame.payload.startIndex + index * Self.fragmentBytes
            let limit = min(frame.payload.endIndex, start + Self.fragmentBytes)
            guard let packet = codec.seal(.fragment(
                sequence: frame.sequence, index: index, totalBytes: frame.payload.count,
                payload: frame.payload[start..<limit]
            )) else { fail(.sendFailure); return }
            bytes += packet.count + Self.networkHeaders
            packets.append(packet)
        }
        frame.cursor = end
        outstanding += packets.count
        // 以之前的发送计划为基准补偿定时器漂移，但每次都从当前时间起保留峰值线速所需的间隔。
        // 即使长时间空闲或发送回调较迟，也不能积累任意突发额度。
        let rateInterval = (bytes * 1_000_000_000 + frame.bytesPerSecond - 1) / frame.bytesPerSecond
        let peakInterval = (bytes * 1_000_000_000 + frame.peakBytesPerSecond - 1) / frame.peakBytesPerSecond
        nextBurst = max(nextBurst + .nanoseconds(rateInterval), now + .nanoseconds(peakInterval))
        // 放宽单批内核发送挂起看门狗至 250ms，避免 macOS Wi-Fi 后台信道扫描引起的短时回调抖动误杀连接。
        let batch = Batch(count: packets.count, deadline: min(frame.deadline, now + .milliseconds(UDPVideoLimits.batchTimeoutMs)))
        batches.append(batch)
        reschedule()
        sendBatch(packets) { [weak self, weak frame, weak batch] success in
            guard let self, let frame, let batch, !self.stopped else { return }
            guard success else { self.fail(.sendFailure); return }
            self.outstanding -= 1
            batch.remaining -= 1
            guard batch.remaining == 0 else {
                if frame.allowsOverlap && self.outstanding == UDPVideoLimits.maxPendingDatagrams / 2 {
                    self.reschedule()
                }
                return
            }
            self.batches.removeAll { $0 === batch }
            // 只要整帧未超过自身截止时间，单批调度抖动完成后允许继续推进。
            guard DispatchTime.now() < frame.deadline else { self.fail(.sendDeadline); return }
            if self.outstanding == 0 && frame.cursor == frame.count {
                if frame.indices != nil {
                    self.retransmission = self.pendingRepair
                    self.pendingRepair = nil
                } else {
                    self.frames.removeFirst()
                    self.onFrameSent(frame.sequence, frame.startedAt ?? now)
                }
            }
            self.reschedule()
        }
    }
}
