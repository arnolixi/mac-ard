import ARDCore
import SwiftUI

/// 由远控窗口持有，弹出诊断面板时才采样，不延长画布或解码器的生命周期。
final class RenderDiagnosticsSource {
    weak var surface: HardwareVideoSurfaceView?
}

struct NetworkDiagnosticsButton<Label: View>: View {
    let session: RemotePeerSession
    let source: RenderDiagnosticsSource
    @ViewBuilder let label: () -> Label
    @State private var isOpen = false

    var body: some View {
        Button { isOpen.toggle() } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel("连接诊断")
            .help("查看网络、编码与本机显示详情")
            .popover(isPresented: $isOpen, arrowEdge: .bottom) {
                NetworkDiagnosticsView(session: session, live: session.liveMetrics, source: source)
            }
    }
}

private struct NetworkDiagnosticsView: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var live: VideoLiveMetrics
    let source: RenderDiagnosticsSource
    @State private var snapshot: VideoRenderDiagnostics.Snapshot?
    @State private var rates: VideoRenderDiagnostics.Rates?

    private var receiver: VideoReceiverDiagnostics? { live.videoReceiverDiagnostics }
    private var sender: VideoSenderDiagnostics? { session.telemetry?.videoSenderDiagnostics }
    private var encoding: VideoEncodingDiagnostics? { sender?.encoding }
    private var format: VideoReceptionStats.Format? {
        guard session.state.isConnected, !session.waitingForRemoteFrame,
              session.telemetry?.screenRecordingGranted != false,
              session.telemetry?.videoStartupStatus?.failed != true else { return nil }
        return live.videoFormat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("连接诊断", systemImage: "waveform.path.ecg")
                    .font(.headline)
                Spacer()
                Text(session.displayName)
                    .font(.subheadline)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Text(format == nil ? "等待视频" : (live.videoUsesUDP ? "UDP 视频" : "TCP 视频"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            HStack(spacing: 0) {
                metric("实收码率", format == nil ? "—" : String(format: "%.2f Mbps", live.videoRates.mbps))
                metric("接收帧率", format == nil ? "—" : fps(live.videoRates.fps))
                metric("送显帧率", fps(rates?.submissionFPS))
                metric("上屏估算", fps(rates?.displayedFPS))
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    pictureSection
                    Divider()
                    networkSection
                    Divider()
                    encodingSection
                }
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(width: 436, height: 492)
        .task(id: format) {
            snapshot = nil
            rates = nil
            guard format != nil else { return }
            var lastSurface: ObjectIdentifier?
            while !Task.isCancelled {
                if let surface = source.surface {
                    let current = await surface.renderSnapshot()
                    guard !Task.isCancelled else { return }
                    if source.surface === surface {
                        let id = ObjectIdentifier(surface)
                        rates = VideoRenderDiagnostics.rates(from: lastSurface == id ? snapshot : nil, to: current)
                        snapshot = current
                        lastSurface = id
                    }
                } else {
                    rates = nil
                    snapshot = nil
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var pictureSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            heading("画面与本机显示", icon: "display")
            if let format {
                let codec = format.codec == .hevc ? "HEVC" : "H.264"
                let encoded = "\(format.encodedWidth)×\(format.encodedHeight)"
                let logical = "\(format.logicalWidth)×\(format.logicalHeight)"
                pair("接收码流", "\(codec) · \(snapshot?.chroma ?? "—")", "发送色度", encoding?.verifiedChroma ?? "—")
                if snapshot != nil, let message = VideoRenderDiagnostics.chromaNotice(
                    requested444: session.videoSettings.tier.usesChroma444,
                    preferHEVC: session.videoSettings.preferHEVC, received: snapshot?.chroma,
                    sent: encoding?.verifiedChroma, reason: encoding?.chromaFallbackReason
                ) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(MinimalTheme.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                pair("远端桌面", "\(logical) 点", "源像素", sourceSize)
                pair("编码尺寸", "\(encoded) px", "本机显示", dimensions(snapshot?.viewportPixels))
                let mode = source.surface.map { $0.scalingMode == .fillScreen ? "铺满" : "等比适应" } ?? "—"
                pair("显示模式", mode, "像素缩放", scale(format))
                if let snapshot {
                    if snapshot.localCursorFallback {
                        note("远端光标反馈延迟，暂时显示本机指针。")
                    } else {
                        note(snapshot.includesCursor ? "光标来源 · 远端系统，随视频显示" : "光标来源 · 本机，当前视频未包含远端光标")
                    }
                }
                pair("送显耗时", ms(rates?.submissionMs), "上屏延迟", ms(rates?.delayMs))
                if let pixels = snapshot?.viewportPixels,
                   pixels.width > CGFloat(format.encodedWidth) * 1.05 || pixels.height > CGFloat(format.encodedHeight) * 1.05 {
                    note("本机正在放大收到的画面。缩小窗口或提高远端编码尺寸有助于改善文字清晰度。")
                }
                if let rates, let dropped = rates.dropped {
                    note("系统在最近采样间隔内丢弃 \(dropped) 帧。上屏帧率按系统总帧数扣除丢帧估算。")
                }
                note("色度取自关键帧参数，系统解码与显示时可能再次转换。送显耗时包含本机排队与提交，系统未单独提供解码用时。")
            } else {
                note(session.telemetry?.videoStartupStatus?.message ?? "收到远程视频首帧后显示画面信息。")
                if let reason = encoding?.chromaFallbackReason, !reason.isEmpty {
                    note("远端色度回退 · " + reason)
                }
            }
            if let encoding, encoding.encoderProfile != nil || encoding.chromaRetryCount != nil {
                pair("编码配置", encoding.encoderProfile ?? "—", "4:4:4 重试",
                     encoding.chromaRetryCount.map { "\($0) 次" } ?? "—")
            }
        }
    }

    private var networkSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            heading("网络与补片", icon: "network")
            if let feedback = live.inputFeedback {
                pair("输入反馈 P50", ms(feedback.medianMs), "P95", ms(feedback.p95Ms))
                note("近 30 秒内 \(feedback.count) 次抽样，从发送输入到提交远端注入后采集的首个新画面。包含网络和编码，未计物理屏刷新。")
            } else {
                note(session.supportsExtendedInput ? "输入反馈 · 等待输入后产生新画面" : "输入反馈 · 远端版本未提供此指标")
            }
            pair("控制 RTT", live.pingRTTMs > 0 ? "\(live.pingRTTMs) ms" : "—", "UDP RTT", ms(receiver?.udpRTTMs))
            pair("发包排队", ms(sender?.queueMs), "入队到确认", ms(sender?.ackMs))
            pair("排队帧数", count(sender?.queuedFrames), "在途数据", size(sender?.inFlightBytes))
            pair("在途帧数", count(sender?.inFlightFrames), "拒绝入队", count(sender?.queueRejections))
            if let receiver, receiver.expectedFragments > 0 || receiver.isActive {
                pair("已知分片", count(receiver.expectedFragments), "检测缺片率", percent(receiver.missingPercent))
                pair("收到分片", count(receiver.receivedFragments), "检测缺片", count(receiver.missingFragments))
                pair("申请补片", count(receiver.requestedFragments), "请求后补齐", count(receiver.recoveredFragments))
                pair("补片占比", percent(receiver.repairPercent), "补齐比例", percent(receiver.recoveryPercent))
                note("共发起 \(receiver.repairRequests) 次补片请求。缺片包含随后补齐和迟到的分片。")
            }
            pair("发送端回退", count(sender?.fallbackCount), "接收端回退", count(receiver?.fallbackCount))
            if let reason = VideoRenderDiagnostics.fallbackReason(sender: sender?.lastFallbackReason,
                                                                  receiver: receiver?.lastFallbackReason) {
                Text("最近回退 · \(reason)")
                    .font(.caption)
                    .foregroundStyle(MinimalTheme.warningAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var encodingSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            heading("远端编码", icon: "film")
            note("本机请求 · " + session.videoSettings.tier.displayName)
            if let encoding {
                if let tier = encoding.tier { note("远端目标档位 · " + tier.displayName) }
                pair("编码前排队", ms(encoding.queueMs), "动态帧编码", ms(encoding.motionEncodeMs))
                pair("整体编码", ms(encoding.encodeMs), "编码方式", encoding.hardwareAccelerated.map { $0 ? "硬件" : "软件" } ?? "—")
                pair("跳过采样", count(encoding.skippedSamples), "其中合并", count(encoding.coalescedSamples))
                pair("最近关键帧", size(encoding.keyFrameBytes), "最近精修", encoding.polishStage.map { "第 \($0) 次" } ?? "—")
                pair("精修编码", ms(encoding.polishMs), "精修帧大小", size(encoding.polishBytes))
                pair("精修总耗时", ms(encoding.polishElapsedMs), "窗口降采样", session.videoSettings.adaptiveResolution ? "开启" : "关闭")
                note("动态帧统计不含关键帧和静止精修帧。编码前排队与网络发包排队分别计时。")
            } else {
                note("远端暂未提供编码统计。")
            }
            note("静止桌面的码率和帧率可以降至零。网络计数按连接累计，编码统计在采集重启后重置。")
        }
    }

    private func heading(_ name: String, icon: String) -> some View {
        Label(name, systemImage: icon)
            .font(.system(size: 12, weight: .semibold))
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pair(_ first: String, _ a: String, _ second: String, _ b: String) -> some View {
        HStack(spacing: 18) {
            field(first, a)
            field(second, b)
        }
        .font(.system(size: 11.5))
    }

    private func field(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func fps(_ value: Double?) -> String { value.map { String(format: "%.1f fps", $0) } ?? "—" }
    private func ms(_ value: Double?) -> String { value.map { String(format: "%.1f ms", $0) } ?? "—" }
    private func percent(_ value: Double?) -> String { value.map { String(format: "%.2f%%", $0) } ?? "—" }
    private func count(_ value: Int?) -> String { value.map(String.init) ?? "—" }

    private func size(_ bytes: Int?) -> String {
        bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "—"
    }

    private var sourceSize: String {
        guard let width = encoding?.sourceWidth, let height = encoding?.sourceHeight else { return "—" }
        return "\(width)×\(height) px"
    }

    private func dimensions(_ size: CGSize?) -> String {
        guard let size, size.width > 0, size.height > 0 else { return "—" }
        return String(format: "%.0f×%.0f px", size.width, size.height)
    }

    private func scale(_ format: VideoReceptionStats.Format) -> String {
        guard let viewport = snapshot?.viewportPixels else { return "—" }
        return VideoRenderDiagnostics.scaleLabel(
            encoded: CGSize(width: Int(format.encodedWidth), height: Int(format.encodedHeight)),
            viewport: viewport
        )
    }
}
