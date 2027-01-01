import Foundation

/// 9 字节定长二进制帧头通道定义
/// Frame layout:
/// [0..1] Magic: 0x41, 0x52 ("AR")
/// [2]    Channel: UInt8
/// [3..4] Flags: UInt16 (Big-Endian)
/// [5..8] PayloadLength: UInt32 (Big-Endian)
/// [9...] Payload bytes
public enum WireChannel: UInt8, Sendable {
    case control   = 0x01 // JSON 信令（握手、遥测、流控制、分辨率/HiDPI、剪贴板、Shell 命令）
    case video     = 0x02 // 二进制硬件编码视频帧（HEVC / H.264 参数集 + NALU）
    case input     = 0x03 // 紧凑二进制键鼠输入事件
    case fileChunk = 0x04 // 流式文件传输二进制块
}

public struct WireFrame: Sendable, Equatable {
    public static let headerSize = 9
    public static let magic0: UInt8 = 0x41 // 'A'
    public static let magic1: UInt8 = 0x52 // 'R'
    public static let maxPayloadSize: Int = 16 * 1024 * 1024 // 16 MB 安全上限

    public let channel: WireChannel
    public let flags: UInt16
    public let payload: Data

    public init(channel: WireChannel, flags: UInt16 = 0, payload: Data) {
        self.channel = channel
        self.flags = flags
        self.payload = payload
    }

    /// 零多余分配编码为完整网络字节流
    public func encode() -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        data.append(Self.magic0)
        data.append(Self.magic1)
        data.append(channel.rawValue)

        var beFlags = flags.bigEndian
        withUnsafeBytes(of: &beFlags) { data.append(contentsOf: $0) }

        var beLength = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &beLength) { data.append(contentsOf: $0) }

        data.append(payload)
        return data
    }
}

public enum WireFrameError: Error, LocalizedError {
    case invalidMagic(UInt8, UInt8)
    case unknownChannel(UInt8)
    case payloadTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case let .invalidMagic(b0, b1):
            return String(format: "非法帧头标识: 0x%02X 0x%02X", b0, b1)
        case let .unknownChannel(raw):
            return String(format: "未知通道类型: 0x%02X", raw)
        case let .payloadTooLarge(size):
            return "帧负载超过安全上限: \(size) bytes"
        }
    }
}

/// 低内存开销的游标式流式拆包器（避免每次拆帧都触发 Data 头部数组平移）
public final class WireFrameDecoder {
    private var buffer = Data()
    private var readOffset: Int = 0
    private static let compactThreshold = 512 * 1024

    public init() {}

    public func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
    }

    public func feed(_ chunk: Data, payloadLimit: Int = WireFrame.maxPayloadSize) throws -> [WireFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [WireFrame] = []
        while buffer.count - readOffset >= WireFrame.headerSize {
            let base = buffer.startIndex + readOffset
            let m0 = buffer[base]
            let m1 = buffer[base + 1]
            guard m0 == WireFrame.magic0 && m1 == WireFrame.magic1 else {
                reset()
                throw WireFrameError.invalidMagic(m0, m1)
            }

            let channelRaw = buffer[base + 2]
            guard let channel = WireChannel(rawValue: channelRaw) else {
                reset()
                throw WireFrameError.unknownChannel(channelRaw)
            }

            let flags = (UInt16(buffer[base + 3]) << 8) | UInt16(buffer[base + 4])
            let len = (Int(buffer[base + 5]) << 24)
                | (Int(buffer[base + 6]) << 16)
                | (Int(buffer[base + 7]) << 8)
                | Int(buffer[base + 8])

            if len > min(payloadLimit, WireFrame.maxPayloadSize) || len < 0 {
                reset()
                throw WireFrameError.payloadTooLarge(len)
            }

            let totalNeeded = WireFrame.headerSize + len
            guard buffer.count - readOffset >= totalNeeded else {
                break // 等待后续 TCP 分片
            }

            let payloadStart = base + WireFrame.headerSize
            let payloadEnd = payloadStart + len
            let payload = Data(buffer[payloadStart..<payloadEnd])
            frames.append(WireFrame(channel: channel, flags: flags, payload: payload))

            readOffset += totalNeeded
        }

        // 游标到达末尾时直接清空复写，或超过阈值时一次性紧缩缓冲区
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 256 * 1024)
            readOffset = 0
        } else if readOffset >= Self.compactThreshold {
            buffer.removeSubrange(0..<readOffset)
            readOffset = 0
        }

        return frames
    }
}
