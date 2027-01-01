import ARDCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// 采集状态、流切换和静止补帧都由 captureQueue 协调。
public final class AdaptiveScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onVideoPacket: ((VideoPacket) -> Void)?
    /// 在 captureQueue 汇报启动进度，首个可解码的同步帧或停止采集时清除。
    public var onStartupStatus: ((VideoStartupStatus?) -> Void)?
    /// 当物理显示器处于关闭/休眠/离线导致无法采集有效画面时触发，以便自动挂载虚拟显示屏接管
    public var onPhysicalDisplayUnavailable: (() -> Void)?
    /// 在编码之前跳过拥塞期间的采样，保留已编码帧的引用关系。
    public var canAcceptFrameForEncoding: (() -> Bool)?

    private let captureQueue = DispatchQueue(label: "com.macard.screencapture.sample", qos: .userInteractive)
    private var encoder: HardwareVideoEncoder?

    private var stream: SCStream?
    private var activePlan: CapturePlan?
    private var excludedWindowIDs: Set<CGWindowID> = []
    private var latestRequest = StreamConfigRequest(tier: .idle)
    // 每次换流都撤销旧代次，不等待可能挂起的系统调用返回。
    private var generation: UInt64 = 0
    private var setupTask: Task<Void, Never>?
    private var startupTimeout: DispatchWorkItem?
    private var retryWorkItem: DispatchWorkItem?
    private static let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2]
    private var retries = 0
    private var encoderFallbackLevel = 0
    private var firstKeyFrameAt: DispatchTime?

    // 静止精修与空帧健康监测状态（仅在 captureQueue 访问）
    private var lastCompletePixelBuffer: CVPixelBuffer?
    private var lastCompletePTS: CMTime = .zero
    private var polishWorkItem: DispatchWorkItem?
    private var deepPolishWorkItem: DispatchWorkItem?
    private var consecutiveBlankFrames: Int = 0
    private var consecutiveMismatchedSizeFrames: Int = 0

    public override init() {
        super.init()
    }

    public func requestKeyFrame() {
        captureQueue.async { [weak self] in
            self?.refreshKeyFrame()
        }
    }

    private func refreshKeyFrame() {
        guard stream != nil, let encoder, firstKeyFrameAt != nil else { return }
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
            if self.stream != nil {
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

    private func enqueueConfiguration(_ request: StreamConfigRequest, restart: Bool) {
        let previous = latestRequest
        latestRequest = request
        // forceKeyFrame 只是刷新请求。重复订阅不打断正在进行的启动，也不重置重试预算。
        if !restart, previous.tier == request.tier, previous.displayID == request.displayID,
           previous.viewportPixelWidth == request.viewportPixelWidth,
           previous.viewportPixelHeight == request.viewportPixelHeight,
           previous.preferHEVC == request.preferHEVC {
            if request.forceKeyFrame { refreshKeyFrame() }
            return
        }

        retries = 0
        encoderFallbackLevel = 0
        if !restart, firstKeyFrameAt != nil, previous.displayID == request.displayID,
           request.tier != .idle, let old = activePlan, let encoder,
           let mode = CGDisplayCopyDisplayMode(old.displayID) {
            let plan = CapturePlan(
                request: request, displayID: old.displayID,
                logicalWidth: mode.width, logicalHeight: mode.height,
                sourcePixelWidth: max(mode.width, mode.pixelWidth),
                sourcePixelHeight: max(mode.height, mode.pixelHeight)
            )
            if plan.canReuseCapture(from: old), plan.preferHEVC == old.preferHEVC {
                activePlan = plan
                encoder.configure(plan)
                refreshKeyFrame()
                return
            }
        }

        detachStream()
        guard request.tier != .idle else {
            onStartupStatus?(nil)
            return
        }
        beginAttempt()
    }

    private func detachStream() {
        generation &+= 1
        setupTask?.cancel()
        setupTask = nil
        startupTimeout?.cancel()
        startupTimeout = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
        let oldStream = stream
        stream = nil
        activePlan = nil
        polishWorkItem?.cancel()
        polishWorkItem = nil
        deepPolishWorkItem?.cancel()
        deepPolishWorkItem = nil
        lastCompletePixelBuffer = nil
        lastCompletePTS = .zero
        consecutiveBlankFrames = 0
        consecutiveMismatchedSizeFrames = 0
        firstKeyFrameAt = nil
        encoder?.stop()
        encoder = nil
        if let oldStream {
            Task.detached(priority: .utility) { try? await oldStream.stopCapture() }
        }
    }

    private func waitForStartup(_ progress: String, timeout: String,
                                encoding: Bool = false, physicalUnavailable: Bool = false) {
        startupTimeout?.cancel()
        onStartupStatus?(VideoStartupStatus(progress))
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.firstKeyFrameAt == nil else { return }
            self.recover(timeout, encoding: encoding, physicalUnavailable: physicalUnavailable)
        }
        startupTimeout = work
        captureQueue.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func recover(_ reason: String, encoding: Bool = false, physicalUnavailable: Bool = false) {
        // 一开流就停止、尺寸不对或一直空白，都计入同一个预算。稳定工作后再发生的中断另计。
        if let firstKeyFrameAt, DispatchTime.now() >= firstKeyFrameAt + 10 { retries = 0 }
        detachStream()
        guard latestRequest.tier != .idle else { return }
        if physicalUnavailable { onPhysicalDisplayUnavailable?() }
        guard retries < Self.retryDelays.count else {
            onStartupStatus?(VideoStartupStatus(reason + "，请刷新视频", failed: true))
            return
        }
        let delay = Self.retryDelays[retries]
        retries += 1
        if encoding { encoderFallbackLevel += 1 }
        onStartupStatus?(VideoStartupStatus("\(reason)，正在重试（\(retries)/\(Self.retryDelays.count)）"))
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.retryWorkItem = nil
            self.beginAttempt()
        }
        retryWorkItem = work
        captureQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleCaptureError(_ error: Error, stage: String, physicalUnavailable: Bool = false) {
        let nsError = error as NSError
        // 不把可能携带路径或窗口标题的系统错误描述发给对端。
        if nsError.domain == SCStreamError.errorDomain,
           let code = SCStreamError.Code(rawValue: nsError.code),
           code == .userStopped || code == .userDeclined || code == .missingEntitlements {
            detachStream()
            let reason = code == .userStopped ? "远端已停止共享屏幕" : "远端系统拒绝屏幕采集"
            onStartupStatus?(VideoStartupStatus("\(reason)（\(nsError.code)）", failed: true))
            return
        }
        recover("\(stage)（\(nsError.code)）", physicalUnavailable: physicalUnavailable)
    }

    private func beginAttempt() {
        guard CGPreflightScreenCaptureAccess() else {
            onStartupStatus?(VideoStartupStatus("远端未授予屏幕录制权限", failed: true))
            return
        }
        let token = generation
        waitForStartup("正在获取远端显示器列表", timeout: "获取远端显示器列表超时")
        setupTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                self?.captureQueue.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.setupTask = nil
                    self.prepareStream(content)
                }
            } catch {
                self?.captureQueue.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.handleCaptureError(error, stage: "无法获取远端显示器列表")
                }
            }
        }
    }

    private func prepareStream(_ content: SCShareableContent) {
        let request = latestRequest
        let virtualID = VirtualDisplayAndPowerManager.shared.virtualDisplayID
        let targetDisplay: SCDisplay
        // 独占模式必须等待指定虚拟屏。切屏期间不改抓列表中的其他物理屏。
        if let id = virtualID ?? request.displayID {
            guard let target = content.displays.first(where: { $0.displayID == id }) else {
                recover(virtualID == nil ? "远端所选显示器尚未就绪" : "远端虚拟屏尚未就绪")
                return
            }
            targetDisplay = target
        } else if let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first {
            targetDisplay = main
        } else {
            recover("远端没有可采集的显示器", physicalUnavailable: true)
            return
        }
        let id = targetDisplay.displayID
        if virtualID == nil && CGDisplayIsAsleep(id) != 0 {
            recover("远端物理屏已休眠", physicalUnavailable: true)
            return
        }

        let mode = CGDisplayCopyDisplayMode(id)
        let logicalW = mode?.width ?? targetDisplay.width
        let logicalH = mode?.height ?? targetDisplay.height
        let plan = CapturePlan(
            request: request, displayID: id, logicalWidth: logicalW, logicalHeight: logicalH,
            sourcePixelWidth: max(logicalW, mode?.pixelWidth ?? logicalW),
            sourcePixelHeight: max(logicalH, mode?.pixelHeight ?? logicalH)
        )
        let filter = SCContentFilter(display: targetDisplay, excludingWindows: content.windows.filter {
            excludedWindowIDs.contains($0.windowID)
        })
        let config = SCStreamConfiguration()
        config.width = plan.width
        config.height = plan.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(plan.tier.maxFPS))
        // 在采集本身失败后，改由 VideoToolbox 做色彩转换，避免反复要求系统按同一组合缩放并输出 NV12。
        let alternateCapture = retries > 0 && encoderFallbackLevel == 0
        config.pixelFormat = plan.tier.usesChroma444 || alternateCapture ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        if plan.tier != .wallPreview && !alternateCapture { config.captureResolution = .best }
        config.showsCursor = false
        config.queueDepth = 3
        config.capturesAudio = false

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        } catch {
            handleCaptureError(error, stage: "远端无法注册屏幕采集输出")
            return
        }

        // startCapture 返回前可能已经收到唯一的静止帧，先注册身份与编码回调。
        let token = generation
        stream = newStream
        activePlan = plan
        let newEncoder = HardwareVideoEncoder()
        encoder = newEncoder
        newEncoder.onEncodedPacket = { [weak self] packet in
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.handleEncodedPacket(packet)
            }
        }
        newEncoder.onConfigurationFailure = { [weak self] in
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.recover("远端无法创建视频编码器", encoding: true)
            }
        }
        newEncoder.configure(plan, fallbackLevel: encoderFallbackLevel)
        waitForStartup("正在启动远端屏幕采集", timeout: "启动远端屏幕采集超时")
        setupTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await newStream.startCapture()
            } catch {
                self?.captureQueue.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.handleCaptureError(error, stage: "远端屏幕采集启动失败")
                }
                return
            }
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token else {
                    Task.detached(priority: .utility) { try? await newStream.stopCapture() }
                    return
                }
                self.setupTask = nil
                guard self.lastCompletePixelBuffer == nil else { return }
                self.waitForStartup("等待远端采集首帧", timeout: "远端未采集到画面",
                                    physicalUnavailable: virtualID == nil)
                self.scheduleInitialStaticFrameFallback(for: newStream, filter: filter, configuration: config, plan: plan)
            }
        }
    }

    private func handleEncodedPacket(_ packet: VideoPacket) {
        if packet.isKeyFrame {
            guard packet.hasKeyFrameData else {
                recover("远端关键帧缺少视频数据或解码参数", encoding: true)
                return
            }
            if firstKeyFrameAt == nil {
                firstKeyFrameAt = .now()
                startupTimeout?.cancel()
                startupTimeout = nil
                onStartupStatus?(nil)
            }
        }
        guard firstKeyFrameAt != nil else { return }
        onVideoPacket?(packet)
    }

    private func acceptPixelBuffer(_ buffer: CVPixelBuffer, pts: CMTime) {
        let isFirst = lastCompletePixelBuffer == nil
        if isFirst {
            waitForStartup("正在编码远端首帧", timeout: "远端已采集画面，但未生成视频关键帧", encoding: true)
        }
        consecutiveMismatchedSizeFrames = 0
        consecutiveBlankFrames = 0
        lastCompletePixelBuffer = buffer
        lastCompletePTS = pts.isNumeric && pts > .zero ? pts : CMClockGetTime(CMClockGetHostTimeClock())
        if isFirst || canAcceptFrameForEncoding?() != false {
            encoder?.encode(pixelBuffer: buffer, presentationTime: lastCompletePTS)
        }
        if activePlan?.tier != .wallPreview {
            scheduleStillFramePolishPass()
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
            if consecutiveBlankFrames == 8 {
                let physical = plan.displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID
                recover("远端屏幕采集持续空白或挂起", physicalUnavailable: physical)
            }
            return
        }

        guard status == .complete, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        if CVPixelBufferGetWidth(pixelBuffer) != plan.width || CVPixelBufferGetHeight(pixelBuffer) != plan.height {
            consecutiveMismatchedSizeFrames += 1
            if consecutiveMismatchedSizeFrames >= 3 {
                recover("远端采集画面与请求尺寸不一致")
            }
            return
        }

        acceptPixelBuffer(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        captureQueue.async { [weak self] in
            guard let self, self.stream === stream, let plan = self.activePlan else { return }
            let asleep = plan.displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID
                && CGDisplayIsAsleep(plan.displayID) != 0
            self.handleCaptureError(error, stage: "远端屏幕采集中断", physicalUnavailable: asleep)
        }
    }

    // MARK: - Initial Static Frame and Still-Frame Polish

    /// 静止桌面没有采集回调时，沿用当前流的窗口过滤器补抓一帧，超时仍由采集队列处理。
    private func scheduleInitialStaticFrameFallback(
        for watchedStream: SCStream,
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        plan: CapturePlan
    ) {
        setupTask = Task.detached(priority: .userInitiated) { [weak self, weak watchedStream] in
            for delayNs: UInt64 in [120_000_000, 280_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let queue = self?.captureQueue, let watchedStream else { return }
                let stillWaiting = queue.sync {
                    self?.stream === watchedStream && self?.lastCompletePixelBuffer == nil && self?.activePlan == plan
                }
                guard stillWaiting else { return }

                guard let sampleBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                    contentFilter: filter,
                    configuration: configuration
                ) else {
                    continue
                }

                let delivered = queue.sync { () -> Bool in
                    guard let self, self.stream === watchedStream,
                          self.lastCompletePixelBuffer == nil,
                          let currentPlan = self.activePlan,
                          currentPlan == plan,
                          CMSampleBufferIsValid(sampleBuffer),
                          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                          CVPixelBufferGetWidth(pixelBuffer) == currentPlan.width,
                          CVPixelBufferGetHeight(pixelBuffer) == currentPlan.height else {
                        return false
                    }
                    self.acceptPixelBuffer(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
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
            self.encoder?.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts1, maxQP: qps.stage1)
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
            self.encoder?.encodeStillPolishFrame(pixelBuffer: buf, presentationTime: pts2, maxQP: qps.stage2)
        }
        deepPolishWorkItem = stage2
        captureQueue.asyncAfter(deadline: .now() + 0.42, execute: stage2)
    }
}
