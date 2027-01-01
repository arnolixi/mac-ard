import Dispatch

/// 只传递预定义的诊断原因。系统错误描述可能包含主机、路径等私有信息。
public enum UDPVideoFallbackReason: String, Sendable {
    case unsubscribed = "已停止订阅"
    case peerRequested = "对端要求切回 TCP"
    case handshakeTimeout = "UDP 协商超时"
    case probeTimeout = "UDP 探测未收到应答"
    case keepaliveTimeout = "连续两次 UDP 保活未收到应答"
    case connectionFailure = "UDP 连接中断"
    case frameTooLarge = "单帧超过 UDP 大小上限"
    case frameOverBudget = "单帧超过 UDP 发送时间预算"
    case sendQueueFailure = "UDP 发包队列拒绝帧"
    case sendFailure = "UDP 数据报发送失败"
    case batchTimeout = "UDP 发包回调超时"
    case sendDeadline = "UDP 帧发送超时"
    case ackTimeout = "视频帧确认超时"
    case repairQueueFailure = "补片入队失败"
    case repairTimeout = "补片等待超时"
    case tooManyMissing = "缺片超过单次补发上限"
    case assemblyTimeout = "UDP 组帧超时"
    case stalled = "UDP 分片接收停滞"
    case windowExceeded = "UDP 重组窗口超限"
    case invalidFrame = "UDP 视频帧数据异常"
}

/// 单次编码流的快照。时间单位毫秒，大小为完整 VideoPacket 字节数，不含传输头。
public struct VideoEncodingDiagnostics: Codable, Equatable, Sendable {
    public private(set) var encodeMs: Double?
    public private(set) var keyFrameBytes: Int?
    public private(set) var polishMs: Double?
    public private(set) var polishBytes: Int?
    public private(set) var polishStage: Int?
    public private(set) var polishElapsedMs: Double?
    public var skippedSamples = 0
    public var sourceWidth: Int?
    public var sourceHeight: Int?
    public var tier: StreamQualityTier?
    public var hardwareAccelerated: Bool?
    // 0.0.15 及以上可用，保留旧版本的综合耗时口径。
    public private(set) var motionEncodeMs: Double?
    public private(set) var queueMs: Double?
    public var verifiedChroma: String?
    public var chromaFallbackReason: String?
    public var chromaRetryCount: Int?
    public var coalescedSamples: Int?
    public var encoderProfile: String?

    public init() {}

    /// 编码时长做指数平滑。只保留最近一次关键帧和精修帧的数值，不复制或存储码流。
    public mutating func record(_ packet: VideoPacket, submittedAt: DispatchTime, completedAt: DispatchTime,
                                polishStage: Int? = nil, sampledAt: DispatchTime? = nil, queuedAt: DispatchTime? = nil) {
        guard completedAt >= submittedAt else { return }
        let milliseconds = completedAt.videoMilliseconds(since: submittedAt)
        encodeMs = encodeMs.map { $0 * 0.875 + milliseconds * 0.125 } ?? milliseconds
        if let queuedAt, queuedAt <= submittedAt, polishStage == nil {
            let delay = submittedAt.videoMilliseconds(since: queuedAt)
            queueMs = queueMs.map { $0 * 0.875 + delay * 0.125 } ?? delay
        }
        guard packet.isKeyFrame || polishStage != nil else {
            motionEncodeMs = motionEncodeMs.map { $0 * 0.875 + milliseconds * 0.125 } ?? milliseconds
            return
        }
        let bytes = packet.parameterSets.prefix(16).reduce(19 + packet.naluData.count) { $0 + 2 + $1.count }
        if packet.isKeyFrame { keyFrameBytes = bytes }
        if let polishStage {
            self.polishStage = polishStage
            polishElapsedMs = sampledAt.flatMap { $0 <= submittedAt ? completedAt.videoMilliseconds(since: $0) : nil }
            polishMs = milliseconds
            polishBytes = bytes
        }
    }
}

/// 发送方按连接统计，频繁更新只在控制队列内发生。时间取本机单调时钟。
public struct VideoSenderDiagnostics: Codable, Equatable, Sendable {
    public var encoding: VideoEncodingDiagnostics?
    /// 最近完整发送的帧从入队到首批发包的等待时间。
    public var queueMs: Double?
    /// 最近累计确认涵盖的最后一帧，从入队到 ACK 的时间，包含排队和传输。
    public var ackMs: Double?
    public var queuedFrames = 0
    public var inFlightFrames = 0
    public var inFlightBytes = 0
    public var queueRejections = 0
    public var fallbackCount = 0
    public var lastFallbackReason: String?

    public init() {}
}

/// 接收方只统计认证通过、能识别具体帧和片号的数据，乱序和重复包不会增加补片率。
public struct VideoReceiverDiagnostics: Equatable, Sendable {
    public internal(set) var isActive = false
    public internal(set) var udpRTTMs: Double?
    public internal(set) var expectedFragments = 0
    public internal(set) var receivedFragments = 0
    public internal(set) var missingFragments = 0
    public internal(set) var repairRequests = 0
    public internal(set) var requestedFragments = 0
    public internal(set) var recoveredFragments = 0
    public internal(set) var fallbackCount = 0
    public internal(set) var lastFallbackReason: String?

    public init() {}

    /// 检测到缺片的比例，包含后来才到达的原始数据报，不能当作永久丢包率。
    public var missingPercent: Double? {
        expectedFragments > 0 ? Double(missingFragments) * 100 / Double(expectedFragments) : nil
    }

    /// 按已知帧的总片数计算补片请求占比。延迟到达和链路丢失都可能触发请求。
    public var repairPercent: Double? {
        expectedFragments > 0 ? Double(requestedFragments) * 100 / Double(expectedFragments) : nil
    }

    /// 请求后补齐的分片可能来自重传，也可能是迟到的原始分片。
    public var recoveryPercent: Double? {
        requestedFragments > 0 ? Double(recoveredFragments) * 100 / Double(requestedFragments) : nil
    }

    mutating func recordFallback(_ reason: UDPVideoFallbackReason) {
        guard reason != .unsubscribed else { return }
        fallbackCount += 1
        lastFallbackReason = reason.rawValue
    }
}

extension DispatchTime {
    func videoMilliseconds(since start: DispatchTime) -> Double {
        Double(uptimeNanoseconds - min(start.uptimeNanoseconds, uptimeNanoseconds)) / 1_000_000
    }
}
