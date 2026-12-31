import ARDCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 基于 ScreenCaptureKit 的按需零拷贝抓屏引擎
/// 特性：
/// 1. 无订阅时彻底销毁 SCStream（0% CPU / 0 显存占用）
/// 2. 桌面静止（SCFrameStatus != .complete）时跳过编码，实现静止桌面 0 带宽
/// 3. 自适应控制端窗口视口像素尺寸 + 5M 带宽上限 + HiDPI 缩放比例
/// 4. 原生支持剔除本机 ARD 窗帘遮罩窗口（Curtain Mode）
public final class AdaptiveScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    public var onVideoPacket: ((VideoPacket) -> Void)?

    private let captureQueue = DispatchQueue(label: "com.macard.screencapture.sample", qos: .userInteractive)
    private let encoder = HardwareVideoEncoder()
    private let stateLock = NSLock()

    private var stream: SCStream?
    private var activeTier: StreamQualityTier = .idle
    private var activeDisplayID: UInt32?
    private var activeEncodeWidth: Int = 0
    private var activeEncodeHeight: Int = 0
    private var excludedWindowIDs: Set<CGWindowID> = []
    private var lastAppliedRequest: StreamConfigRequest?

    public override init() {
        super.init()
        encoder.onEncodedPacket = { [weak self] packet in
            self?.onVideoPacket?(packet)
        }
    }

    public func requestKeyFrame() {
        encoder.requestKeyFrame()
    }

    /// 更新需要从画面采集中剔除的本机隐私窗帘窗口 ID（Curtain Mode）
    public func updateExcludedWindows(_ windowIDs: Set<CGWindowID>) {
        stateLock.lock()
        let changed = excludedWindowIDs != windowIDs
        excludedWindowIDs = windowIDs
        let req = lastAppliedRequest
        stateLock.unlock()

        if changed, let req, req.tier != .idle {
            Task { await applyConfiguration(req, forceRestartStream: true) }
        }
    }

    public func stopCapture() async {
        let oldStream: SCStream? = stateLock.withLock {
            let current = stream
            stream = nil
            activeTier = .idle
            activeEncodeWidth = 0
            activeEncodeHeight = 0
            lastAppliedRequest = nil
            return current
        }

        if let oldStream {
            try? await oldStream.stopCapture()
        }
        encoder.stop()
    }

    /// 根据控制端订阅状态、窗口视口像素与带宽档位动态调整或启动采集
    public func applyConfiguration(_ request: StreamConfigRequest, forceRestartStream: Bool = false) async {
        if request.tier == .idle {
            await stopCapture()
            return
        }

        guard CGPreflightScreenCaptureAccess() else {
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard !content.displays.isEmpty else { return }

            let targetDisplay: SCDisplay
            if let targetID = request.displayID,
               let matched = content.displays.first(where: { $0.displayID == targetID }) {
                targetDisplay = matched
            } else if let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                targetDisplay = main
            } else {
                targetDisplay = content.displays[0]
            }

            // 读取显示器当前逻辑宽高与底层渲染像素宽高（完美识别 4K 屏上的 2K HiDPI 模式）
            let cgMode = CGDisplayCopyDisplayMode(targetDisplay.displayID)
            let logicalW = cgMode?.width ?? targetDisplay.width
            let logicalH = cgMode?.height ?? targetDisplay.height
            let sourcePixelW = max(logicalW, cgMode?.pixelWidth ?? logicalW)
            let sourcePixelH = max(logicalH, cgMode?.pixelHeight ?? logicalH)

            let (targetW, targetH) = Self.computeOptimalEncodeSize(
                sourcePixelWidth: sourcePixelW,
                sourcePixelHeight: sourcePixelH,
                viewportPixelWidth: request.viewportPixelWidth,
                viewportPixelHeight: request.viewportPixelHeight,
                maxLongEdge: request.tier.maxLongEdgePixels
            )

            // 先配置硬件编码器
            encoder.configure(
                width: targetW,
                height: targetH,
                logicalWidth: logicalW,
                logicalHeight: logicalH,
                tier: request.tier,
                preferHEVC: request.preferHEVC
            )
            if request.forceKeyFrame {
                encoder.requestKeyFrame()
            }

            let streamConfig = SCStreamConfiguration()
            streamConfig.width = targetW
            streamConfig.height = targetH
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, request.tier.maxFPS)))
            // 直接由 GPU 显示合成器输出 YUV420 NV12，省去 CPU 侧 BGRA -> YUV 转换
            streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            streamConfig.showsCursor = true
            streamConfig.queueDepth = 3
            streamConfig.capturesAudio = false

            let (currentStream, sameDisplay, excludedIDs): (SCStream?, Bool, Set<CGWindowID>) = stateLock.withLock {
                self.lastAppliedRequest = request
                return (
                    self.stream,
                    self.activeDisplayID == targetDisplay.displayID,
                    self.excludedWindowIDs
                )
            }

            let excludedWindows = content.windows.filter { excludedIDs.contains($0.windowID) }
            let filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedWindows)

            if let currentStream, sameDisplay, !forceRestartStream {
                try await currentStream.updateContentFilter(filter)
                try await currentStream.updateConfiguration(streamConfig)
                stateLock.withLock {
                    self.activeTier = request.tier
                    self.activeEncodeWidth = targetW
                    self.activeEncodeHeight = targetH
                }
                encoder.requestKeyFrame()
            } else {
                if let currentStream {
                    try? await currentStream.stopCapture()
                }
                let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
                try await newStream.startCapture()

                stateLock.withLock {
                    self.stream = newStream
                    self.activeDisplayID = targetDisplay.displayID
                    self.activeTier = request.tier
                    self.activeEncodeWidth = targetW
                    self.activeEncodeHeight = targetH
                }
                encoder.requestKeyFrame()
            }
        } catch {
            // 权限未授予或显示器热插拔过渡态，保持静默安全返回
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        // 核心省资源优化：当桌面完全静止（.idle / .blank）时直接跳过硬件编码与网络传输
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let rawStatus = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock()
        if self.stream === stream {
            self.stream = nil
        }
        stateLock.unlock()
    }

    // MARK: - Resolution Math

    /// 结合物理源像素、控制端窗口视口像素与 5M 带宽档位长边限制，计算最佳等比偶数编码尺寸
    public static func computeOptimalEncodeSize(
        sourcePixelWidth: Int,
        sourcePixelHeight: Int,
        viewportPixelWidth: Int,
        viewportPixelHeight: Int,
        maxLongEdge: Int
    ) -> (Int, Int) {
        let srcW = Double(max(320, sourcePixelWidth))
        let srcH = Double(max(240, sourcePixelHeight))
        var scale = 1.0

        // 1. 受当前 5M 带宽档位长边上限约束
        let srcLong = max(srcW, srcH)
        if maxLongEdge > 0 && srcLong > Double(maxLongEdge) {
            scale = min(scale, Double(maxLongEdge) / srcLong)
        }

        // 2. 受控制端窗口实际视口像素尺寸约束（窗口缩小时自动降低推流分辨率省带宽）
        if viewportPixelWidth >= 320 && viewportPixelHeight >= 240 {
            let vpScale = min(Double(viewportPixelWidth) / srcW, Double(viewportPixelHeight) / srcH)
            // 留 1.08x 轻微过采样余量防止文字缩放发虚，但绝不超过源像素 1.0
            scale = min(scale, min(1.0, vpScale * 1.08))
        }

        let finalW = max(320, Int((srcW * scale).rounded()) & ~1)
        let finalH = max(200, Int((srcH * scale).rounded()) & ~1)
        return (finalW, finalH)
    }
}
