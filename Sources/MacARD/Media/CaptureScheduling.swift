import Dispatch
import Foundation
import CoreGraphics
import CoreMedia

/// ScreenCaptureKit 随画面附带的像素变化区域和 WindowServer 显示时刻。
enum CaptureFrameMetadata {
    /// 仅判定小范围重绘，不推断光标位置或形状。元数据缺失或异常时按普通变化处理。
    static func hasMinorDamage(_ dirtyRects: Any?, width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, let rects = dirtyRects as? NSArray, rects.count <= 4 else { return false }
        // 允许光标旧位置和新位置分别重绘，即使两块相距很远，也只计算实际重绘面积。
        // 限制总面积在画面 0.5% 和两块 128×128 像素之内，排除整行滚动和窗口移动。
        let limit = min(CGFloat(width) * CGFloat(height) / 200, 2 * 128 * 128)
        var area: CGFloat = 0
        for value in rects {
            guard let rect = value as? CGRect,
                  rect.origin.x >= 0, rect.origin.y >= 0,
                  rect.size.width > 0, rect.size.height > 0,
                  rect.size.width <= 192, rect.size.height <= 192,
                  rect.maxX <= CGFloat(width), rect.maxY <= CGFloat(height) else { return false }
            area += rect.width * rect.height
            if area > limit { return false }
        }
        return true
    }

    /// displayTime 是 mach_absolute_time 计数，Apple Silicon 上不等于纳秒。
    static func displayTime(_ value: Any?, now: DispatchTime = .now()) -> DispatchTime? {
        guard let ticks = value as? UInt64, ticks > 0, ticks <= mach_absolute_time() else { return nil }
        let host = CMClockMakeHostTimeFromSystemUnits(ticks)
        let ns = CMTimeConvertScale(host, timescale: 1_000_000_000, method: .roundTowardZero)
        guard ns.isNumeric, ns.value > 0, UInt64(ns.value) <= now.uptimeNanoseconds else { return nil }
        return DispatchTime(uptimeNanoseconds: UInt64(ns.value))
    }
}

/// 每条采集流只保留最新的一次采样。时间由调用方传入，超时和网络恢复通知共用同一状态。
struct CaptureDeliverySchedule {
    enum Step: Equatable {
        case motion
        case firstPolish
        case deepPolish
    }

    var pending: Step? { motionDeadline == nil ? polishStep : .motion }
    var deadline: DispatchTime? { motionDeadline ?? polishDeadline }
    // 精修耗时以最近一次显著内容变化计，送编时始终使用最新的像素和显示时刻。
    private(set) var sampledAt: DispatchTime?
    private var motionDeadline: DispatchTime?
    private var polishStep: Step?
    private var polishDeadline: DispatchTime?
    private var retryMs = 0

    /// 返回是否有未交付的旧动态帧被覆盖，供统计实际跳过的采样。
    mutating func sample(at now: DispatchTime, submitted: Bool, polish: Bool, minorDamage: Bool = false) -> Bool {
        let replaced = motionDeadline != nil
        // 小范围移动继续正常送编，既不推迟当前的两级精修，也不重启已完成的一轮。
        if !minorDamage || !polish || sampledAt == nil {
            sampledAt = now
            polishStep = polish ? .firstPolish : nil
            polishDeadline = nil
        }
        if submitted {
            afterMotion(at: now)
        } else if !replaced {
            retryMs = 8
            motionDeadline = now + .milliseconds(retryMs)
        }
        return replaced
    }

    mutating func take(at now: DispatchTime, canSubmit: Bool, capacityRestored: Bool) -> Step? {
        guard let step = pending, let deadline, let sampledAt,
              now >= deadline || (capacityRestored && retryMs > 0) else { return nil }
        guard canSubmit else {
            retryMs = min(250, max(8, retryMs * 2))
            if step == .motion {
                motionDeadline = now + .milliseconds(retryMs)
            } else {
                polishDeadline = now + .milliseconds(retryMs)
            }
            return nil
        }
        retryMs = 0
        switch step {
        case .motion:
            afterMotion(at: now)
        case .firstPolish:
            polishStep = .deepPolish
            // 拥塞解除后先交付动态帧，再分散发送两级精修，避免挤在同一批次。
            polishDeadline = max(sampledAt + .milliseconds(420), now + .milliseconds(140))
        case .deepPolish:
            polishStep = nil
            polishDeadline = nil
        }
        return step
    }

    private mutating func afterMotion(at now: DispatchTime) {
        retryMs = 0
        motionDeadline = nil
        if polishStep == .firstPolish, polishDeadline == nil {
            polishDeadline = now + .milliseconds(140)
        }
    }
}

/// 采集和编码分别运行在串行队列上。尚未开始编码的精修可以被更新的采样撤销。
final class CapturePolishTicket: @unchecked Sendable {
    let step: CaptureDeliverySchedule.Step
    private let lock = NSLock()
    private var valid = true

    init(_ step: CaptureDeliverySchedule.Step = .firstPolish) { self.step = step }

    /// 送编与取消竞争同一张票。只有尚未被编码线程取走的阶段才允许转给新像素。
    func claim() -> Bool {
        lock.withLock {
            guard valid else { return false }
            valid = false
            return true
        }
    }

    func cancel() { _ = claim() }
    func replacingSample() -> CapturePolishTicket? { claim() ? CapturePolishTicket(step) : nil }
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
