import Foundation

public enum ARDConstants {
    public static let bonjourServiceType = "_macard._tcp"
    public static let defaultPort: UInt16 = 32890
    public static let protocolVersion = 1
    public static let maxAutoClipboardBytes = 1_500_000 // 1.5 MB 上限，保护 5Mbps 带宽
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

/// 针对 60fps 高速滑动顺滑度、5 Mbps 窄带宽运动清晰度与局域网 4:4:4 原画调优的流媒体档位
public enum StreamQualityTier: String, Codable, CaseIterable, Identifiable, Sendable {
    case idle          = "idle"
    case wallPreview   = "wallPreview"   // 多机屏幕墙：300 kbps @ 5 fps
    case ecoLowBW      = "ecoLowBW"      // 5M 省流顺滑：1.8 Mbps @ 60 fps (1080p 高 bpp 运动不糊)
    case balanced5M    = "balanced5M"    // 5M 均衡高清（默认）：3.5 Mbps @ 60 fps (2K 2560w 黄金运动甜点 + 静止精修)
    case ultra5M       = "ultra5M"       // 5M 极清高刷：4.4 Mbps @ 60 fps (2880w)
    case lanReference  = "lanReference"  // 局域网原画无损 4:4:4：28 Mbps @ 60 fps（大带宽满血 4:4:4）

    public var id: String { rawValue }

    /// 用户在远控窗口可选的画质列表
    public static let remoteSelectableTiers: [StreamQualityTier] = [
        .ecoLowBW, .balanced5M, .ultra5M, .lanReference
    ]

    /// 是否属于受 ≤ 5 Mbps 总带宽约束的档位
    public var is5MCappedTier: Bool {
        self != .lanReference
    }

    /// 是否启用 HEVC Main 4:4:4 全色度编码：
    /// 5M 窄带宽下采用 GPU 零拷贝 Full-Range 420f 将每宏块运动比特率翻倍，彻底消除快速滑动与桌面切换马赛克；
    /// 局域网高带宽原画档启用完整 4:4:4 全色度无损编码。
    public var usesChroma444: Bool {
        self == .lanReference
    }

    public var displayName: String {
        switch self {
        case .idle:         return "待机 (0 bps)"
        case .wallPreview:  return "屏幕墙缩略图 (300 kbps)"
        case .ecoLowBW:     return "5M 省流顺滑 (1.8 Mbps / 60fps)"
        case .balanced5M:   return "5M 均衡高清 (3.5 Mbps / 60fps · 2K最佳)"
        case .ultra5M:      return "5M 满血高刷 (4.4 Mbps / 60fps)"
        case .lanReference: return "局域网原画 4:4:4 (28 Mbps / 60fps · 原生级)"
        }
    }

    public var targetAverageBitrate: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 300_000
        case .ecoLowBW:     return 1_800_000
        case .balanced5M:   return 3_500_000
        case .ultra5M:      return 4_300_000
        case .lanReference: return 28_000_000
        }
    }

    /// 每秒速率硬上限（编码器内部采用 1.5s 弹性平滑窗口，允许切换桌面瞬间平顺过渡不压爆 QP）
    public var peakBytesPerSecond: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 450_000 / 8
        case .ecoLowBW:     return 2_400_000 / 8
        case .balanced5M:   return 4_500_000 / 8
        case .ultra5M:      return 4_900_000 / 8
        case .lanReference: return 45_000_000 / 8
        }
    }

    public var maxFPS: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 5
        case .ecoLowBW:     return 60
        case .balanced5M:   return 60
        case .ultra5M:      return 60
        case .lanReference: return 60
        }
    }

    /// 该档位允许的最大编码长边像素上限（确保运动 bpp 充足不糊）
    public var maxLongEdgePixels: Int {
        switch self {
        case .idle:         return 0
        case .wallPreview:  return 800
        case .ecoLowBW:     return 1920
        case .balanced5M:   return 2560
        case .ultra5M:      return 2880
        case .lanReference: return 4096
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
        displays: [RemoteDisplayDescriptor]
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

    public init(
        tier: StreamQualityTier,
        displayID: UInt32? = nil,
        viewportPixelWidth: Int = 0,
        viewportPixelHeight: Int = 0,
        preferHEVC: Bool = true,
        forceKeyFrame: Bool = false
    ) {
        self.tier = tier
        self.displayID = displayID
        self.viewportPixelWidth = viewportPixelWidth
        self.viewportPixelHeight = viewportPixelHeight
        self.preferHEVC = preferHEVC
        self.forceKeyFrame = forceKeyFrame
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

/// ARD 经典远程管控指令（虚拟显示屏、窗帘隐私模式、管理员弹窗、点亮/关闭屏幕、锁屏）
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
    case requestKeyFrame
    case setDisplayMode(SetDisplayModeRequest)
    case displayModeResult(success: Bool, message: String, telemetry: SystemTelemetry?)

    // 双向剪贴板
    case clipboardSync(ClipboardSyncMessage)

    // 远程 Shell 命令与 ARD 管理员动作
    case shellRequest(ShellCommandRequest)
    case shellResponse(ShellCommandResponse)
    case adminAction(AdminActionRequest)
    case adminActionResult(success: Bool, message: String)

    // 文件投递
    case fileOffer(FileTransferOffer)
    case fileFinish(transferId: UUID)
    case fileStatus(FileTransferStatus)

    public func encodeFrame() throws -> WireFrame {
        let data = try JSONEncoder().encode(self)
        return WireFrame(channel: .control, payload: data)
    }

    public static func decode(from payload: Data) throws -> ControlEnvelope {
        try JSONDecoder().decode(ControlEnvelope.self, from: payload)
    }
}
