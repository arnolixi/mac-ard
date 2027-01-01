import CoreGraphics

/// 所有矩形都使用画布坐标。只有远端光标随视频送达时才允许隐藏本机箭头。
enum RemoteCursorRegion {
    static func button(_ number: Int, extended: Bool) -> UInt8? {
        guard number == 2 || (extended && (3...4).contains(number)) else { return nil }
        return UInt8(number)
    }

    static func presentationReady(hasReference: Bool, rendering: Bool, layerReady: Bool?) -> Bool {
        hasReference && rendering && layerReady != false
    }

    static func canAlign(point: CGPoint, region: CGRect?, heldInput: Bool, buttons: Int,
                         editingText: Bool) -> Bool {
        !heldInput && buttons == 0 && !editingText && region?.contains(point) == true
    }

    static func rect(includesCursor: Bool, displayReady: Bool, controlling: Bool, localInteraction: Bool,
                     video: CGRect, visible: CGRect, content: CGRect) -> CGRect? {
        guard includesCursor, displayReady, controlling, !localInteraction else { return nil }
        let area = video.intersection(visible).intersection(content)
        return area.width > 1 && area.height > 1 ? area : nil
    }
}

/// 仅在实际移动远端指针后等待新画面。时钟使用本机单调时间，连续移动不会延后第一次检查。
struct RemoteCursorWatch {
    enum Action: Equatable {
        case idle
        case checkAfter(Double)
        case requestRefresh
        case suspendUntilKeyFrame
    }

    private var waitingSince: Double?
    private var lastMovement = 0.0
    private var timeout = 0.0
    private var fallbackSince: Double?
    private var requestedRecovery = false
    var usesLocalCursor: Bool { fallbackSince != nil }

    mutating func moved(at now: Double, rttMs: Int) -> Double? {
        lastMovement = now
        guard waitingSince == nil else { return nil }
        waitingSince = now
        timeout = min(0.85, max(0.25, 0.12 + Double(rttMs) * 0.003))
        return timeout
    }

    mutating func check(at now: Double, lastFrame: Double) -> Action {
        guard let start = waitingSince else { return .idle }
        if lastFrame >= lastMovement {
            self = Self()
            return .idle
        }
        if let fallbackSince {
            if lastFrame > fallbackSince {
                self.fallbackSince = nil
                requestedRecovery = false
                waitingSince = lastFrame
                return .checkAfter(timeout)
            }
            if !requestedRecovery && now - fallbackSince >= max(1.5, timeout * 3) {
                requestedRecovery = true
                return .suspendUntilKeyFrame
            }
            return .checkAfter(0.10)
        }
        let remaining = max(start, lastFrame) + timeout - now
        if remaining > 0.001 { return .checkAfter(remaining) }
        fallbackSince = now
        return .requestRefresh
    }
}

/// 将高精度滚动量变成可发送的整数像素，两个方向分别保留不足一像素的余量。
struct RemoteScrollAccumulator {
    struct Delta: Equatable {
        let x: Float
        let y: Float
        let phase: UInt8
        let momentum: UInt8
    }

    private var x = 0.0
    private var y = 0.0
    private var scrolling = false
    private var coasting = false

    // 对应 NSEvent.Phase 的 began、ended、cancelled 和 mayBegin。
    private static let begin: UInt8 = 1 | 32
    private static let end: UInt8 = 8 | 16

    mutating func consume(dx: Double, dy: Double, precise: Bool, phase: UInt8, momentum: UInt8,
                          extended: Bool) -> Delta? {
        guard dx.isFinite, dy.isFinite else { return nil }
        let flags = phase | momentum
        if flags & Self.begin != 0 || !precise { x = 0; y = 0 }
        x += dx * (precise ? 1 : 14)
        y += dy * (precise ? 1 : 14)
        let final = flags & Self.end != 0 || !precise
        let wholeX = final ? x.rounded() : x.rounded(.towardZero)
        let wholeY = final ? y.rounded() : y.rounded(.towardZero)
        x = final ? 0 : x - wholeX
        y = final ? 0 : y - wholeY
        if extended {
            if phase != 0 { scrolling = phase & Self.end == 0 }
            if momentum != 0 { coasting = momentum & Self.end == 0 }
        }
        guard wholeX != 0 || wholeY != 0 || (extended && flags & (Self.begin | Self.end) != 0) else { return nil }
        return Delta(x: Float(wholeX), y: Float(wholeY), phase: extended ? phase : 0, momentum: extended ? momentum : 0)
    }

    mutating func cancel() -> Delta? {
        defer { self = Self() }
        guard scrolling || coasting else { return nil }
        return Delta(x: 0, y: 0, phase: scrolling ? 16 : 0, momentum: coasting ? 8 : 0)
    }
}
