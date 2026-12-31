import ARDCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 基于 ScreenCaptureKit 的高保真自适应抓屏引擎
/// - 远控模式采用原生 32BGRA + sRGB 直通 HEVC 4:4:4 编码器，零色度预降采样损失
/// - 静止 140ms 后自动触发 2 帧「静止桌面无损精修 (Still-Frame Polish)」，随后归零至 0.00 Mbps
/// - 自动监测物理显示器关闭/休眠/连续空帧，回调触发 CGVirtualDisplay 虚拟显示屏无缝接管
public final class AdaptiveScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onVideoPacket: ((VideoPacket) -> Void)?
    /// 当物理显示器处于关闭/休眠/离线导致无法采集有效画面时触发，以便自动挂载虚拟显示屏接管
    public var onPhysicalDisplayUnavailable: (() -> Void)?
    /// 编码前源头背压门控：当 TCP 发送队列在途未发完帧 >= 2 时在编码前直接跳过采样，保持编码器参考链 100% 不断裂、零 IDR 风暴
    public var canAcceptFrameForEncoding: (() -> Bool)?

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

    // 静止精修与空帧健康监测状态（仅在 captureQueue 访问）
    private var lastCompletePixelBuffer: CVPixelBuffer?
    private var lastCompletePTS: CMTime = .zero
    private var polishWorkItem: DispatchWorkItem?
    private var deepPolishWorkItem: DispatchWorkItem?
    private var consecutiveBlankFrames: Int = 0
    private var deadDisplayCheckTimer: DispatchSourceTimer?
    private var receivedAnyValidFrame: Bool = false

    public override init() {
        super.init()
        encoder.onEncodedPacket = { [weak self] packet in
            self?.onVideoPacket?(packet)
        }
    }

    public func requestKeyFrame() {
        encoder.requestKeyFrame()
        // 若桌面正处于完全静止状态，立即复用最近一帧完整缓冲补发关键帧，避免静止屏幕黑屏等待
        captureQueue.async { [weak self] in
            guard let self, let buf = self.lastCompletePixelBuffer else { return }
            let nextPTS = CMTimeAdd(self.lastCompletePTS, CMTime(value: 1, timescale: 60))
            self.lastCompletePTS = nextPTS
            self.encoder.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: nextPTS)
        }
    }

    public func updateExcludedWindows(_ windowIDs: Set<CGWindowID>) {
        let req: StreamConfigRequest? = stateLock.withLock {
            let changed = excludedWindowIDs != windowIDs
            excludedWindowIDs = windowIDs
            return changed ? lastAppliedRequest : nil
        }

        if let req, req.tier != .idle {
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

        captureQueue.async { [weak self] in
            self?.polishWorkItem?.cancel()
            self?.polishWorkItem = nil
            self?.deepPolishWorkItem?.cancel()
            self?.deepPolishWorkItem = nil
            self?.deadDisplayCheckTimer?.cancel()
            self?.deadDisplayCheckTimer = nil
            self?.lastCompletePixelBuffer = nil
            self?.consecutiveBlankFrames = 0
        }

        if let oldStream {
            try? await oldStream.stopCapture()
        }
        encoder.stop()
    }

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
            guard !content.displays.isEmpty else {
                onPhysicalDisplayUnavailable?()
                return
            }

            let targetDisplay: SCDisplay
            if let vID = VirtualDisplayAndPowerManager.shared.virtualDisplayID,
               request.displayID == nil,
               let vMatched = content.displays.first(where: { $0.displayID == vID }) {
                // 若虚拟显示屏已开启且客户端未强行指定其他屏幕，优先抓虚拟显示屏
                targetDisplay = vMatched
            } else if let targetID = request.displayID,
                      let matched = content.displays.first(where: { $0.displayID == targetID }) {
                targetDisplay = matched
            } else if let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                targetDisplay = main
            } else {
                targetDisplay = content.displays[0]
            }

            // 检查选中的物理屏是否正处于休眠关闭态
            if targetDisplay.displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID,
               CGDisplayIsAsleep(targetDisplay.displayID) != 0 {
                onPhysicalDisplayUnavailable?()
                return
            }

            let cgMode = CGDisplayCopyDisplayMode(targetDisplay.displayID)
            let logicalW = cgMode?.width ?? targetDisplay.width
            let logicalH = cgMode?.height ?? targetDisplay.height
            let sourcePixelW = max(logicalW, cgMode?.pixelWidth ?? logicalW)
            let sourcePixelH = max(logicalH, cgMode?.pixelHeight ?? logicalH)

            let (targetW, targetH) = Self.computeOptimalEncodeSize(
                sourcePixelWidth: sourcePixelW,
                sourcePixelHeight: sourcePixelH,
                logicalWidth: logicalW,
                logicalHeight: logicalH,
                viewportPixelWidth: request.viewportPixelWidth,
                viewportPixelHeight: request.viewportPixelHeight,
                maxLongEdge: request.tier.maxLongEdgePixels
            )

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
            // 核心画质升级：高清远控使用原生 32BGRA + sRGB 喂给 HEVC 4:4:4 编码器，100% 保留彩色文字边缘锐度
            if request.tier.usesChroma444 {
                streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
                streamConfig.colorSpaceName = CGColorSpace.sRGB
            } else {
                // GPU 硬件显示引擎零拷贝直出 Full-Range YCbCr 4:2:0 + sRGB，60fps 采集耗时 < 0.5ms
                streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                streamConfig.colorSpaceName = CGColorSpace.sRGB
            }
            streamConfig.showsCursor = true
            streamConfig.queueDepth = 2
            streamConfig.capturesAudio = false

            let (currentStream, sameDisplay, prevTier, excludedIDs): (SCStream?, Bool, StreamQualityTier, Set<CGWindowID>) = stateLock.withLock {
                self.lastAppliedRequest = request
                return (
                    self.stream,
                    self.activeDisplayID == targetDisplay.displayID,
                    self.activeTier,
                    self.excludedWindowIDs
                )
            }

            let pixelFormatChanged = (prevTier.usesChroma444 != request.tier.usesChroma444)
            let excludedWindows = content.windows.filter { excludedIDs.contains($0.windowID) }
            let filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedWindows)

            if let currentStream, sameDisplay, !forceRestartStream, !pixelFormatChanged {
                try await currentStream.updateContentFilter(filter)
                try await currentStream.updateConfiguration(streamConfig)
                stateLock.withLock {
                    self.activeTier = request.tier
                    self.activeEncodeWidth = targetW
                    self.activeEncodeHeight = targetH
                }
                requestKeyFrame()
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
                scheduleDeadPhysicalDisplayWatchdog(for: targetDisplay.displayID)
                encoder.requestKeyFrame()
            }
        } catch {
            onPhysicalDisplayUnavailable?()
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let rawStatus = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return
        }

        if status == .blank || status == .suspended {
            consecutiveBlankFrames += 1
            // 连续收到空白/挂起帧说明远程物理显示器已关闭电源或睡眠，立即触发虚拟显示屏接管
            if consecutiveBlankFrames == 8 {
                let dispID = stateLock.withLock { activeDisplayID }
                if dispID != VirtualDisplayAndPowerManager.shared.virtualDisplayID {
                    onPhysicalDisplayUnavailable?()
                }
            }
            return
        }

        guard status == .complete, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        receivedAnyValidFrame = true
        consecutiveBlankFrames = 0
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        lastCompletePixelBuffer = pixelBuffer
        lastCompletePTS = pts

        let tier = stateLock.withLock { activeTier }

        // 编码前源头背压门控：若网络发送队列正忙（在途 >= 2 帧），跳过本帧送编，绝不破坏已编码参考链；
        // 同时保留 320ms 静止补偿定时器，确保手势一停立刻补齐最新静止高清帧！
        if let canAccept = canAcceptFrameForEncoding, !canAccept() {
            if tier != .wallPreview && tier != .idle {
                scheduleStillFramePolishPass()
            }
            return
        }

        encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)

        if tier != .wallPreview && tier != .idle {
            scheduleStillFramePolishPass()
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let wasActivePhysical: Bool = stateLock.withLock {
            if self.stream === stream {
                self.stream = nil
            }
            return self.activeDisplayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID && self.activeTier != .idle
        }
        if wasActivePhysical {
            onPhysicalDisplayUnavailable?()
        }
    }

    // MARK: - Still-Frame Polish & Dead Display Watchdog

    /// 双级渐进超清锐化（Stage 1: 停手 200ms 快速收敛边缘；Stage 2: 静止阅读 620ms 深度雕琢静态文字至近乎无损原画）
    private func scheduleStillFramePolishPass() {
        polishWorkItem?.cancel()
        deepPolishWorkItem?.cancel()

        let stage1 = DispatchWorkItem { [weak self] in
            guard let self, let buf = self.lastCompletePixelBuffer else { return }
            if let canAccept = self.canAcceptFrameForEncoding, !canAccept() {
                self.scheduleStillFramePolishPass()
                return
            }
            let pts1 = CMTimeAdd(self.lastCompletePTS, CMTime(value: 1, timescale: 120))
            self.lastCompletePTS = pts1
            self.encoder.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts1, quality: 0.85)
        }
        polishWorkItem = stage1
        captureQueue.asyncAfter(deadline: .now() + 0.20, execute: stage1)

        let stage2 = DispatchWorkItem { [weak self] in
            guard let self, let buf = self.lastCompletePixelBuffer else { return }
            if let canAccept = self.canAcceptFrameForEncoding, !canAccept() {
                return
            }
            let pts2 = CMTimeAdd(self.lastCompletePTS, CMTime(value: 2, timescale: 120))
            self.lastCompletePTS = pts2
            self.encoder.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts2, quality: 0.95)
        }
        deepPolishWorkItem = stage2
        captureQueue.asyncAfter(deadline: .now() + 0.62, execute: stage2)
    }

    private func scheduleDeadPhysicalDisplayWatchdog(for displayID: UInt32) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.deadDisplayCheckTimer?.cancel()
            self.receivedAnyValidFrame = false

            guard displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID else { return }

            let timer = DispatchSource.makeTimerSource(queue: self.captureQueue)
            timer.schedule(deadline: .now() + 1.4)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.deadDisplayCheckTimer?.cancel()
                self.deadDisplayCheckTimer = nil
                if !self.receivedAnyValidFrame || CGDisplayIsAsleep(displayID) != 0 {
                    self.onPhysicalDisplayUnavailable?()
                }
            }
            timer.resume()
            self.deadDisplayCheckTimer = timer
        }
    }

    // MARK: - Integer-Aligned Sharp Resolution Math

    public static func computeOptimalEncodeSize(
        sourcePixelWidth: Int,
        sourcePixelHeight: Int,
        logicalWidth: Int = 0,
        logicalHeight: Int = 0,
        viewportPixelWidth: Int,
        viewportPixelHeight: Int,
        maxLongEdge: Int
    ) -> (Int, Int) {
        let srcW = Double(max(320, sourcePixelWidth))
        let srcH = Double(max(240, sourcePixelHeight))
        let srcLong = max(srcW, srcH)

        // 当未开启视口下采样 (viewportPixelWidth == 0) 且源像素在档位上限内时，100% 原始物理像素 1:1 直出
        if viewportPixelWidth <= 0 || viewportPixelHeight <= 0 {
            if maxLongEdge <= 0 || srcLong <= Double(maxLongEdge) {
                return (Int(srcW) & ~1, Int(srcH) & ~1)
            }
            // 若源为 5K (5120x2880) 而档位上限为 3840，优先判断是否可精准对齐到整数 1x 逻辑像素或等比高清偶数尺寸
            let scale = Double(maxLongEdge) / srcLong
            let w = max(320, Int((srcW * scale).rounded()) & ~1)
            let h = max(200, Int((srcH * scale).rounded()) & ~1)
            return (w, h)
        }

        // 用户主动开启了弱网窗口下采样时才按视口缩小
        var scale = 1.0
        if maxLongEdge > 0 && srcLong > Double(maxLongEdge) {
            scale = min(scale, Double(maxLongEdge) / srcLong)
        }
        if viewportPixelWidth >= 320 && viewportPixelHeight >= 240 {
            let vpScale = min(Double(viewportPixelWidth) / srcW, Double(viewportPixelHeight) / srcH)
            scale = min(scale, min(1.0, vpScale * 1.1))
        }

        let finalW = max(320, Int((srcW * scale).rounded()) & ~1)
        let finalH = max(200, Int((srcH * scale).rounded()) & ~1)
        return (finalW, finalH)
    }
}
