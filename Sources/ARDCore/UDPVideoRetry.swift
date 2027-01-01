import Dispatch
import Foundation

/// 单帧超限时，等 TCP 同步帧确认后再试 UDP。真正的断路仍沿用长退避。
public struct UDPVideoRetry {
    private var pending = false
    private var syncTimestamp: UInt64?
    private var previousOversize: DispatchTime?
    private var count = 0

    public init() {}

    public mutating func didFallBack(_ reason: UDPVideoFallbackReason?, at now: DispatchTime) {
        pending = reason == .frameTooLarge || reason == .frameOverBudget
        syncTimestamp = nil
        guard pending else { return }
        if let previousOversize, now < previousOversize + .seconds(120) {
            count = min(count + 1, 4)
        } else {
            count = 1
        }
        previousOversize = now
    }

    public mutating func sentTCPSyncFrame(_ timestamp: UInt64) {
        if pending && syncTimestamp == nil { syncTimestamp = timestamp }
    }

    /// 回执仅使用已有的 receivedKeyFrame，不改变旧端切换顺序或视频序号。
    public mutating func confirm(_ timestamp: UInt64) -> TimeInterval? {
        guard pending, syncTimestamp == timestamp else { return nil }
        pending = false
        syncTimestamp = nil
        switch count {
        case 1: return 1
        case 2: return 4
        case 3: return 15
        default: return nil
        }
    }

    public mutating func resetBoundary() {
        pending = false
        syncTimestamp = nil
    }
}
