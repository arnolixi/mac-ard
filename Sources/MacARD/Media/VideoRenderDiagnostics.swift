import ARDCore
import CoreMedia
import Foundation

/// 每个远控画布独立采样。只在打开诊断时读取系统渲染计数器。
struct VideoRenderDiagnostics {
    static func scaleLabel(encoded: CGSize, viewport: CGSize) -> String {
        guard encoded.width > 0, encoded.height > 0, viewport.width > 0, viewport.height > 0 else { return "—" }
        let x = viewport.width / encoded.width
        let y = viewport.height / encoded.height
        return abs(x - y) < 0.005 ? String(format: "%.2f×", x) : String(format: "%.2f× / %.2f×", x, y)
    }

    static func fallbackReason(sender: String?, receiver: String?) -> String? {
        if receiver == UDPVideoFallbackReason.peerRequested.rawValue { return sender ?? receiver }
        return receiver ?? sender
    }

    struct RendererCounters: Equatable {
        let total: Int
        let dropped: Int
        let delay: TimeInterval
    }

    struct Snapshot {
        let timestamp: DispatchTime
        let generation: UInt64
        let submitted: Int
        let submissionNs: UInt64
        let chroma: String?
        let viewportPixels: CGSize
        let renderer: RendererCounters?
    }

    struct Rates {
        let submissionFPS: Double
        let submissionMs: Double?
        let displayedFPS: Double?
        let dropped: Int?
        let delayMs: Double?
    }

    static func rates(from previous: Snapshot?, to current: Snapshot) -> Rates? {
        guard let previous, current.generation == previous.generation, current.timestamp > previous.timestamp,
              current.submitted >= previous.submitted, current.submissionNs >= previous.submissionNs else { return nil }
        let elapsed = Double(current.timestamp.uptimeNanoseconds - previous.timestamp.uptimeNanoseconds) / 1e9
        let submitted = current.submitted - previous.submitted
        let ms = submitted > 0 ? Double(current.submissionNs - previous.submissionNs) / Double(submitted) / 1e6 : nil
        var fps: Double?
        var dropped: Int?
        var delay: Double?
        // DisplayImmediately 模式下有些系统返回全零或重置后的计数，不应误报成实际零帧。
        if let now = current.renderer, let before = previous.renderer,
           now.total >= before.total, now.dropped >= before.dropped, now.total > 0 {
            let total = now.total - before.total
            let lost = now.dropped - before.dropped
            if total >= lost, total > 0 || submitted == 0 {
                let shown = total - lost
                fps = Double(shown) / elapsed
                dropped = lost
                if shown > 0, now.delay.isFinite, now.delay >= before.delay {
                    delay = (now.delay - before.delay) * 1000 / Double(shown)
                }
            }
        }
        return Rates(submissionFPS: Double(submitted) / elapsed, submissionMs: ms,
                     displayedFPS: fps, dropped: dropped, delayMs: delay)
    }

    /// 以实际码流为准，无法辨认的格式保持未知，不根据画质档位推断。
    static func chroma(codec: VideoCodecKind, description: CMVideoFormatDescription, parameterSets: [Data]) -> String? {
        switch codec {
        case .hevc:
            let atoms = CMFormatDescriptionGetExtension(description,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
            guard let configuration = atoms?["hvcC"] as? Data else { return nil }
            return hevcChroma(configuration)
        case .h264:
            guard let sps = parameterSets.first else { return nil }
            return h264Chroma(sps)
        }
    }

    private static let chromaNames = ["单色", "4:2:0", "4:2:2", "4:4:4"]

    static func hevcChroma(_ configuration: Data) -> String? {
        // HEVCDecoderConfigurationRecord 的 chromaFormat 占第 17 字节的低 2 位。
        guard configuration.count >= 23, configuration.first == 1 else { return nil }
        return chromaNames[Int(configuration[configuration.startIndex + 16] & 3)]
    }

    static func h264Chroma(_ sps: Data) -> String? {
        guard sps.count >= 5, sps.first.map({ $0 & 31 == 7 }) == true else { return nil }
        switch sps[sps.startIndex + 1] {
        case 66, 77, 88: return "4:2:0" // Baseline、Main、Extended
        case 100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135: break
        default: return nil
        }
        // 跳过 profile、约束和 level 后，读取两个无符号 Exp-Golomb 字段。
        // seq_parameter_set_id <= 31、chroma_format_idc <= 3，共最多 16 位。
        let header = sps.dropFirst(4).prefix(2)
        var cursor = 0
        func bit() -> Int? {
            guard cursor < header.count * 8 else { return nil }
            defer { cursor += 1 }
            return Int(header[header.startIndex + cursor / 8] >> (7 - cursor % 8)) & 1
        }
        func readUE() -> Int? {
            var zeros = 0
            while true {
                guard let next = bit(), zeros <= 5 else { return nil }
                if next != 0 { break }
                zeros += 1
            }
            var value = 1
            for _ in 0..<zeros {
                guard let next = bit() else { return nil }
                value = value * 2 + next
            }
            return value - 1
        }
        guard let id = readUE(), id <= 31, let chroma = readUE(), chroma < chromaNames.count else { return nil }
        return chromaNames[chroma]
    }
}
