import ARDCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// 采集状态、流切换和静止补帧都由 captureQueue 协调。
public final class AdaptiveScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// 传回实际采集的屏幕和对应的 WindowServer 显示时刻，供发送端将输入与该画面绑定。
    public var onVideoPacket: ((VideoPacket, UInt32, UInt64, DispatchTime?) -> Void)?
    /// 与视频包携带同一采集代次，防止已排队的旧状态覆盖新的订阅。
    public var onStartupStatus: ((VideoStartupStatus?, UInt64) -> Void)?
    /// 当物理显示器处于关闭/休眠/离线导致无法采集有效画面时触发，以便自动挂载虚拟显示屏接管
    public var onPhysicalDisplayUnavailable: ((UInt64) -> Void)?
    /// 在编码之前跳过拥塞期间的采样，保留已编码帧的引用关系。
    public var canAcceptFrameForEncoding: (() -> Bool)?

    private let captureQueue = DispatchQueue(label: "com.macard.screencapture.sample", qos: .userInteractive)
    // 遥测队列可直接取快照，不同步等待采集队列或 VideoToolbox。
    private let encoderLock = NSLock()
    private var currentEncoder: HardwareVideoEncoder?
    private var encoder: HardwareVideoEncoder? {
        get { encoderLock.withLock { currentEncoder } }
        set { encoderLock.withLock { currentEncoder = newValue } }
    }
    public var encodingDiagnostics: VideoEncodingDiagnostics? { encoder?.encodingDiagnostics }

    private var stream: SCStream?
    private var source: (filter: SCContentFilter, configuration: SCStreamConfiguration)?
    private var activePlan: CapturePlan?
    private var excludedWindowIDs: Set<CGWindowID> = []
    private var latestRequest = StreamConfigRequest(tier: .idle)
    // 每次换流都撤销旧代次，不等待可能挂起的系统调用返回。
    private var generation: UInt64 = 0
    private var captureEpoch: UInt64 = 0
    private var setupTask: Task<Void, Never>?
    private var startupTimeout: DispatchWorkItem?
    private var retryWorkItem: DispatchWorkItem?
    private var recovery = CaptureRetryPolicy()
    private var firstKeyFrameAt: DispatchTime?
    private var refreshTask: Task<Void, Never>?
    private var refreshTimeout: DispatchWorkItem?
    private var awaitingRefreshPixel = false
    private var unansweredSamples = 0
    private var encodingTimeout: DispatchWorkItem?
    private var stoppedTimeout: DispatchWorkItem?

    // 静止精修与空帧健康监测状态（仅在 captureQueue 访问）
    // 首帧状态独立于缓存寿命。静止精修完成后即可归还 5K 采集缓冲。
    private var hasCapturedPixel = false
    private var lastCompletePixelBuffer: CVPixelBuffer?
    private var lastCompletePTS: CMTime = .zero
    private var lastDisplayTime: DispatchTime?
    private var delivery = CaptureDeliverySchedule()
    private var deliveryTimer: DispatchSourceTimer?
    private var polishTicket: CapturePolishTicket?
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

    /// 网络在途量重新低于水位时触发。串行队列再次检查容量，避免唤醒与后续拥塞交错。
    public func encodingCapacityAvailable() {
        captureQueue.async { [weak self] in
            self?.deliverPendingSample(capacityRestored: true)
        }
    }

    private func refreshKeyFrame() {
        guard let source, let stream, let plan = activePlan, firstKeyFrameAt != nil,
              stoppedTimeout == nil, refreshTimeout == nil else { return }
        // 优先等新采样，静止时按同一过滤器取一张当前截图。重复请求共用截止时间。
        cancelDeferredDelivery()
        awaitingRefreshPixel = true
        let token = generation
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.refreshTimeout != nil else { return }
            let encoding = !self.awaitingRefreshPixel
            self.recover(encoding ? "远端刷新时未生成视频关键帧" : "远端刷新时未采集到新画面", encoding: encoding)
        }
        refreshTimeout = timeout
        captureQueue.asyncAfter(deadline: .now() + 2.5, execute: timeout)
        refreshTask = captureStillFrame(for: stream, filter: source.filter, configuration: source.configuration,
                                        plan: plan, refreshing: true)
    }

    private func cancelRefresh() {
        awaitingRefreshPixel = false
        refreshTask?.cancel()
        refreshTask = nil
        refreshTimeout?.cancel()
        refreshTimeout = nil
    }

    private func resetEncodingWatchdog() {
        unansweredSamples = 0
        encodingTimeout?.cancel()
        encodingTimeout = nil
    }

    /// 只有连续提交采样却一直没有收到编码回调才计时。桌面静止或网络背压都不触发。
    private func trackSubmittedSample() {
        guard firstKeyFrameAt != nil, encodingTimeout == nil else { return }
        unansweredSamples += 1
        guard unansweredSamples >= 3 else { return }
        let token = generation
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.unansweredSamples >= 3 else { return }
            self.recover("远端视频编码停止响应", encoding: true)
        }
        encodingTimeout = timeout
        captureQueue.asyncAfter(deadline: .now() + 2.5, execute: timeout)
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

    public func applyConfiguration(_ request: StreamConfigRequest, forceRestartStream: Bool = false,
                                   captureEpoch: UInt64 = 0) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let changed = self.captureEpoch != captureEpoch
            // 自适应窗口变化会更新代次。若实际采集尺寸不变，仍由下面的采集计划判断能否复用。
            let resized = self.latestRequest.tier == request.tier
                && (self.latestRequest.viewportPixelWidth != request.viewportPixelWidth
                    || self.latestRequest.viewportPixelHeight != request.viewportPixelHeight)
            self.captureEpoch = captureEpoch
            self.enqueueConfiguration(request, restart: forceRestartStream || (changed && !resized))
        }
    }

    private func enqueueConfiguration(_ request: StreamConfigRequest, restart: Bool) {
        let previous = latestRequest
        latestRequest = request
        // forceKeyFrame 只是刷新请求。重复订阅不打断正在进行的启动，也不重置重试预算。
        if !restart, previous.hasSameCaptureParameters(as: request) {
            if request.forceKeyFrame { refreshKeyFrame() }
            return
        }

        recovery = CaptureRetryPolicy()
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
            onStartupStatus?(nil, captureEpoch)
            return
        }
        beginAttempt()
    }

    private func detachStream() {
        generation &+= 1
        cancelRefresh()
        resetEncodingWatchdog()
        stoppedTimeout?.cancel()
        stoppedTimeout = nil
        setupTask?.cancel()
        setupTask = nil
        startupTimeout?.cancel()
        startupTimeout = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
        let oldStream = stream
        stream = nil
        source = nil
        activePlan = nil
        cancelDeferredDelivery()
        hasCapturedPixel = false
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
        onStartupStatus?(VideoStartupStatus(progress), captureEpoch)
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
        let next = recovery.retry(at: .now(), firstKeyFrameAt: firstKeyFrameAt, encoding: encoding,
                                  hadStream: stream != nil,
                                  prefers444: latestRequest.preferHEVC && latestRequest.tier.usesChroma444)
        detachStream()
        guard latestRequest.tier != .idle else { return }
        if physicalUnavailable { onPhysicalDisplayUnavailable?(captureEpoch) }
        guard let delay = next else {
            onStartupStatus?(VideoStartupStatus(reason + "，请刷新视频", failed: true), captureEpoch)
            return
        }
        onStartupStatus?(VideoStartupStatus("\(reason)，正在重试（\(recovery.attempts)/\(CaptureRetryPolicy.delays.count)）"), captureEpoch)
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.retryWorkItem = nil
            self.beginAttempt()
        }
        retryWorkItem = work
        captureQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func isTerminalCaptureError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == SCStreamError.errorDomain,
              let code = SCStreamError.Code(rawValue: nsError.code) else { return false }
        return code == .userStopped || code == .userDeclined || code == .missingEntitlements
    }

    private func handleCaptureError(_ error: Error, stage: String, physicalUnavailable: Bool = false) {
        let nsError = error as NSError
        // 不把可能携带路径或窗口标题的系统错误描述发给对端。
        if Self.isTerminalCaptureError(error) {
            detachStream()
            let reason = nsError.code == SCStreamError.Code.userStopped.rawValue ? "远端已停止共享屏幕" : "远端系统拒绝屏幕采集"
            onStartupStatus?(VideoStartupStatus("\(reason)（\(nsError.code)）", failed: true), captureEpoch)
            return
        }
        recover("\(stage)（\(nsError.code)）", physicalUnavailable: physicalUnavailable)
    }

    private func beginAttempt() {
        guard CGPreflightScreenCaptureAccess() else {
            onStartupStatus?(VideoStartupStatus("远端未授予屏幕录制权限", failed: true), captureEpoch)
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
        let manager = VirtualDisplayAndPowerManager.shared
        guard !manager.isRestoringPhysicalDisplays else {
            recover("远端物理显示器尚未就绪")
            return
        }
        let virtualID = manager.virtualDisplayID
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
        let alternateCapture = recovery.alternateCapture
        config.pixelFormat = plan.tier.usesChroma444 || alternateCapture ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        if plan.tier != .wallPreview && !alternateCapture { config.captureResolution = .best }
        // 采集与静止刷新共用此配置，由 WindowServer 合成当前应用真正的光标及热点。
        config.showsCursor = plan.includesCursor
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
        source = (filter, config)
        activePlan = plan
        let newEncoder = HardwareVideoEncoder()
        encoder = newEncoder
        newEncoder.onTimedPacket = { [weak self] packet, displayTime in
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token, self.stoppedTimeout == nil else { return }
                self.handleEncodedPacket(packet, displayTime: displayTime)
            }
        }
        newEncoder.onConfigurationFailure = { [weak self] in
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token, self.stoppedTimeout == nil else { return }
                self.recover("远端无法创建视频编码器", encoding: true)
            }
        }
        newEncoder.onEncodingFailure = { [weak self] in
            self?.captureQueue.async { [weak self] in
                guard let self, self.generation == token, self.stoppedTimeout == nil else { return }
                self.recover("远端视频编码连续失败", encoding: true)
            }
        }
        newEncoder.configure(plan, fallbackLevel: recovery.fallbackLevel)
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
                guard !self.hasCapturedPixel, self.stoppedTimeout == nil else { return }
                self.waitForStartup("等待远端采集首帧", timeout: "远端未采集到画面",
                                    physicalUnavailable: virtualID == nil)
                self.setupTask = self.captureStillFrame(for: newStream, filter: filter, configuration: config,
                                                        plan: plan, refreshing: false)
            }
        }
    }

    private func handleEncodedPacket(_ packet: VideoPacket, displayTime: DispatchTime?) {
        resetEncodingWatchdog()
        if packet.isKeyFrame {
            guard packet.hasKeyFrameData else {
                recover("远端关键帧缺少视频数据或解码参数", encoding: true)
                return
            }
            if firstKeyFrameAt == nil {
                firstKeyFrameAt = .now()
                startupTimeout?.cancel()
                startupTimeout = nil
                onStartupStatus?(nil, captureEpoch)
            }
            if !awaitingRefreshPixel { cancelRefresh() }
        }
        guard firstKeyFrameAt != nil, let plan = activePlan else { return }
        onVideoPacket?(packet, plan.displayID, captureEpoch, displayTime)
    }

    private func acceptPixelBuffer(_ buffer: CVPixelBuffer, pts: CMTime, displayTime: DispatchTime?,
                                   minorDamage: Bool = false) {
        let now = DispatchTime.now()
        let isFirst = !hasCapturedPixel
        if isFirst {
            hasCapturedPixel = true
            waitForStartup("正在编码远端首帧", timeout: "远端已采集画面，但未生成视频关键帧", encoding: true)
        }
        consecutiveMismatchedSizeFrames = 0
        consecutiveBlankFrames = 0
        let preservePolish = minorDamage && !isFirst && !awaitingRefreshPixel
        if preservePolish {
            polishTicket = polishTicket?.replacingSample()
        } else {
            polishTicket?.cancel()
            polishTicket = nil
        }
        lastCompletePixelBuffer = buffer
        lastDisplayTime = displayTime
        lastCompletePTS = pts.isNumeric && pts > .zero ? pts : CMClockGetTime(CMClockGetHostTimeClock())
        let refreshing = awaitingRefreshPixel
        if refreshing {
            awaitingRefreshPixel = false
            refreshTask?.cancel()
            refreshTask = nil
            encoder?.requestKeyFrame()
        }
        let submit = isFirst || refreshing || canAcceptFrameForEncoding?() != false
        if delivery.sample(at: now, submitted: submit, polish: activePlan?.tier != .wallPreview,
                           minorDamage: preservePolish) {
            encoder?.recordSkippedSample()
        }
        if submit, let encoder, let plan = activePlan {
            submitMotion(buffer, encoder: encoder, plan: plan, at: now)
        }
        scheduleDelivery()
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard self.stream === stream, let plan = activePlan, stoppedTimeout == nil,
              outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let rawStatus = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return
        }

        if status == .stopped {
            // .stopped 可能早于带有 userStopped 的 delegate 通知。先停发，优先尊重用户停止共享。
            startupTimeout?.cancel()
            setupTask?.cancel()
            cancelRefresh()
            resetEncodingWatchdog()
            cancelDeferredDelivery()
            let timeout = DispatchWorkItem { [weak self, weak stream] in
                guard let self, let stream, self.stream === stream else { return }
                self.recover("远端屏幕采集已中断")
            }
            stoppedTimeout = timeout
            captureQueue.asyncAfter(deadline: .now() + 0.5, execute: timeout)
            return
        }
        if status == .blank || status == .suspended {
            cancelDeferredDelivery()
            consecutiveBlankFrames += 1
            if consecutiveBlankFrames == 8 {
                let physical = plan.displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID
                recover("远端屏幕采集持续空白或挂起", physicalUnavailable: physical)
            }
            return
        }

        guard status == .complete || status == .started,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        if CVPixelBufferGetWidth(pixelBuffer) != plan.width || CVPixelBufferGetHeight(pixelBuffer) != plan.height {
            cancelDeferredDelivery()
            consecutiveMismatchedSizeFrames += 1
            if consecutiveMismatchedSizeFrames >= 3 {
                recover("远端采集画面与请求尺寸不一致")
            }
            return
        }

        let minor = plan.includesCursor && status == .complete
            && CaptureFrameMetadata.hasMinorDamage(attachments[.dirtyRects], width: plan.width, height: plan.height)
        acceptPixelBuffer(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                          displayTime: CaptureFrameMetadata.displayTime(attachments[.displayTime]), minorDamage: minor)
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
    private func captureStillFrame(
        for watchedStream: SCStream,
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        plan: CapturePlan, refreshing: Bool
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [weak self, weak watchedStream] in
            let delays: [UInt64] = refreshing ? [35_000_000, 180_000_000] : [120_000_000, 280_000_000]
            for delayNs in delays {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let queue = self?.captureQueue, let watchedStream else { return }
                let stillWaiting = queue.sync {
                    guard let self, self.stream === watchedStream, self.stoppedTimeout == nil else { return false }
                    return refreshing ? self.awaitingRefreshPixel : !self.hasCapturedPixel
                }
                guard stillWaiting else { return }

                let sampleBuffer: CMSampleBuffer
                do {
                    sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(
                        contentFilter: filter, configuration: configuration
                    )
                } catch {
                    if Self.isTerminalCaptureError(error) {
                        queue.async { [weak self, weak watchedStream] in
                            guard let self, let watchedStream, self.stream === watchedStream else { return }
                            self.handleCaptureError(error, stage: "远端静止画面采集失败")
                        }
                        return
                    }
                    continue
                }

                let delivered = queue.sync { () -> Bool in
                    guard let self, !Task.isCancelled, self.stream === watchedStream,
                          self.stoppedTimeout == nil,
                          (refreshing ? self.awaitingRefreshPixel : !self.hasCapturedPixel),
                          let currentPlan = self.activePlan,
                          currentPlan.canReuseCapture(from: plan),
                          CMSampleBufferIsValid(sampleBuffer),
                          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                          CVPixelBufferGetWidth(pixelBuffer) == currentPlan.width,
                          CVPixelBufferGetHeight(pixelBuffer) == currentPlan.height else {
                        return false
                    }
                    let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                        as? [[SCStreamFrameInfo: Any]]
                    self.acceptPixelBuffer(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                           displayTime: CaptureFrameMetadata.displayTime(info?.first?[.displayTime]))
                    return true
                }
                if delivered {
                    return
                }
            }
        }
    }

    private func cancelDeferredDelivery() {
        deliveryTimer?.cancel()
        deliveryTimer = nil
        delivery = CaptureDeliverySchedule()
        polishTicket?.cancel()
        polishTicket = nil
        lastCompletePixelBuffer = nil
        lastCompletePTS = .zero
        lastDisplayTime = nil
    }

    /// 持续运动时只改同一个定时器的截止时间，避免为每个样本排入两项延时任务。
    private func scheduleDelivery() {
        guard let deadline = delivery.deadline else {
            deliveryTimer?.schedule(deadline: .distantFuture)
            lastCompletePixelBuffer = nil
            lastDisplayTime = nil
            return
        }
        if deliveryTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: captureQueue)
            timer.setEventHandler { [weak self] in self?.deliverPendingSample(capacityRestored: false) }
            timer.activate()
            deliveryTimer = timer
        }
        deliveryTimer?.schedule(deadline: deadline, leeway: .milliseconds(1))
    }

    /// 有新像素时将已到期的精修并入实时帧，不在交互帧之前插入旧画面。
    private func submitMotion(_ buffer: CVPixelBuffer, encoder: HardwareVideoEncoder, plan: CapturePlan,
                              at now: DispatchTime) {
        trackSubmittedSample()
        if let step = delivery.take(at: now, canSubmit: true, capacityRestored: false) {
            polishTicket?.cancel()
            polishTicket = CapturePolishTicket(step)
        }
        if let ticket = polishTicket {
            let qps = plan.tier.stillPolishQPs
            encoder.encode(pixelBuffer: buffer, presentationTime: lastCompletePTS, displayTime: lastDisplayTime,
                           polishMaxQP: ticket.step == .firstPolish ? qps.stage1 : qps.stage2,
                           sampledAt: delivery.sampledAt, claimPolish: { ticket.claim() })
        } else {
            encoder.encode(pixelBuffer: buffer, presentationTime: lastCompletePTS, displayTime: lastDisplayTime)
        }
    }

    private func deliverPendingSample(capacityRestored: Bool) {
        guard let buffer = lastCompletePixelBuffer, let plan = activePlan, let encoder,
              stoppedTimeout == nil, !awaitingRefreshPixel else { return }
        let available = canAcceptFrameForEncoding?() != false
        let now = DispatchTime.now()
        guard let step = delivery.take(at: now, canSubmit: available, capacityRestored: capacityRestored) else {
            scheduleDelivery()
            return
        }

        switch step {
        case .motion:
            submitMotion(buffer, encoder: encoder, plan: plan, at: now)
        case .firstPolish, .deepPolish:
            polishTicket?.cancel()
            let ticket = CapturePolishTicket(step)
            polishTicket = ticket
            let first = step == .firstPolish
            let qps = plan.tier.stillPolishQPs
            let pts = CMTimeAdd(lastCompletePTS, CMTime(value: first ? 1 : 3, timescale: 120))
            encoder.encodeStillPolishFrame(pixelBuffer: buffer, presentationTime: pts,
                                          maxQP: first ? qps.stage1 : qps.stage2,
                                          sampledAt: delivery.sampledAt, displayTime: lastDisplayTime,
                                          shouldEncode: { ticket.claim() })
        }
        scheduleDelivery()
    }
}
