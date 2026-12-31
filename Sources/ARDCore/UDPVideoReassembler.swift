import Foundation

/// 每条 UDP 视频流独立维护。帧序号从 1 开始，分片下标从 0 开始。
/// 所有时间来自同一单调时钟。失败后由调用方切回 TCP，新流使用新实例。
public struct UDPVideoReassembler: Sendable {
    public enum Result: Equatable, Sendable {
        case waiting
        case frames([Data])
        case failed
    }

    private static let window = 8
    private static let byteLimit = 2 * VideoDatagramCodec.maxFrameBytes
    private static let stallTimeout: TimeInterval = 0.080
    private static let assemblyTimeout: TimeInterval = 0.600
    private static let reorderDelay: TimeInterval = 0.012
    private static let repairLimit = 32

    static func repairGrace(forRTT rtt: TimeInterval) -> TimeInterval {
        let clampedRTT = rtt.isFinite ? max(0, min(rtt, 0.500)) : 0
        return min(0.360, max(0.068, clampedRTT * 2.2 + 0.045))
    }

    // slots[0] 始终对应 lastDeliveredSequence + 1。后续帧先到时为缺失帧留空位，
    // 这样即使整个帧丢失，也能从第一次观察到间隙时开始计时。
    private var slots: [Slot] = []
    private var reservedBytes = 0
    private var failed = false
    public private(set) var lastDeliveredSequence: UInt64 = 0
    public var hasPendingFrames: Bool { !slots.isEmpty }

    public init() {}

    public mutating func receive(_ datagram: VideoDatagram, now: TimeInterval) -> Result {
        guard tick(now: now) != .failed else { return .failed }
        guard case let .fragment(sequence, index, totalBytes, payload) = datagram else { return .waiting }
        guard sequence != 0 else { return fail() }
        guard sequence > lastDeliveredSequence else { return .waiting }

        guard VideoDatagramCodec.validFragment(index, totalBytes, payload.count),
              let position = reserve(through: sequence, now: now) else { return fail() }

        if slots[position].bytes.isEmpty {
            guard reservedBytes + totalBytes <= Self.byteLimit else { return fail() }
            reservedBytes += totalBytes
            slots[position].allocate(totalBytes: totalBytes)
        }
        guard slots[position].bytes.count == totalBytes,
              slots[position].insert(payload, at: index, now: now) else { return fail() }

        var ready: [Data] = []
        while slots.first?.complete == true {
            let data = slots.removeFirst().bytes
            reservedBytes -= data.count
            lastDeliveredSequence += 1
            ready.append(data)
        }
        if !ready.isEmpty, slots.first?.complete == false {
            // 队首补片刚完成并推进窗口后，给新晋队首留出发起补片请求的调度窗口。
            slots[0].stallDeadline = max(slots[0].stallDeadline, now + Self.reorderDelay + 0.024)
        }
        return ready.isEmpty ? .waiting : .frames(ready)
    }

    /// TCP 进度通知可发现末尾整帧丢失。重复通知不延长已有帧的等待时间。
    public mutating func noteSent(through sequence: UInt64, totalBytes: Int? = nil, now: TimeInterval) -> Result {
        guard tick(now: now) != .failed else { return .failed }
        guard sequence > lastDeliveredSequence else { return .waiting }
        guard let last = reserve(through: sequence, now: now) else { return fail() }
        // 鼠标或光标变化常常只产生一个分片。即使整帧都丢了，仍能按 TCP 通知补发小帧。
        if let totalBytes {
            guard (1...VideoDatagramCodec.maxFrameBytes).contains(totalBytes) else { return fail() }
            if slots[last].bytes.isEmpty {
                guard reservedBytes + totalBytes <= Self.byteLimit else { return fail() }
                reservedBytes += totalBytes
                slots[last].allocate(totalBytes: totalBytes)
            } else if slots[last].bytes.count != totalBytes {
                return fail()
            }
        }
        for position in 0...last where slots[position].sentAt == nil {
            slots[position].sentAt = now
        }
        return .waiting
    }

    /// 只对确认发完、已知大小且仅缺少量分片的队首帧请求一次补发，并按实时 RTT 赋予补片回程宽限期。
    public mutating func takeRepairRequest(now: TimeInterval, rtt: TimeInterval = 0) -> (sequence: UInt64, indices: [Int])? {
        guard !isExpired(now: now),
              let first = slots.first, !first.requestedRepair, let sentAt = first.sentAt,
              (1...Self.repairLimit).contains(first.missing),
              now >= max(sentAt, first.lastProgress) + Self.reorderDelay else { return nil }
        slots[0].requestedRepair = true
        slots[0].stallDeadline = max(slots[0].stallDeadline, now + Self.repairGrace(forRTT: rtt))
        return (lastDeliveredSequence + 1, first.received.indices.filter { !first.received[$0] })
    }

    public mutating func tick(now: TimeInterval) -> Result {
        isExpired(now: now) ? fail() : .waiting
    }

    // 查询补发时不消费超时，只有能向调用方返回 .failed 的入口才清空缓冲区。
    private func isExpired(now: TimeInterval) -> Bool {
        if failed || !now.isFinite { return true }
        let headRepairDeadline = (slots.first?.requestedRepair == true) ? slots.first?.stallDeadline : nil
        for (index, slot) in slots.enumerated() where !slot.complete {
            if now >= slot.startedAt + Self.assemblyTimeout { return true }
            let effectiveStall = (index > 0 && headRepairDeadline != nil)
                ? max(slot.stallDeadline, headRepairDeadline!)
                : slot.stallDeadline
            if now >= effectiveStall { return true }
        }
        return false
    }

    private mutating func reserve(through sequence: UInt64, now: TimeInterval) -> Int? {
        let distance = sequence - lastDeliveredSequence
        guard distance <= UInt64(Self.window) else { return nil }
        while slots.count < Int(distance) {
            slots.append(Slot(startedAt: now, lastProgress: now, stallDeadline: now + Self.stallTimeout))
        }
        return Int(distance) - 1
    }

    private mutating func fail() -> Result {
        failed = true
        slots.removeAll()
        reservedBytes = 0
        return .failed
    }

    private struct Slot: Sendable {
        let startedAt: TimeInterval
        var lastProgress: TimeInterval
        var stallDeadline: TimeInterval
        var sentAt: TimeInterval?
        var requestedRepair = false
        var bytes = Data()
        var received: [Bool] = []
        var missing = 0
        var complete: Bool { !bytes.isEmpty && missing == 0 }

        mutating func allocate(totalBytes: Int) {
            bytes = Data(count: totalBytes)
            missing = 1 + (totalBytes - 1) / VideoDatagramCodec.fragmentBytes
            received = Array(repeating: false, count: missing)
        }

        mutating func insert(_ payload: Data, at index: Int, now: TimeInterval) -> Bool {
            let start = index * VideoDatagramCodec.fragmentBytes
            let range = start..<(start + payload.count)
            if received[index] {
                return bytes[range].elementsEqual(payload)
            }
            // 直接修改数组内的 Slot，固定大小的帧缓冲每次只写入一个分片。
            bytes.replaceSubrange(range, with: payload)
            received[index] = true
            missing -= 1
            lastProgress = now
            stallDeadline = max(stallDeadline, now + UDPVideoReassembler.stallTimeout)
            if index == received.count - 1 && sentAt == nil { sentAt = now }
            return true
        }
    }
}
