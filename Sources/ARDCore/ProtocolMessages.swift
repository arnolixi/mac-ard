import Foundation

public enum ARDConstants {
    public static let bonjourServiceType = "_macard._tcp"
    public static let defaultPort: UInt16 = 32890
    public static let protocolVersion = 1
    public static let maxAutoClipboardBytes = 1_500_000 // 1.5 MB 上限，保护 5Mbps 带宽
    public static let injectedEventUserData: Int64 = 0x4D41_5244 // "MARD" 标记，防止本机事件钩子重入已注入的合成事件
}

/// 画面在本地窗口/全屏下的比例铺满策略
public enum CanvasScalingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case aspectFit  = "aspectFit"  // 保持远程原始比例
    case fillScreen = "fillScreen" // 铺满全屏消除四边黑边空地（鼠标坐标自动自适应对齐）

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .aspectFit:  return "等比适应"
        case .fillScreen: return "无黑边铺满全屏"
        }
    }
}

/// 针对 60fps 高速传输效率、5 Mbps 窄带宽高清以及中高带宽/局域网 4:4:4 超清原画调优的流媒体档位
public enum StreamQualityTier: String, Codable, CaseIterable, Identifiable, Sendable {
    case idle          = "idle"
    case wallPreview   = "wallPreview"   // 多机屏幕墙：300 kbps @ 5 fps
    case ecoLowBW      = "ecoLowBW"      // 5M 省流顺滑：1.8 Mbps @ 60 fps
    case balanced5M    = "balanced5M"    // 5M 高清精修：3.8 Mbps @ 60 fps (2880w + RDO 高精度 + 双级静止超清)
    case ultra5M       = "ultra5M"       // 5M 满血超清：4.6 Mbps @ 60 fps (3200w)
    case highSpeed12M  = "highSpeed12M"  // 高速超清 4:4:4：12 Mbps @ 60 fps (4K 全色度)
    case lanReference  = "lanReference"  // 原画优先，最长边 5120 像素，不跟随窗口缩小

    public var id: String { rawValue }

    /// 用户在远控窗口可选的画质列表
    public static let remoteSelectableTiers: [StreamQualityTier] = [
        .ecoLowBW, .balanced5M, .ultra5M, .highSpeed12M, .lanReference
    ]

    /// 是否属于受 ≤ 5 Mbps 总带宽约束的档位
    public var is5MCappedTier: Bool {
        switch self {
        case .idle, .wallPreview, .ecoLowBW, .balanced5M, .ultra5M:
            return true
        case .highSpeed12M, .lanReference:
            return false
        }
    }

    /// 请求 BGRA 采集，使用 HEVC 时尝试 4:4:4。实际输出取决于编码器支持。
    public var usesChroma444: Bool {
        self == .highSpeed12M || self == .lanReference
    }

    public var displayName: String {
        switch self {
        case .idle:         return "待机 (0 bps)"
        case .wallPreview:  return "屏幕墙缩略图 (300 kbps)"
        case .ecoLowBW:     return "5M 省流顺滑 (1.8 Mbps / 60fps)"
        case .balanced5M:   return "5M 高清精修 (3.8 Mbps / 60fps · 双级锐化)"
        case .ultra5M:      return "5M 极限超清 (4.5 Mbps / 60fps)"
        case .highSpeed12M: return "高速超清 4:4:4 (16 Mbps / 60fps · 最高 4K 极锐)"
        case .lanReference: return "原画优先 4:4:4 (35 Mbps / 60fps · 最高 5K 原画)"
        }
    }

    public var targetAverageBitrate: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 300_000
        case .ecoLowBW:     return 1_800_000
        case .balanced5M:   return 3_800_000
        case .ultra5M:      return 4_550_000
        case .highSpeed12M: return 16_000_000
        case .lanReference: return 35_000_000
        }
    }

    /// 每秒速率硬上限（内部采用弹性平滑窗口）
    public var peakBytesPerSecond: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 450_000 / 8
        case .ecoLowBW:     return 2_400_000 / 8
        case .balanced5M:   return 4_650_000 / 8
        case .ultra5M:      return 4_950_000 / 8
        case .highSpeed12M: return 28_000_000 / 8
        case .lanReference: return 75_000_000 / 8
        }
    }

    /// 动态在途字节水位上限（覆盖跨网 RTT 带宽延迟积，确保高码率大帧与 60fps 增量帧满速并发不饥饿）
    public var maxInFlightBytesWatermark: Int {
        switch self {
        case .idle:         return 32 * 1024
        case .wallPreview:  return 32 * 1024
        case .ecoLowBW:     return 64 * 1024
        case .balanced5M:   return 96 * 1024
        case .ultra5M:      return 120 * 1024
        case .highSpeed12M: return 960 * 1024
        case .lanReference: return 2_400 * 1024
        }
    }

    /// 允许同时在途（含等待跨网 UDP ACK）的最大帧数上限
    public var maxInFlightFramesWatermark: Int {
        switch self {
        case .idle:         return 1
        case .wallPreview:  return 3
        case .ecoLowBW, .balanced5M:
            return 5
        case .ultra5M:      return 6
        case .highSpeed12M: return 10
        case .lanReference: return 12
        }
    }

    /// 动态帧允许的最差量化参数上限（严禁硬件编码器跌入 QP 36~51 的马赛克模糊区，确保任何带宽档位下文字始终清晰可读）
    public var motionMaxQP: Int {
        switch self {
        case .idle, .wallPreview:
            return 42
        case .ecoLowBW:
            return 34
        case .balanced5M:
            return 30
        case .ultra5M:
            return 28
        case .highSpeed12M:
            return 18
        case .lanReference:
            return 13
        }
    }

    /// 首张 IDR 关键帧专用 QP 范围：避免新会话满桶时以 QP=4~6 编出 3~4MB 巨型单帧冲垮 UDP 或造成数秒等待，实现 <0.15s 极速秒开再由 120ms 精修帧无感锐化
    public var initialKeyFrameQPRange: (minQP: Int, maxQP: Int) {
        switch self {
        case .idle, .wallPreview:
            return (28, 38)
        case .ecoLowBW:
            return (26, 34)
        case .balanced5M:
            return (24, 30)
        case .ultra5M:
            return (22, 28)
        case .highSpeed12M:
            return (20, 26)
        case .lanReference:
            return (16, 22)
        }
    }

    /// 动态帧最佳量化参数下限
    public var motionMinQP: Int {
        switch self {
        case .idle, .wallPreview:
            return 22
        case .ecoLowBW:
            return 14
        case .balanced5M:
            return 10
        case .ultra5M:
            return 9
        case .highSpeed12M:
            return 6
        case .lanReference:
            return 4
        }
    }

    /// 画面停止运动后两级超清精修的硬件 MaxAllowedFrameQP（实测在 Apple Silicon HEVC 硬编上真实生效）
    public var stillPolishQPs: (stage1: Int, stage2: Int) {
        switch self {
        case .idle, .wallPreview:
            return (26, 24)
        case .ecoLowBW:
            return (18, 14)
        case .balanced5M:
            return (15, 11)
        case .ultra5M:
            return (14, 10)
        case .highSpeed12M:
            return (11, 8)
        case .lanReference:
            return (9, 6)
        }
    }

    public var maxFPS: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 5
        case .ecoLowBW, .balanced5M, .ultra5M, .highSpeed12M, .lanReference:
            return 60
        }
    }

    /// 该档位允许的最大编码长边像素上限
    public var maxLongEdgePixels: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 800
        case .ecoLowBW:     return 1920
        case .balanced5M:   return 2880
        case .ultra5M:      return 3200
        case .highSpeed12M: return 3840
        case .lanReference: return 5120
        }
    }
}

/// 远程显示器支持的分辨率与 HiDPI 缩放模式
public struct DisplayModeOption: Codable, Hashable, Identifiable, Sendable {
    public let modeID: Int32
    public let width: Int        // 逻辑点宽（例如 2560）
    public let height: Int       // 逻辑点高（例如 1440）
    public let pixelWidth: Int   // 渲染像素宽（HiDPI 下 > width，例如 5120 或 3840）
    public let pixelHeight: Int
    public let refreshRate: Int
    public let isHiDPI: Bool
    public let isCurrent: Bool

    public var id: Int32 { modeID }

    public init(
        modeID: Int32,
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Int,
        isHiDPI: Bool,
        isCurrent: Bool
    ) {
        self.modeID = modeID
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
        self.isCurrent = isCurrent
    }

    public var label: String {
        let tag: String
        if isHiDPI {
            if width == 2560 && (height == 1440 || height == 1600) {
                tag = " (2K HiDPI 推荐)"
            } else if width == 1920 && (height == 1080 || height == 1200) {
                tag = " (1080p HiDPI)"
            } else {
                tag = " (HiDPI)"
            }
        } else if width >= 3840 {
            tag = " (原生 4K 1x)"
        } else {
            tag = ""
        }
        let hz = refreshRate > 0 ? " \(refreshRate)Hz" : ""
        return "\(width) × \(height)\(tag)\(hz)"
    }
}

/// 连接远程桌面时自动应用的默认分辨率规格（支持全局默认与单机专属绑定，智能匹配 HiDPI 缩放档位）
public struct PreferredResolutionSpec: Codable, Hashable, Identifiable, Sendable {
    public let width: Int
    public let height: Int
    public let isHiDPI: Bool

    public var id: String { "\(width)x\(height)-\(isHiDPI ? "hidpi" : "1x")" }

    public init(width: Int, height: Int, isHiDPI: Bool) {
        self.width = width
        self.height = height
        self.isHiDPI = isHiDPI
    }

    public var displayName: String {
        let tag: String
        if isHiDPI {
            if width == 2560 && (height == 1440 || height == 1600) {
                tag = " (2K HiDPI)"
            } else if width == 1920 && (height == 1080 || height == 1200) {
                tag = " (1080p HiDPI)"
            } else {
                tag = " (HiDPI)"
            }
        } else if width >= 3840 {
            tag = " (原生 4K 1x)"
        } else {
            tag = " (标准 1x)"
        }
        return "\(width) × \(height)\(tag)"
    }

    /// 常用连接默认分辨率预设列表
    public static let commonPresets: [PreferredResolutionSpec] = [
        PreferredResolutionSpec(width: 2560, height: 1440, isHiDPI: true),
        PreferredResolutionSpec(width: 2560, height: 1600, isHiDPI: true),
        PreferredResolutionSpec(width: 1920, height: 1080, isHiDPI: true),
        PreferredResolutionSpec(width: 1920, height: 1200, isHiDPI: true),
        PreferredResolutionSpec(width: 3008, height: 1692, isHiDPI: true),
        PreferredResolutionSpec(width: 1440, height: 900, isHiDPI: true),
        PreferredResolutionSpec(width: 2560, height: 1440, isHiDPI: false),
        PreferredResolutionSpec(width: 1920, height: 1080, isHiDPI: false),
        PreferredResolutionSpec(width: 3840, height: 2160, isHiDPI: false)
    ]

    /// 在远程显示器实际支持的模式列表中智能查找最佳匹配项（自动兼容 16:9 / 16:10 比例差异）
    public func bestMatch(in modes: [DisplayModeOption]) -> DisplayModeOption? {
        guard !modes.isEmpty else { return nil }
        // 1. 精确匹配 (逻辑宽高 + HiDPI 属性)
        if let exact = modes.first(where: { $0.width == width && $0.height == height && $0.isHiDPI == isHiDPI }) {
            return exact
        }
        // 2. 同逻辑宽度 + 同 HiDPI 属性最近似高度匹配（如选了 2560x1440 HiDPI 连上 16:10 屏自动匹配 2560x1600 HiDPI）
        if let sameWidth = modes
            .filter({ $0.width == width && $0.isHiDPI == isHiDPI })
            .min(by: { abs($0.height - height) < abs($1.height - height) }) {
            return sameWidth
        }
        // 3. 若远程显示器不支持 HiDPI，降级匹配相同逻辑宽高 1x 模式
        if let fallback1x = modes.first(where: { $0.width == width && $0.height == height }) {
            return fallback1x
        }
        return nil
    }
}

public struct RemoteDisplayDescriptor: Codable, Hashable, Identifiable, Sendable {
    public let displayID: UInt32
    public let name: String
    public let isMain: Bool
    public let currentWidth: Int
    public let currentHeight: Int
    public let currentPixelWidth: Int
    public let currentPixelHeight: Int
    public let isHiDPI: Bool
    public let availableModes: [DisplayModeOption]

    public var id: UInt32 { displayID }

    public init(
        displayID: UInt32,
        name: String,
        isMain: Bool,
        currentWidth: Int,
        currentHeight: Int,
        currentPixelWidth: Int,
        currentPixelHeight: Int,
        isHiDPI: Bool,
        availableModes: [DisplayModeOption]
    ) {
        self.displayID = displayID
        self.name = name
        self.isMain = isMain
        self.currentWidth = currentWidth
        self.currentHeight = currentHeight
        self.currentPixelWidth = currentPixelWidth
        self.currentPixelHeight = currentPixelHeight
        self.isHiDPI = isHiDPI
        self.availableModes = availableModes
    }
}

/// 仅在等待首个可解码关键帧或启动失败时汇报，旧端可忽略整个字段。
public struct VideoStartupStatus: Codable, Equatable, Sendable {
    public let message: String
    public let failed: Bool

    public init(_ message: String, failed: Bool = false) {
        self.message = message
        self.failed = failed
    }
}

/// 被控端实时系统遥测（低频轻量推送）
public struct SystemTelemetry: Codable, Equatable, Sendable {
    public let deviceId: String
    public let hostName: String
    public let userName: String
    public let osVersion: String
    public let chipModel: String
    public let cpuUsagePercent: Double
    public let memoryUsedGB: Double
    public let memoryTotalGB: Double
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool
    public let curtainModeActive: Bool
    public let virtualDisplayActive: Bool
    public let virtualDisplayID: UInt32?
    public let activeControllerCount: Int
    public let displays: [RemoteDisplayDescriptor]
    public let videoStartupStatus: VideoStartupStatus?
    /// 1 支持分片剪贴板、文件就绪握手和关键帧输入确认。旧端缺省为 nil。
    public var transferVersion: Int?
    /// 以下字段由 0.0.14 起按会话上报。旧端省略时保留未知状态。
    public var videoSenderDiagnostics: VideoSenderDiagnostics?
    public var supportsOrderlyRestart: Bool?
    public var supportsShellCancellation: Bool?
    public var supportsExtendedInput: Bool?
    public var clipboardSyncEnabled: Bool?

    public init(
        deviceId: String,
        hostName: String,
        userName: String,
        osVersion: String,
        chipModel: String,
        cpuUsagePercent: Double,
        memoryUsedGB: Double,
        memoryTotalGB: Double,
        screenRecordingGranted: Bool,
        accessibilityGranted: Bool,
        curtainModeActive: Bool,
        virtualDisplayActive: Bool = false,
        virtualDisplayID: UInt32? = nil,
        activeControllerCount: Int,
        displays: [RemoteDisplayDescriptor],
        videoStartupStatus: VideoStartupStatus? = nil
    ) {
        self.deviceId = deviceId
        self.hostName = hostName
        self.userName = userName
        self.osVersion = osVersion
        self.chipModel = chipModel
        self.cpuUsagePercent = cpuUsagePercent
        self.memoryUsedGB = memoryUsedGB
        self.memoryTotalGB = memoryTotalGB
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
        self.curtainModeActive = curtainModeActive
        self.virtualDisplayActive = virtualDisplayActive
        self.virtualDisplayID = virtualDisplayID
        self.activeControllerCount = activeControllerCount
        self.displays = displays
        self.videoStartupStatus = videoStartupStatus
    }
}

/// 流订阅与自适应窗口视口请求
public struct StreamConfigRequest: Codable, Equatable, Sendable {
    public let tier: StreamQualityTier
    public let displayID: UInt32?
    /// 控制端窗口当前实际需要的渲染像素宽高（0 表示使用档位默认上限）
    public let viewportPixelWidth: Int
    public let viewportPixelHeight: Int
    public let preferHEVC: Bool
    public let forceKeyFrame: Bool
    /// 一次性手动恢复指令。普通订阅、切换档位、自动补发均不设置。
    public let restartVideo: Bool?
    /// 主控能根据视频帧标记隐藏本地指针。旧主控不发送此字段。
    public let wantsEmbeddedCursor: Bool?
    public let extendedInput: Bool?
    public var clipboardSyncEnabled: Bool?

    public init(
        tier: StreamQualityTier,
        displayID: UInt32? = nil,
        viewportPixelWidth: Int = 0,
        viewportPixelHeight: Int = 0,
        preferHEVC: Bool = true,
        forceKeyFrame: Bool = false,
        restartVideo: Bool? = nil,
        wantsEmbeddedCursor: Bool? = nil,
        extendedInput: Bool? = nil
    ) {
        self.tier = tier
        self.displayID = displayID
        self.viewportPixelWidth = viewportPixelWidth
        self.viewportPixelHeight = viewportPixelHeight
        self.preferHEVC = preferHEVC
        self.forceKeyFrame = forceKeyFrame
        self.restartVideo = restartVideo
        self.wantsEmbeddedCursor = wantsEmbeddedCursor
        self.extendedInput = extendedInput
    }
}

/// 切换被控端显示器分辨率 / HiDPI 模式请求
public struct SetDisplayModeRequest: Codable, Equatable, Sendable {
    public let displayID: UInt32
    public let modeID: Int32

    public init(displayID: UInt32, modeID: Int32) {
        self.displayID = displayID
        self.modeID = modeID
    }
}

/// 双向剪贴板同步负载
public enum ClipboardPayloadKind: String, Codable, Sendable {
    case plainText
    case pngImage
}

public struct ClipboardSyncMessage: Codable, Equatable, Sendable {
    public let kind: ClipboardPayloadKind
    public let contentHash: String
    public let textValue: String?
    public let imagePNGData: Data?

    public init(kind: ClipboardPayloadKind, contentHash: String, textValue: String? = nil, imagePNGData: Data? = nil) {
        self.kind = kind
        self.contentHash = contentHash
        self.textValue = textValue
        self.imagePNGData = imagePNGData
    }
}

/// 批量 UNIX / Shell 命令执行
public struct ShellCommandRequest: Codable, Equatable, Sendable {
    public let requestId: UUID
    public let command: String
    public let timeoutSeconds: Double

    public init(requestId: UUID = UUID(), command: String, timeoutSeconds: Double = 30) {
        self.requestId = requestId
        self.command = command
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ShellCommandResponse: Codable, Equatable, Sendable {
    public let requestId: UUID
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let durationMs: Int

    public init(requestId: UUID, exitCode: Int32, stdout: String, stderr: String, durationMs: Int) {
        self.requestId = requestId
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMs = durationMs
    }
}

/// ARD 经典远程管控与系统桌面导航指令
public enum AdminActionKind: String, Codable, Sendable {
    case wakeDisplay
    case sleepDisplay
    case lockScreen
    case enableCurtain
    case disableCurtain
    case showMessage
    case enableVirtualDisplayMain
    case enableVirtualDisplayExtended
    case disableVirtualDisplay
    case missionControl
    case openAppLauncher
    case showDesktop
    case applicationWindows
}

public struct AdminActionRequest: Codable, Equatable, Sendable {
    public let action: AdminActionKind
    public let message: String?

    public init(action: AdminActionKind, message: String? = nil) {
        self.action = action
        self.message = message
    }
}

/// 文件投递元数据（二进制块走 Channel 0x04）
public struct FileTransferOffer: Codable, Equatable, Sendable {
    public let transferId: UUID
    public let fileName: String
    public let totalBytes: Int64

    public init(transferId: UUID = UUID(), fileName: String, totalBytes: Int64) {
        self.transferId = transferId
        self.fileName = fileName
        self.totalBytes = totalBytes
    }
}

public struct FileTransferStatus: Codable, Equatable, Sendable {
    public let transferId: UUID
    public let finished: Bool
    public let savedPath: String?
    public let errorMessage: String?

    public init(transferId: UUID, finished: Bool, savedPath: String? = nil, errorMessage: String? = nil) {
        self.transferId = transferId
        self.finished = finished
        self.savedPath = savedPath
        self.errorMessage = errorMessage
    }
}

/// 控制通道顶层信封（Channel 0x01 JSON）
public enum ControlEnvelope: Codable, Equatable, Sendable {
    // 鉴权握手流程
    case helloChallenge(nonce: String, serverDeviceId: String, serverHostName: String, protocolVersion: Int)
    case authResponse(clientDeviceId: String, clientName: String, hmacHex: String)
    case authResult(accepted: Bool, reason: String?, telemetry: SystemTelemetry?)

    // 心跳与系统状态
    case ping(timestampMs: Int64)
    case pong(timestampMs: Int64)
    case telemetryUpdate(SystemTelemetry)

    // 视频流与 HiDPI 显示器控制
    case streamConfig(StreamConfigRequest)
    case videoTransport(VideoTransportMessage)
    case requestKeyFrame
    case receivedKeyFrame(timestampUs: UInt64)
    case inputTarget(ready: Bool, message: String?)
    case releaseInput
    case inputBusy(Bool)
    case inputFeedback(id: UInt64, timestampUs: UInt64)
    case setDisplayMode(SetDisplayModeRequest)
    case displayModeResult(success: Bool, message: String, telemetry: SystemTelemetry?)

    // 双向剪贴板
    case clipboardSync(ClipboardSyncMessage)
    case clipboardPreference(enabled: Bool)
    case clipboardChunk(ClipboardChunk)
    case clipboardAck(id: UUID, nextOffset: Int, accepted: Bool)

    // 远程 Shell 命令与 ARD 管理员动作
    case requestReauthorization
    case cancelShell(requestId: UUID)
    case shellRequest(ShellCommandRequest)
    case shellResponse(ShellCommandResponse)
    case adminAction(AdminActionRequest)
    case adminActionResult(success: Bool, message: String)

    // 文件投递
    case fileOffer(FileTransferOffer)
    case fileFinish(transferId: UUID)
    case fileCancel(transferId: UUID)
    case fileStatus(FileTransferStatus)

    public func encodeFrame() throws -> WireFrame {
        let data = try JSONEncoder().encode(self)
        return WireFrame(channel: .control, payload: data)
    }

    public static func decode(from payload: Data) throws -> ControlEnvelope {
        try JSONDecoder().decode(ControlEnvelope.self, from: payload)
    }
}
