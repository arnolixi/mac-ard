import Foundation

/// 从实际视频参数集读取色度采样。只描述码流，不推断采集、解码或显示缓冲的像素格式。
public enum VideoChromaFormat: String, Codable, Sendable {
    case monochrome = "单色"
    case yuv420 = "4:2:0"
    case yuv422 = "4:2:2"
    case yuv444 = "4:4:4"

    private static let byID = [Self.monochrome, .yuv420, .yuv422, .yuv444]

    /// 输入为 CoreMedia 返回的 NAL 单元，含 NAL 头和防竞争字节，不含起始码或长度前缀。
    /// 多个 SPS 不一致时需要切片级信息才能选择活动 SPS，因此保留未知状态。
    public static func detect(codec: VideoCodecKind, parameterSets: [Data],
                              hevcConfiguration: Data? = nil) -> Self? {
        guard parameterSets.count <= 16 else { return nil }
        var result: Self?
        for nal in parameterSets {
            guard let header = nal.first else { return nil }
            let format: Self?
            switch codec {
            case .hevc:
                guard (header >> 1) & 0x3f == 33 else { continue }
                format = hevcSPS(nal)
            case .h264:
                guard header & 0x1f == 7 else { continue }
                format = h264SPS(nal)
            }
            guard let format, result == nil || result == format else { return nil }
            result = format
        }
        guard let result else { return nil }
        if codec == .hevc, let config = hevcConfiguration {
            // HEVCDecoderConfigurationRecord 的 chromaFormat 在第 17 字节低两位。
            guard config.count >= 23, config.first == 1,
                  byID[Int(config[config.startIndex + 16] & 3)] == result else { return nil }
        }
        return result
    }

    private static func hevcSPS(_ nal: Data) -> Self? {
        // 普通单视图 SPS，nuh_layer_id = 0、nuh_temporal_id_plus1 = 1。
        guard nal.count >= 3, nal.first == 0x42, nal[nal.startIndex + 1] == 1,
              var bits = SPSBits(nal.dropFirst(2)),
              bits.skip(4), let layers = bits.read(3), layers <= 6,
              let nested = bits.read(1), layers > 0 || nested == 1 else { return nil }

        // profile_tier_level 的 profile（含约束和保留位）固定为 88 位，level 为 8 位。
        guard bits.skip(88 + 8) else { return nil }
        if layers > 0 {
            var sublayerBits = 0
            for _ in 0..<layers {
                guard let profile = bits.read(1), let level = bits.read(1) else { return nil }
                sublayerBits += profile * 88 + level * 8
            }
            guard bits.read((8 - layers) * 2) == 0, bits.skip(sublayerBits) else { return nil }
        }
        guard bits.unsignedExpGolomb(maximum: 15) != nil else { return nil } // sps_seq_parameter_set_id
        return readChroma(&bits)
    }

    private static func h264SPS(_ nal: Data) -> Self? {
        guard let header = nal.first, header & 0x80 == 0, header & 0x60 != 0,
              var bits = SPSBits(nal.dropFirst()), let profile = bits.read(8),
              bits.skip(16), bits.unsignedExpGolomb(maximum: 31) != nil else { return nil }
        switch profile {
        case 66, 77, 88: return .yuv420 // Baseline、Main、Extended 中该字段隐含为 1。
        case 100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135:
            return readChroma(&bits)
        default: return nil
        }
    }

    private static func readChroma(_ bits: inout SPSBits) -> Self? {
        guard let id = bits.unsignedExpGolomb(maximum: 3) else { return nil }
        if id == 3, !bits.skip(1) { return nil } // separate_colour_plane_flag
        return byID[id]
    }
}

public extension VideoPacket {
    var encodedChroma: VideoChromaFormat? {
        isKeyFrame ? VideoChromaFormat.detect(codec: codec, parameterSets: parameterSets) : nil
    }
}

private struct SPSBits {
    private let bytes: [UInt8]
    private var offset = 0

    init?(_ payload: Data) {
        // HEVC 最大 6 个子层都含完整 profile 和 level 时，读到色度只需 89 字节。
        // 只解转义固定上限的前缀，避免复制其余参数或扫描整帧。
        var prefix: [UInt8] = []
        prefix.reserveCapacity(min(96, payload.count))
        var zeros = 0
        var index = payload.startIndex
        while index < payload.endIndex && prefix.count < 96 {
            var byte = payload[index]
            index += 1
            if zeros == 2 {
                guard byte >= 3 else { return nil }
                if byte == 3 {
                    guard index < payload.endIndex, payload[index] <= 3 else { return nil }
                    byte = payload[index]
                    index += 1
                    zeros = 0
                }
            }
            prefix.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        bytes = prefix
    }

    mutating func skip(_ count: Int) -> Bool {
        guard count >= 0, count <= bytes.count * 8 - offset else { return false }
        offset += count
        return true
    }

    mutating func read(_ count: Int) -> Int? {
        guard (0...16).contains(count), count <= bytes.count * 8 - offset else { return nil }
        var value = 0
        for _ in 0..<count {
            value = (value << 1) | Int(bytes[offset / 8] >> (7 - offset % 8) & 1)
            offset += 1
        }
        return value
    }

    mutating func unsignedExpGolomb(maximum: Int) -> Int? {
        var zeros = 0
        while true {
            guard let bit = read(1) else { return nil }
            if bit == 1 { break }
            zeros += 1
            guard zeros <= 5 else { return nil } // 只解析取值不超过 31 的字段。
        }
        guard let suffix = read(zeros) else { return nil }
        let value = (1 << zeros) - 1 + suffix
        return value <= maximum ? value : nil
    }
}
