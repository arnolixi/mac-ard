/// 一个采集流的实际输入和编码尺寸。逻辑点只用于布局和输入坐标。
public struct CapturePlan: Equatable, Sendable {
    public let displayID: UInt32
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let sourcePixelWidth: Int
    public let sourcePixelHeight: Int
    public let width: Int
    public let height: Int
    public let tier: StreamQualityTier
    public let preferHEVC: Bool
    public let includesCursor: Bool

    public init(request: StreamConfigRequest, displayID: UInt32, logicalWidth: Int, logicalHeight: Int,
                sourcePixelWidth: Int, sourcePixelHeight: Int) {
        self.displayID = displayID
        self.sourcePixelWidth = sourcePixelWidth
        self.sourcePixelHeight = sourcePixelHeight
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        tier = request.tier
        preferHEVC = request.preferHEVC
        includesCursor = request.wantsEmbeddedCursor == true && tier != .wallPreview && tier != .idle

        let w = Double(max(320, sourcePixelWidth))
        let h = Double(max(240, sourcePixelHeight))
        var scale = min(1, Double(tier.maxLongEdgePixels) / max(w, h))
        if tier != .lanReference, request.viewportPixelWidth >= 320, request.viewportPixelHeight >= 240 {
            let fit = min(Double(request.viewportPixelWidth) / w, Double(request.viewportPixelHeight) / h)
            scale = min(scale, fit * 1.1)
        }
        width = max(320, Int((w * scale).rounded()) & ~1)
        height = max(200, Int((h * scale).rounded()) & ~1)
    }

    /// 仅码率或编码偏好变化时可以复用原始采集帧。切换显示器、尺寸、像素格式或帧率时不行。
    public func canReuseCapture(from old: CapturePlan) -> Bool {
        displayID == old.displayID && width == old.width && height == old.height
            && logicalWidth == old.logicalWidth && logicalHeight == old.logicalHeight
            && includesCursor == old.includesCursor
            && tier.usesChroma444 == old.tier.usesChroma444 && tier.maxFPS == old.tier.maxFPS
    }
}
