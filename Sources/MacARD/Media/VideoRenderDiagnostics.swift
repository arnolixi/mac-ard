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

    /// 发送端遥测和接收端关键帧分开到达，切档期间不能把上一次回退原因套到新画面上。
    static func chromaNotice(requested444: Bool, preferHEVC: Bool, received: String?,
                             sent: String?, reason: String?) -> String? {
        guard let received else {
            if let reason, !reason.isEmpty { return "本机未能确认接收色度。远端报告回退，" + reason }
            return requested444 ? "本机未能确认收到的码流色度。" : nil
        }
        if let sent, sent != received {
            return "收发两端的色度报告暂时不一致。切换画质后请等待远端统计刷新。"
        }
        guard received != VideoChromaFormat.yuv444.rawValue else { return nil }
        if let reason, !reason.isEmpty { return "未采用 4:4:4。" + reason }
        guard requested444 else { return nil }
        if !preferHEVC { return "本机选择了 H.264 兼容模式。要尝试 4:4:4，请在设备配置里优先使用 HEVC。" }
        return "当前码流未采用 4:4:4，远端未提供原因。"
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
        var includesCursor = false
        var localCursorFallback = false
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

    static func chroma(codec: VideoCodecKind, description: CMVideoFormatDescription, parameterSets: [Data]) -> String? {
        let atoms = CMFormatDescriptionGetExtension(description,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        return VideoChromaFormat.detect(codec: codec, parameterSets: parameterSets,
                                        hevcConfiguration: atoms?["hvcC"] as? Data)?.rawValue
    }
}
