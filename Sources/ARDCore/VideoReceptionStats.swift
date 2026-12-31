import Dispatch

/// 每个连接在接收队列维护一份，只统计已解析的视频包。
public struct VideoReceptionStats: Sendable {
    public struct Format: Equatable, Sendable {
        public let codec: VideoCodecKind
        public let encodedWidth: UInt16
        public let encodedHeight: UInt16
        public let logicalWidth: UInt16
        public let logicalHeight: UInt16

        /// 逻辑桌面本身大于预览上限，编码帧却只有缩略图大小。
        public var looksLikeWallPreview: Bool {
            let limit = StreamQualityTier.wallPreview.maxLongEdgePixels
            return encodedWidth > 0 && encodedHeight > 0
                && Int(max(encodedWidth, encodedHeight)) <= limit
                && Int(max(logicalWidth, logicalHeight)) > limit
        }
    }

    public struct Rates: Equatable, Sendable {
        public let mbps: Double
        public let fps: Double
        public static let zero = Rates(mbps: 0, fps: 0)
    }

    private var lastFormat: Format?
    private var intervalStart: DispatchTime
    private var bytes = 0
    private var frames = 0

    public init(start: DispatchTime = .now()) {
        intervalStart = start
    }

    /// 只在首帧或格式发生变化时通知 UI，不保留视频数据。
    public mutating func record(_ packet: VideoPacket, payloadBytes: Int) -> Format? {
        bytes += payloadBytes
        frames += 1
        let format = Format(
            codec: packet.codec,
            encodedWidth: packet.encodedWidth,
            encodedHeight: packet.encodedHeight,
            logicalWidth: packet.logicalWidth,
            logicalHeight: packet.logicalHeight
        )
        guard format != lastFormat else { return nil }
        lastFormat = format
        return format
    }

    /// 使用单调时钟的实际间隔，避免调度延迟被计入下一秒的流量。
    public mutating func sample(at end: DispatchTime = .now()) -> Rates? {
        guard end > intervalStart else { return nil }
        let seconds = Double(end.uptimeNanoseconds - intervalStart.uptimeNanoseconds) / 1_000_000_000
        let rates = Rates(mbps: Double(bytes) * 8 / 1_000_000 / seconds, fps: Double(frames) / seconds)
        intervalStart = end
        bytes = 0
        frames = 0
        return rates
    }
}

public extension VideoPacket {
    var looksLikeWallPreview: Bool {
        VideoReceptionStats.Format(
            codec: codec,
            encodedWidth: encodedWidth,
            encodedHeight: encodedHeight,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight
        ).looksLikeWallPreview
    }
}
