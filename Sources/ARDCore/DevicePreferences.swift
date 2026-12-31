import Foundation

/// nil 表示沿用全局值。窗口缩放的自动模式为窗口等比、全屏铺满。
public struct DevicePreferences: Codable, Equatable, Sendable {
    public var qualityTier: StreamQualityTier?
    public var preferHEVC: Bool?
    public var adaptiveResolution: Bool?
    public var scalingMode: CanvasScalingMode?
    public var clipboardSync: Bool?

    public init() {}

    public struct VideoSettings: Equatable, Sendable {
        public let tier: StreamQualityTier
        public let preferHEVC: Bool
        public let adaptiveResolution: Bool
    }

    public func videoSettings(defaultTier: StreamQualityTier, preferHEVC: Bool, adaptiveResolution: Bool) -> VideoSettings {
        let selectable = StreamQualityTier.remoteSelectableTiers
        let tier = [qualityTier, defaultTier].compactMap { $0 }.first { selectable.contains($0) } ?? .balanced5M
        return VideoSettings(
            tier: tier,
            preferHEVC: self.preferHEVC ?? preferHEVC,
            adaptiveResolution: tier != .lanReference && (self.adaptiveResolution ?? adaptiveResolution)
        )
    }

    public func allowsClipboard(globalEnabled: Bool) -> Bool {
        globalEnabled && (clipboardSync ?? true)
    }
}
