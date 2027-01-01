import ARDCore
import Foundation

/// 只有整个帧还没进入编码器时才能替换它。编码后的 P 帧必须保留参考链。
final class LatestVideoSample<Sample>: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var pending: (sample: Sample, polish: Bool)?
    private var forceKeyFrame = false
    private var waitingForNewer = false

    /// 同步隔离配置边界，旧的异步回调不能取走下次订阅的像素。
    @discardableResult
    func reset() -> UInt64 {
        lock.withLock {
            epoch &+= 1
            pending = nil
            forceKeyFrame = false
            waitingForNewer = false
            return epoch
        }
    }

    func requestKeyFrame() { lock.withLock { forceKeyFrame = true } }

    func offer(_ sample: Sample, polish: Bool) -> (wake: Bool, coalesced: Bool) {
        lock.withLock {
            if polish && pending?.polish == false { return (false, true) }
            let replaced = pending != nil
            let wake = !replaced || waitingForNewer || (pending?.polish == true && !polish)
            pending = (sample, polish)
            waitingForNewer = false
            return (wake, replaced)
        }
    }

    /// 编码器仍有一帧在处理时，给下一次采样优先权。无后续采样则由限时任务提交尾帧。
    func waitForNewer(epoch: UInt64) -> Bool {
        lock.withLock {
            guard self.epoch == epoch, pending?.polish == false, !forceKeyFrame else { return false }
            waitingForNewer = true
            return true
        }
    }

    func take(epoch: UInt64, allowPolish: Bool) -> (sample: Sample, force: Bool)? {
        lock.withLock {
            guard epoch == self.epoch, let pending, !pending.polish || allowPolish else { return nil }
            let force = forceKeyFrame
            self.pending = nil
            waitingForNewer = false
            forceKeyFrame = false
            return (pending.sample, force)
        }
    }

    /// 重建时沿用触发校验失败的像素，若已有更新画面则以新画面为准。
    func retry(_ sample: Sample, epoch: UInt64) {
        lock.withLock {
            guard self.epoch == epoch else { return }
            if pending == nil || pending?.polish == true { pending = (sample, false) }
            forceKeyFrame = true
        }
    }
}

/// 第一条路径沿用正常实时硬件配置。再试时明确指定 BGRA 输入和硬件编码。
struct VideoEncodingPolicy {
    enum Profile: Equatable {
        case main444, explicit444, main, h264

        var requires444: Bool { self == .main444 || self == .explicit444 }
        var name: String {
            switch self {
            case .main444, .explicit444: return "Main444"
            case .main: return "Main"
            case .h264: return "High"
            }
        }
    }

    private(set) var profile: Profile
    private(set) var reason: String?
    private(set) var retries = 0
    private(set) var nextProbe: DispatchTime?
    private var probes = 0
    private let wants444: Bool

    init(plan: CapturePlan, fallbackLevel: Int) {
        wants444 = plan.preferHEVC && plan.tier.usesChroma444
        if wants444 && fallbackLevel == 0 {
            profile = .main444
        } else if plan.preferHEVC && fallbackLevel < (wants444 ? 2 : 1) {
            profile = .main
        } else {
            profile = .h264
        }
        if plan.tier.usesChroma444 && !plan.preferHEVC {
            reason = "当前会话选择了 H.264"
        } else if wants444 && fallbackLevel > 0 {
            reason = "连续编码异常，临时使用兼容格式"
        }
    }

    /// 仅当前候选失败后推进，不能把一次临时失败记作整条连接永久不支持。
    mutating func failed(_ message: String) -> Bool {
        switch profile {
        case .main444:
            retries += 1
            reason = message
            profile = .explicit444
        case .explicit444:
            reason = message
            profile = .main
        case .main:
            if reason == nil { reason = message }
            profile = .h264
        case .h264: return false
        }
        return true
    }

    /// 每次关键帧都复核实际参数。未验证的 Main444 不能成为后续参考帧。
    mutating func acceptKeyFrame(_ chroma: VideoChromaFormat?, at now: DispatchTime) -> Bool {
        if profile.requires444 {
            guard chroma == .yuv444 else { return false }
            reason = nil
            nextProbe = nil
        } else if wants444 && nextProbe == nil && probes < 2 {
            nextProbe = now + .seconds(probes == 0 ? 20 : 90)
        }
        return true
    }

    /// 仅在已有新像素、可排空旧帧的边界重试，不为静态桌面额外唤醒采集。
    mutating func beginProbeIfDue(at now: DispatchTime) -> Bool {
        guard let nextProbe, now >= nextProbe else { return false }
        self.nextProbe = nil
        probes += 1
        retries += 1
        profile = .main444
        return true
    }
}
