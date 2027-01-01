import Foundation

/// 在被控端用同一个单调时钟比较实际注入与 WindowServer 更新。
/// 只保存匿名编号和时刻。静止画面的重新编码不算新的输入反馈。
public struct InputFeedbackFence {
    private var pending: [(id: UInt64, posted: DispatchTime)] = []

    public init() {}

    public mutating func posted(_ id: UInt64, at instant: DispatchTime) {
        guard id > 0 else { return }
        if pending.count >= 12 { pending.removeFirst() }
        pending.append((id, instant))
    }

    public mutating func match(displayTime: DispatchTime?, now: DispatchTime) -> [UInt64] {
        guard !pending.isEmpty, let displayTime, displayTime <= now else { return [] }
        var matches: [UInt64] = []
        pending.removeAll { probe in
            if now > probe.posted + 3 { return true }
            guard displayTime >= probe.posted else { return false }
            matches.append(probe.id)
            return true
        }
        return matches
    }
}

/// 主控按采样编号和视频时间戳关联，TCP 控制消息和 UDP 画面任一方可以先到。
/// 两个端点的绝对时钟无需同步。截止到视频提交给系统渲染器，不推断物理屏刷新时刻。
public struct InputFeedbackTracker {
    public struct Summary: Equatable, Sendable {
        public let count: Int
        public let medianMs: Double
        public let p95Ms: Double
    }
    private struct Probe {
        let start: DispatchTime
        var frame: UInt64?
    }
    private var probes: [UInt64: Probe] = [:]
    private var frames: [(pts: UInt64, at: DispatchTime)] = []
    private var samples: [(value: Double, at: DispatchTime)] = []
    private var nextID: UInt64 = 0
    private var nextSample = DispatchTime(uptimeNanoseconds: 0)

    public init() {}

    public mutating func reset() {
        probes.removeAll()
        frames.removeAll()
        samples.removeAll()
        nextSample = DispatchTime(uptimeNanoseconds: 0)
    }

    public mutating func begin(at now: DispatchTime) -> UInt64? {
        guard now >= nextSample else { return nil }
        expire(at: now)
        nextSample = now + .milliseconds(300)
        nextID &+= 1
        probes[nextID] = Probe(start: now)
        return nextID
    }

    public mutating func acknowledge(id: UInt64, timestampUs: UInt64, at now: DispatchTime) {
        guard let probe = probes[id], now <= probe.start + 3, probe.frame == nil else { return }
        if let frame = frames.first(where: { $0.pts == timestampUs && $0.at >= probe.start }) {
            resolve(id, at: frame.at)
        } else {
            probes[id]?.frame = timestampUs
        }
    }

    public mutating func submitted(timestampUs: UInt64, at instant: DispatchTime) {
        guard !probes.isEmpty else { return }
        expire(at: instant)
        guard !probes.isEmpty else { return }
        if frames.count >= 180 { frames.removeFirst() }
        frames.append((timestampUs, instant))
        for (id, probe) in probes where probe.frame == timestampUs && instant >= probe.start {
            resolve(id, at: instant)
        }
    }

    private mutating func resolve(_ id: UInt64, at instant: DispatchTime) {
        guard let probe = probes.removeValue(forKey: id), instant >= probe.start, instant <= probe.start + 3 else { return }
        let ms = Double(instant.uptimeNanoseconds - probe.start.uptimeNanoseconds) / 1_000_000
        if samples.count >= 60 { samples.removeFirst() }
        samples.append((ms, instant))
        if probes.isEmpty { frames.removeAll(keepingCapacity: true) }
    }

    private mutating func expire(at instant: DispatchTime) {
        probes = probes.filter { $0.value.start + 3 >= instant }
        if probes.isEmpty { frames.removeAll(keepingCapacity: true) }
        samples.removeAll { $0.at + 30 < instant }
    }

    public mutating func summary(at now: DispatchTime) -> Summary? {
        expire(at: now)
        let ordered = samples.map { $0.value }.sorted()
        let n = ordered.count
        guard n > 0 else { return nil }
        return Summary(count: n, medianMs: (ordered[(n - 1) / 2] + ordered[n / 2]) / 2,
                       p95Ms: ordered[(95 * n + 99) / 100 - 1])
    }
}
