import Dispatch
import Foundation
import Network

/// 所有入口、定时器与 NWConnection 回调共用调用方指定的串行队列。
public final class PacedUDPVideoSender: @unchecked Sendable {
    private static let fragmentBytes = VideoDatagramCodec.fragmentBytes
    // 按最大数据报加 IPv6 和 UDP 头估算发送时间。
    private static let networkHeaders = 48
    private static let wireBytes = VideoDatagramCodec.maxDatagramBytes + networkHeaders

    private final class Frame: @unchecked Sendable {
        let payload: Data
        let sequence: UInt64
        let indices: [Int]?
        let count: Int
        let bytesPerSecond: Int
        let deadline: DispatchTime
        var cursor = 0

        init(payload: Data, sequence: UInt64, indices: [Int]? = nil, bytesPerSecond: Int) {
            self.payload = payload
            self.sequence = sequence
            self.indices = indices
            self.count = indices?.count ?? ((payload.count - 1) / PacedUDPVideoSender.fragmentBytes + 1)
            self.bytesPerSecond = bytesPerSecond
            // 给接收方的 600 ms 组帧期限预留余量。补片不能长期阻塞新帧。
            self.deadline = .now() + .milliseconds(indices == nil ? 550 : 65)
        }

        var remainingSeconds: Double {
            Double((count - cursor) * PacedUDPVideoSender.wireBytes) / Double(bytesPerSecond)
        }
    }

    // 每个数据报恰好回调一次。将实际发送与分片、调度分开，便于离线验证。
    typealias SendBatch = ([Data], @escaping @Sendable (Bool) -> Void) -> Void
    private let sendBatch: SendBatch
    private let codec: VideoDatagramCodec
    private let timer: DispatchSourceTimer
    private let onSent: (UInt64) -> Void
    private let onFailure: () -> Void
    private var frames: [Frame] = []
    private var retransmission: Frame?
    private var nextBurst = DispatchTime.now()
    private var wakeTime = DispatchTime.distantFuture
    private var outstanding = 0
    private var stopped = false

    public convenience init(connection: NWConnection, codec: VideoDatagramCodec, queue: DispatchQueue,
                            onSent: @escaping (UInt64) -> Void, onFailure: @escaping () -> Void) {
        self.init(codec: codec, queue: queue, onSent: onSent, onFailure: onFailure) { packets, complete in
            connection.batch {
                for packet in packets {
                    connection.send(content: packet, completion: .contentProcessed { error in
                        complete(error == nil)
                    })
                }
            }
        }
    }

    init(codec: VideoDatagramCodec, queue: DispatchQueue, onSent: @escaping (UInt64) -> Void,
         onFailure: @escaping () -> Void, sendBatch: @escaping SendBatch) {
        self.codec = codec
        self.onSent = onSent
        self.onFailure = onFailure
        self.sendBatch = sendBatch
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.pump() }
        timer.activate()
    }

    deinit { timer.cancel() }

    /// 拒绝超限帧时还未提交任何分片，由调用方立即处理回退。
    public func enqueue(_ payload: Data, sequence: UInt64, tier: StreamQualityTier) -> Bool {
        guard !stopped, sequence > 0, tier != .idle, !payload.isEmpty, frames.count < 4,
              payload.count <= VideoDatagramCodec.maxFrameBytes - frames.reduce(0, { $0 + $1.payload.count })
        else { return false }

        // 编码器控制长期码率。为大关键帧短时提速，目标约 140 ms 发完。
        // 局域网保留较高起始速率，低带宽档限制峰值，超时的大帧交给 TCP。
        let peak = tier.peakBytesPerSecond
        let rate = tier == .lanReference
            ? peak * 5 / 2
            : max(peak * 3 / 2, 180_000, min(payload.count * 8, max(900_000, peak * 5)))
        let frame = Frame(payload: payload, sequence: sequence, bytesPerSecond: rate)
        guard frames.reduce(frame.remainingSeconds, { $0 + $1.remainingSeconds }) <= 0.4 else { return false }
        frames.append(frame)
        if frames.count == 1 && retransmission == nil { schedule(nextBurst) }
        return true
    }

    /// 在下一批开始前优先补齐队首缺片。只保留一项补发，不重复发送 TCP 进度标记。
    public func repair(_ payload: Data, sequence: UInt64, indices: [Int]) -> Bool {
        guard !stopped, sequence > 0, retransmission == nil,
              (1...VideoDatagramCodec.maxFrameBytes).contains(payload.count),
              (1...32).contains(indices.count), Set(indices).count == indices.count,
              indices.allSatisfy({ (0...((payload.count - 1) / Self.fragmentBytes)).contains($0) })
        else { return false }
        retransmission = Frame(payload: payload, sequence: sequence, indices: indices,
                               bytesPerSecond: max(2_000_000, frames.first?.bytesPerSecond ?? 0))
        if outstanding == 0 { schedule(nextBurst) }
        return true
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        timer.cancel()
        frames.removeAll()
        retransmission = nil
    }

    private func fail() {
        guard !stopped else { return }
        stop()
        onFailure()
    }

    private func schedule(_ deadline: DispatchTime) {
        wakeTime = deadline
        timer.schedule(deadline: deadline, leeway: .microseconds(80))
    }

    private func pump() {
        guard !stopped, let frame = retransmission ?? frames.first else { return }
        let now = DispatchTime.now()
        guard now >= wakeTime else { schedule(wakeTime); return }
        // 未完成上一批时，定时器只承担阻塞超时检查。
        guard outstanding == 0, now < frame.deadline else { fail(); return }

        // 一批约 1 ms 流量，最多 16 个未完成的数据报。调度迟到时不积攒突发额度。
        let burst = min(16, max(1, frame.bytesPerSecond / 1_000_000))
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
            )) else { fail(); return }
            bytes += packet.count + Self.networkHeaders
            packets.append(packet)
        }
        frame.cursor = end
        outstanding = packets.count
        nextBurst = now + .nanoseconds(bytes * 1_000_000_000 / frame.bytesPerSecond)
        schedule(min(frame.deadline, now + .milliseconds(65)))
        sendBatch(packets) { [weak self, weak frame] success in
            guard let self, let frame, !self.stopped else { return }
            guard success else { self.fail(); return }
            self.outstanding -= 1
            guard self.outstanding == 0 else { return }
            // 串行队列繁忙时，迟到的完成回调可能排在超时事件之前。
            guard DispatchTime.now() < self.wakeTime else { self.fail(); return }
            if frame.cursor == frame.count {
                if frame.indices != nil {
                    self.retransmission = nil
                } else {
                    self.frames.removeFirst()
                    self.onSent(frame.sequence)
                }
            }
            guard !self.stopped else { return }
            let next = self.retransmission ?? self.frames.first
            self.schedule(next == nil ? .distantFuture : self.nextBurst)
        }
    }
}
