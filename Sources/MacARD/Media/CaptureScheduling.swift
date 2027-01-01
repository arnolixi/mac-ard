import Dispatch
import Foundation

/// 每条采集流只保留最新的一次采样。时间由调用方传入，超时和网络恢复通知共用同一状态。
struct CaptureDeliverySchedule {
    enum Step: Equatable {
        case motion
        case firstPolish
        case deepPolish
    }

    private(set) var pending: Step?
    private(set) var deadline: DispatchTime?
    private(set) var sampledAt: DispatchTime?
    private var polish = false
    private var retryMs = 0

    /// 返回是否有未交付的旧动态帧被覆盖，供统计实际跳过的采样。
    mutating func sample(at now: DispatchTime, submitted: Bool, polish: Bool) -> Bool {
        let replaced = pending == .motion
        sampledAt = now
        self.polish = polish
        if submitted {
            afterMotion(at: now)
        } else if !replaced {
            pending = .motion
            retryMs = 8
            deadline = now + .milliseconds(retryMs)
        }
        return replaced
    }

    mutating func take(at now: DispatchTime, canSubmit: Bool, capacityRestored: Bool) -> Step? {
        guard let step = pending, let deadline, let sampledAt,
              now >= deadline || (capacityRestored && retryMs > 0) else { return nil }
        guard canSubmit else {
            retryMs = min(250, max(8, retryMs * 2))
            self.deadline = now + .milliseconds(retryMs)
            return nil
        }
        retryMs = 0
        switch step {
        case .motion:
            afterMotion(at: now)
        case .firstPolish:
            pending = .deepPolish
            // 拥塞解除后先交付动态帧，再分散发送两级精修，避免挤在同一批次。
            self.deadline = max(sampledAt + .milliseconds(420), now + .milliseconds(140))
        case .deepPolish:
            pending = nil
            self.deadline = nil
        }
        return step
    }

    private mutating func afterMotion(at now: DispatchTime) {
        retryMs = 0
        pending = polish ? .firstPolish : nil
        deadline = polish ? now + .milliseconds(140) : nil
    }
}

/// 采集和编码分别运行在串行队列上。尚未开始编码的精修可以被更新的采样撤销。
final class CapturePolishTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    func cancel() { lock.withLock { valid = false } }
    var isCurrent: Bool { lock.withLock { valid } }
}

/// 采集失败与编码失败分开计数，避免一次暂时的编码故障同时改变采集方式与色度。
struct CaptureRetryPolicy {
    static let delays: [TimeInterval] = [0.25, 0.5, 1, 2]
    private(set) var attempts = 0
    private(set) var fallbackLevel = 0
    private(set) var alternateCapture = false
    private var encodingFailures = 0

    mutating func retry(at now: DispatchTime, firstKeyFrameAt: DispatchTime?,
                        encoding: Bool, hadStream: Bool, prefers444: Bool) -> TimeInterval? {
        if let firstKeyFrameAt, now >= firstKeyFrameAt + .seconds(10) { self = Self() }
        guard attempts < Self.delays.count else { return nil }
        let delay = Self.delays[attempts]
        attempts += 1
        if encoding {
            encodingFailures += 1
            fallbackLevel = prefers444 ? min(2, encodingFailures - 1) : 1
        } else if hadStream {
            alternateCapture = true
        }
        return delay
    }
}
