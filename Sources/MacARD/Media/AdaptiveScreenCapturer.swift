import ARDCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 采集状态、流切换和静止补帧都由 captureQueue 协调。
public final class AdaptiveScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onVideoPacket: ((VideoPacket) -> Void)?
    /// 当物理显示器处于关闭/休眠/离线导致无法采集有效画面时触发，以便自动挂载虚拟显示屏接管
    public var onPhysicalDisplayUnavailable: (() -> Void)?
    /// 在编码之前跳过拥塞期间的采样，保留已编码帧的引用关系。
    public var canAcceptFrameForEncoding: (() -> Bool)?

    private let captureQueue = DispatchQueue(label: "com.macard.screencapture.sample", qos: .userInteractive)
    private let encoder = HardwareVideoEncoder()

    private var stream: SCStream?
    private var activePlan: CapturePlan?
    private var excludedWindowIDs: Set<CGWindowID> = []
    private var latestRequest = StreamConfigRequest(tier: .idle)
    private var applyingConfiguration = false
    private var pendingConfiguration = false
    private var pendingRestart = false

    // 静止精修与空帧健康监测状态（仅在 captureQueue 访问）
    private var lastCompletePixelBuffer: CVPixelBuffer?
    private var lastCompletePTS: CMTime = .zero
    private var polishWorkItem: DispatchWorkItem?
    private var deepPolishWorkItem: DispatchWorkItem?
    private var consecutiveBlankFrames: Int = 0
    private var consecutiveMismatchedSizeFrames: Int = 0
    private var deadDisplayCheckTimer: DispatchSourceTimer?
    private var receivedAnyValidFrame: Bool = false
    private var transientConfigureRetryCount: Int = 0
    private var retryConfigurationWorkItem: DispatchWorkItem?

    public override init() {
        super.init()
        encoder.onEncodedPacket = { [weak self] packet in
            self?.onVideoPacket?(packet)
        }
    }

    public func requestKeyFrame() {
        captureQueue.async { [weak self] in
            self?.refreshKeyFrame()
        }
    }

    private func refreshKeyFrame() {
        guard stream != nil else { return }
        encoder.requestKeyFrame()
        // 静止时 ScreenCaptureKit 不一定有新帧。复用当前缓冲按档位码率生成 IDR，再由后续精修帧渐进锐化。
        if let buf = lastCompletePixelBuffer {
            lastCompletePTS = CMTimeAdd(lastCompletePTS, CMTime(value: 1, timescale: 60))
            encoder.encode(pixelBuffer: buf, presentationTime: lastCompletePTS)
            if activePlan?.tier != .wallPreview {
                scheduleStillFramePolishPass()
            }
        }
    }

    public func updateExcludedWindows(_ windowIDs: Set<CGWindowID>) {
        captureQueue.async { [weak self] in
            guard let self, self.excludedWindowIDs != windowIDs else { return }
            self.excludedWindowIDs = windowIDs
            if self.latestRequest.tier != .idle {
                self.enqueueConfiguration(self.latestRequest, restart: true)
            }
        }
    }

    public func stopCapture() {
        applyConfiguration(StreamConfigRequest(tier: .idle), forceRestartStream: true)
    }

    public func applyConfiguration(_ request: StreamConfigRequest, forceRestartStream: Bool = false) {
        captureQueue.async { [weak self] in
            self?.enqueueConfiguration(request, restart: forceRestartStream)
        }
    }

    // 只允许一个异步切换在执行。等待期间新到的配置合并到最后一次，避免旧预览后完成覆盖远控。
    private func enqueueConfiguration(_ request: StreamConfigRequest, restart: Bool) {
        latestRequest = request
        pendingConfiguration = true
        pendingRestart = pendingRestart || restart
        applyPendingConfiguration()
    }

    private func applyPendingConfiguration() {
        guard !applyingConfiguration, pendingConfiguration else { return }
        let request = latestRequest
        let restart = pendingRestart
        let excludedIDs = excludedWindowIDs
        pendingConfiguration = false
        pendingRestart = false
        applyingConfiguration = true
        Task {
            await performConfiguration(request, restart: restart, excludedIDs: excludedIDs)
            captureQueue.async {
                self.applyingConfiguration = false
                self.applyPendingConfiguration()
            }
        }
    }

    private func detachStream() -> SCStream? {
        let oldStream = stream
        stream = nil
        activePlan = nil
        retryConfigurationWorkItem?.cancel()
        retryConfigurationWorkItem = nil
        polishWorkItem?.cancel()
        polishWorkItem = nil
        deepPolishWorkItem?.cancel()
        deepPolishWorkItem = nil
        deadDisplayCheckTimer?.cancel()
        deadDisplayCheckTimer = nil
        lastCompletePixelBuffer = nil
        lastCompletePTS = .zero
        consecutiveBlankFrames = 0
        consecutiveMismatchedSizeFrames = 0
        receivedAnyValidFrame = false
        encoder.stop()
        return oldStream
    }

    private func stopDetachedStreamNonBlocking(_ oldStream: SCStream?) {
        guard let oldStream else { return }
        Task.detached(priority: .utility) {
            try? await oldStream.stopCapture()
        }
    }

    private func performConfiguration(_ request: StreamConfigRequest, restart: Bool,
                                      excludedIDs: Set<CGWindowID>) async {
        guard request.tier != .idle, CGPreflightScreenCaptureAccess() else {
            let old = captureQueue.sync {
                transientConfigureRetryCount = 0
                return detachStream()
            }
            stopDetachedStreamNonBlocking(old)
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let activeVirtualID = VirtualDisplayAndPowerManager.shared.virtualDisplayID

            // 多物理屏刚离线隐藏切换至独占虚拟屏的过渡期内，若 replayd 尚未刷出虚拟屏 ID：
            // 必须立即先解绑并异步停掉旧物理屏上的 800×450 预览流，确保后续重试不被旧 stream 阻断，也绝不泄漏模糊预览帧！
            if let vID = activeVirtualID, (request.displayID == nil || request.displayID == vID),
               !content.displays.contains(where: { $0.displayID == vID }) {
                let stale = captureQueue.sync {
                    activePlan?.displayID != vID ? detachStream() : nil
                }
                stopDetachedStreamNonBlocking(stale)
                scheduleTransientConfigurationRetryIfNeeded(expectedDisplayID: vID)
                return
            }

            guard !content.displays.isEmpty else {
                let stale = captureQueue.sync { detachStream() }
                stopDetachedStreamNonBlocking(stale)
                if let vID = activeVirtualID {
                    scheduleTransientConfigurationRetryIfNeeded(expectedDisplayID: vID)
                } else {
                    onPhysicalDisplayUnavailable?()
                }
                return
            }

            let targetDisplay: SCDisplay
            if let vID = activeVirtualID,
               request.displayID == nil,
               let vMatched = content.displays.first(where: { $0.displayID == vID }) {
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

            let plan = CapturePlan(
                request: request, displayID: targetDisplay.displayID,
                logicalWidth: logicalW, logicalHeight: logicalH,
                sourcePixelWidth: sourcePixelW, sourcePixelHeight: sourcePixelH
            )

            let reused = captureQueue.sync {
                guard !restart, stream != nil, receivedAnyValidFrame,
                      let old = activePlan, plan.canReuseCapture(from: old) else { return false }
                activePlan = plan
                encoder.configure(plan)
                if request.forceKeyFrame || plan != old { refreshKeyFrame() }
                return true
            }
            if reused { return }

            // 非阻塞后台停旧流：当旧流绑定的物理屏刚被离线卸载时，await old.stopCapture() 可能在 replayd 中挂起数秒，绝不能阻塞新虚拟屏开流！
            let old = captureQueue.sync { detachStream() }
            stopDetachedStreamNonBlocking(old)
            guard !captureQueue.sync(execute: { pendingConfiguration }) else { return }

            let filter = SCContentFilter(display: targetDisplay, excludingWindows: content.windows.filter {
                excludedIDs.contains($0.windowID)
            })
            let config = SCStreamConfiguration()
            config.width = plan.width
            config.height = plan.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(plan.tier.maxFPS))
            config.pixelFormat = plan.tier.usesChroma444 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            config.colorSpaceName = CGColorSpace.sRGB
            if plan.tier != .wallPreview {
                config.captureResolution = .best
            }
            // 不将远程光标编码进视频流：控制端直接使用本机 0ms 硬件光标，彻底消除「双鼠标拖影」与高延迟视觉感，同时避免移动鼠标触发静态桌面重编码
            config.showsCursor = false
            // 静止补帧会保留最近一帧，为采集和异步编码各留一个缓冲。
            config.queueDepth = 3
            config.capturesAudio = false

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            // startCapture 返回前就可能收到唯一的一帧静止桌面。
            captureQueue.sync {
                stream = newStream
                activePlan = plan
                encoder.configure(plan)
            }
            try await newStream.startCapture()
            captureQueue.sync {
                transientConfigureRetryCount = 0
            }
            scheduleInitialStaticFrameFallback(for: newStream, filter: filter, configuration: config, plan: plan)
            scheduleDeadPhysicalDisplayWatchdog(for: newStream, displayID: plan.displayID)
        } catch {
            let old = captureQueue.sync { detachStream() }
            stopDetachedStreamNonBlocking(old)
            if !captureQueue.sync(execute: { pendingConfiguration }) {
                if let vID = VirtualDisplayAndPowerManager.shared.virtualDisplayID {
                    scheduleTransientConfigurationRetryIfNeeded(expectedDisplayID: vID)
                } else {
                    onPhysicalDisplayUnavailable?()
                }
            }
        }
    }

    private func scheduleTransientConfigurationRetryIfNeeded(expectedDisplayID: UInt32?) {
        captureQueue.async { [weak self] in
            guard let self, self.latestRequest.tier != .idle, self.transientConfigureRetryCount < 25 else { return }
            self.transientConfigureRetryCount += 1
            self.retryConfigurationWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.latestRequest.tier != .idle else { return }
                let alreadyOnExpected = (self.stream != nil) && (expectedDisplayID == nil || self.activePlan?.displayID == expectedDisplayID)
                guard !alreadyOnExpected else { return }
                self.enqueueConfiguration(self.latestRequest, restart: true)
            }
            self.retryConfigurationWorkItem = work
            self.captureQueue.asyncAfter(deadline: .now() + 0.20, execute: work)
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard self.stream === stream, let plan = activePlan,
              outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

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
                let dispID = plan.displayID
                if dispID != VirtualDisplayAndPowerManager.shared.virtualDisplayID {
                    onPhysicalDisplayUnavailable?()
                }
            }
            return
        }

        guard status == .complete, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        if CVPixelBufferGetWidth(pixelBuffer) != plan.width || CVPixelBufferGetHeight(pixelBuffer) != plan.height {
            consecutiveMismatchedSizeFrames += 1
            if consecutiveMismatchedSizeFrames >= 3 {
                consecutiveMismatchedSizeFrames = 0
                enqueueConfiguration(latestRequest, restart: true)
            }
            return
        }

        consecutiveMismatchedSizeFrames = 0
        receivedAnyValidFrame = true
        consecutiveBlankFrames = 0
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        lastCompletePixelBuffer = pixelBuffer
        lastCompletePTS = pts

        if canAcceptFrameForEncoding?() != false {
            encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
        }
        if plan.tier != .wallPreview {
            scheduleStillFramePolishPass()
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        captureQueue.async { [weak self] in
            guard let self, self.stream === stream, let plan = self.activePlan else { return }
            _ = self.detachStream()
            if plan.displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID {
                self.onPhysicalDisplayUnavailable?()
            }
        }
    }

    // MARK: - Initial Static-Frame Guarantee, Still-Frame Polish & Dead Display Watchdog

    /// 当远程虚拟显示屏或桌面 100% 静止（且 showsCursor = false）时，事件驱动的 SCStream 可能因无像素变化而不主动吐出第 0 帧。
    /// 若开流 120ms 后仍未收到首帧，立即通过 SCScreenshotManager 主动抓取一张完整静态帧送入硬编与渐进锐化，确保首帧秒出。
    private func scheduleInitialStaticFrameFallback(
        for watchedStream: SCStream,
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        plan: CapturePlan
    ) {
        Task.detached(priority: .userInitiated) { [weak self, weak watchedStream] in
            for delayNs: UInt64 in [120_000_000, 280_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self, let watchedStream else { return }
                let stillWaiting = self.captureQueue.sync {
                    self.stream === watchedStream && !self.receivedAnyValidFrame && self.activePlan == plan
                }
                guard stillWaiting else { return }

                guard let sampleBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                    contentFilter: filter,
                    configuration: configuration
                ) else {
                    continue
                }

                let delivered = self.captureQueue.sync { () -> Bool in
                    guard self.stream === watchedStream,
                          !self.receivedAnyValidFrame,
                          let currentPlan = self.activePlan,
                          currentPlan == plan,
                          CMSampleBufferIsValid(sampleBuffer),
                          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                          CVPixelBufferGetWidth(pixelBuffer) == currentPlan.width,
                          CVPixelBufferGetHeight(pixelBuffer) == currentPlan.height else {
                        return false
                    }
                    let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let pts = (rawPTS.isNumeric && rawPTS.seconds > 0)
                        ? rawPTS
                        : CMClockGetTime(CMClockGetHostTimeClock())
                    self.receivedAnyValidFrame = true
                    self.consecutiveBlankFrames = 0
                    self.consecutiveMismatchedSizeFrames = 0
                    self.lastCompletePixelBuffer = pixelBuffer
                    self.lastCompletePTS = pts
                    self.encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
                    if currentPlan.tier != .wallPreview {
                        self.scheduleStillFramePolishPass()
                    }
                    return true
                }
                if delivered {
                    return
                }
            }
        }
    }

    /// 停止变化后分两次压低硬件 MaxAllowedFrameQP 补发超清残差帧，拥塞时等待编码前的背压解除。
    private func scheduleStillFramePolishPass() {
        polishWorkItem?.cancel()
        deepPolishWorkItem?.cancel()
        guard let tier = activePlan?.tier, tier != .idle, tier != .wallPreview else { return }
        let qps = tier.stillPolishQPs

        let stage1 = DispatchWorkItem { [weak self] in
            guard let self, let buf = self.lastCompletePixelBuffer else { return }
            if let canAccept = self.canAcceptFrameForEncoding, !canAccept() {
                self.scheduleStillFramePolishPass()
                return
            }
            let pts1 = CMTimeAdd(self.lastCompletePTS, CMTime(value: 1, timescale: 120))
            self.lastCompletePTS = pts1
            self.encoder.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts1, maxQP: qps.stage1)
        }
        polishWorkItem = stage1
        captureQueue.asyncAfter(deadline: .now() + 0.14, execute: stage1)

        let stage2 = DispatchWorkItem { [weak self] in
            guard let self, let buf = self.lastCompletePixelBuffer else { return }
            if let canAccept = self.canAcceptFrameForEncoding, !canAccept() {
                return
            }
            let pts2 = CMTimeAdd(self.lastCompletePTS, CMTime(value: 2, timescale: 120))
            self.lastCompletePTS = pts2
            self.encoder.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts2, maxQP: qps.stage2)
        }
        deepPolishWorkItem = stage2
        captureQueue.asyncAfter(deadline: .now() + 0.42, execute: stage2)
    }

    private func scheduleDeadPhysicalDisplayWatchdog(for watchedStream: SCStream, displayID: UInt32) {
        captureQueue.async { [weak self, weak watchedStream] in
            guard let self, let watchedStream, self.stream === watchedStream else { return }
            self.deadDisplayCheckTimer?.cancel()

            guard displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID else { return }

            let timer = DispatchSource.makeTimerSource(queue: self.captureQueue)
            timer.schedule(deadline: .now() + 1.4)
            timer.setEventHandler { [weak self, weak watchedStream] in
                guard let self, let watchedStream, self.stream === watchedStream else { return }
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
}
