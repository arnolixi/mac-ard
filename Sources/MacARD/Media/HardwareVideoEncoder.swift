import ARDCore
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 实时桌面编码。优先尝试请求的 HEVC 配置，不支持时回退到 Main 或 H.264。
public final class HardwareVideoEncoder {
    public var onEncodedPacket: ((VideoPacket) -> Void)?
    /// 原始显示时刻随样本传递，不能使用精修帧调整过的 PTS 推算输入反馈。
    var onTimedPacket: ((VideoPacket, DispatchTime?) -> Void)?
    var onConfigurationFailure: (() -> Void)?
    var onEncodingFailure: (() -> Void)?

    private let queue = DispatchQueue(label: "com.macard.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
    private var configuredPlan: CapturePlan?
    private var sessionGeneration: UInt64 = 0
    private var forceNextKeyFrame = true
    private var awaitingFirstKeyFrame = true
    private var sampleEpoch: UInt64 = 0
    private var finalSampleTimer: DispatchWorkItem?
    private var policy: VideoEncodingPolicy?
    private struct Sample {
        let buffer: CVPixelBuffer
        let pts: CMTime
        let queuedAt: DispatchTime
        let polishMaxQP: Int?
        let sampledAt: DispatchTime?
        let shouldEncode: @Sendable () -> Bool
        let displayTime: DispatchTime?
        let claimPolish: (@Sendable () -> Bool)?

        var retry: Self {
            Self(buffer: buffer, pts: pts, queuedAt: queuedAt, polishMaxQP: nil,
                 sampledAt: nil, shouldEncode: { true }, displayTime: displayTime, claimPolish: nil)
        }
    }
    private let latest = LatestVideoSample<Sample>()
    private var hasPolishQPOverride = false
    private var lastMaximumQP: Int?
    private var nextSubmission: UInt64 = 0
    private var pendingFrames = Set<UInt64>()
    private var consecutiveFailures = 0
    private var lastSubmittedPTS: CMTime?
    private let metricsLock = NSLock()
    private var measurements = VideoEncodingDiagnostics()

    var encodingDiagnostics: VideoEncodingDiagnostics { metricsLock.withLock { measurements } }

    func recordSkippedSample() {
        metricsLock.withLock { measurements.skippedSamples += 1 }
    }

    public init() {}

    deinit {
        invalidateSessionSync()
    }

    public func requestKeyFrame() { latest.requestKeyFrame() }

    public func stop() {
        latest.reset()
        // 保持编码器存活到队列清理完毕，避免在采集队列析构时同步等待 VideoToolbox。
        queue.async {
            self.invalidateSessionSync()
            self.policy = nil
        }
    }

    public func configure(_ plan: CapturePlan) {
        configure(plan, fallbackLevel: 0)
    }

    func configure(_ plan: CapturePlan, fallbackLevel: Int) {
        let epoch = latest.reset()
        queue.async { [weak self] in
            guard let self else { return }
            self.sampleEpoch = epoch
            if self.configuredPlan == plan, self.session != nil, fallbackLevel == 0,
               self.policy?.reason == nil { return }
            self.metricsLock.withLock {
                self.measurements = .init()
                self.measurements.coalescedSamples = 0
            }
            self.policy = VideoEncodingPolicy(plan: plan, fallbackLevel: fallbackLevel)
            self.startCandidate(plan)
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, displayTime: DispatchTime? = nil,
                       polishMaxQP: Int? = nil, sampledAt: DispatchTime? = nil,
                       claimPolish: (@Sendable () -> Bool)? = nil) {
        enqueue(Sample(buffer: pixelBuffer, pts: presentationTime, queuedAt: .now(),
                       polishMaxQP: polishMaxQP, sampledAt: sampledAt, shouldEncode: { true },
                       displayTime: displayTime, claimPolish: claimPolish))
    }

    public func encodeStillPolishFrame(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, maxQP: Int,
                                       sampledAt: DispatchTime? = nil, displayTime: DispatchTime? = nil,
                                       shouldEncode: @escaping @Sendable () -> Bool = { true }) {
        enqueue(Sample(buffer: pixelBuffer, pts: presentationTime, queuedAt: .now(),
                       polishMaxQP: maxQP, sampledAt: sampledAt, shouldEncode: shouldEncode,
                       displayTime: displayTime, claimPolish: nil))
    }

    private func enqueue(_ sample: Sample) {
        let decision = latest.offer(sample, polish: sample.polishMaxQP != nil && sample.claimPolish == nil)
        if decision.coalesced {
            metricsLock.withLock {
                measurements.coalescedSamples = (measurements.coalescedSamples ?? 0) + 1
                measurements.skippedSamples += 1
            }
        }
        if decision.wake { queue.async { [weak self] in self?.pump() } }
    }

    private func pump(afterCompletion: Bool = false) {
        guard let plan = configuredPlan, let session, let policy else { return }
        let probing = policy.nextProbe.map { DispatchTime.now() >= $0 } == true
        // 首帧验证期间不排入依赖帧。5K 交互时只留两个在途槽，精修必须等动态帧排空。
        let largeFrame = max(plan.width, plan.height) > 3840
        let capacity = awaitingFirstKeyFrame || probing ? 1 : (largeFrame ? 2 : 3)
        guard pendingFrames.count < capacity else { return }
        // 如果尾帧已在等待，持续滚动时先让刚到的采样替换它。编码器空闲、首帧和手动刷新都立即处理。
        if afterCompletion, plan.tier.usesChroma444, capacity > 1,
           pendingFrames.count == capacity - 1, !forceNextKeyFrame,
           latest.waitForNewer(epoch: sampleEpoch) {
            finalSampleTimer?.cancel()
            let timer = DispatchWorkItem { [weak self] in self?.pump() }
            finalSampleTimer = timer
            queue.asyncAfter(deadline: .now() + .milliseconds(17), execute: timer)
            return
        }
        guard let (sample, force) = latest.take(epoch: sampleEpoch, allowPolish: pendingFrames.isEmpty) else { return }
        finalSampleTimer?.cancel()
        finalSampleTimer = nil
        if force { forceNextKeyFrame = true }
        guard sample.shouldEncode(), CVPixelBufferGetWidth(sample.buffer) == plan.width,
              CVPixelBufferGetHeight(sample.buffer) == plan.height else { return }
        if probing, self.policy?.beginProbeIfDue(at: .now()) == true {
            latest.retry(sample.retry, epoch: sampleEpoch)
            startCandidate(plan)
            return
        }
        let pixelBuffer = sample.buffer
        let presentationTime = sample.pts
        let polishMaxQP = forceNextKeyFrame || sample.claimPolish?() == false ? nil : sample.polishMaxQP
        let generation = sessionGeneration
        // 手动刷新复用静止帧时，其合成时间有可能超过下一次采集的时间。
        var pts = presentationTime
        if let lastSubmittedPTS, pts <= lastSubmittedPTS {
            pts = CMTimeAdd(lastSubmittedPTS, CMTime(value: 1, timescale: 1_000_000))
        }

        var frameProps: CFDictionary?
        let isForcedIDR = self.forceNextKeyFrame
        if isForcedIDR {
            self.forceNextKeyFrame = false
            frameProps = [
                kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue!
            ] as CFDictionary
        }

        if let targetQP = polishMaxQP {
            let clampedMax = max(4, min(51, targetQP))
            let clampedMin = min(clampedMax, max(6, plan.tier.motionMinQP))
            setQP(minimum: clampedMin, maximum: clampedMax, session: session)
            hasPolishQPOverride = true
        } else if isForcedIDR {
            let qp = plan.tier.initialKeyFrameQPRange
            setQP(minimum: qp.minQP, maximum: qp.maxQP, session: session)
            hasPolishQPOverride = true
        } else if hasPolishQPOverride {
            // 精修后只恢复量化范围，避免频繁重写整个码控窗口。
            setQP(minimum: plan.tier.motionMinQP, maximum: plan.tier.motionMaxQP, session: session)
            hasPolishQPOverride = false
        }

        var infoFlags = VTEncodeInfoFlags()
        nextSubmission &+= 1
        let submission = nextSubmission
        let submittedAt = DispatchTime.now()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] encodeStatus, flags, sampleBuffer in
            // 取硬编回调到达时刻，排除编码队列后续调度与数据拷贝时间。
            let completedAt = DispatchTime.now()
            // VideoToolbox 可以在重建会话后才交付旧帧，不能用新尺寸给旧帧打包。
            self?.queue.async { [weak self] in
                // 同步失败或丢帧的提交未记入 pending，迟到的回调也不能重复扣减。
                guard let self, self.sessionGeneration == generation,
                      self.pendingFrames.remove(submission) != nil else { return }
                defer { self.pump(afterCompletion: true) }
                if encodeStatus == noErr, flags.contains(.frameDropped) {
                    self.forceNextKeyFrame = true
                    return
                }
                guard encodeStatus == noErr, let sampleBuffer else {
                    self.noteEncodingFailure()
                    return
                }
                let stage = polishMaxQP.map { $0 == plan.tier.stillPolishQPs.stage1 ? 1 : 2 }
                self.handleEncodedSampleBuffer(sampleBuffer, plan: plan, submittedAt: submittedAt,
                                               completedAt: completedAt, polishStage: stage, sample: sample)
            }
        }

        if status != noErr {
            noteEncodingFailure()
        } else if infoFlags.contains(.frameDropped) {
            // 实时编码器可因负载主动丢帧。长时间无产出由采集队列监测，偶发丢帧无需换编码器。
            forceNextKeyFrame = true
        } else {
            lastSubmittedPTS = pts
            pendingFrames.insert(submission)
        }
    }

    private func noteEncodingFailure() {
        forceNextKeyFrame = true
        consecutiveFailures += 1
        if consecutiveFailures == 3 { onEncodingFailure?() }
    }

    private func candidateFailed(_ plan: CapturePlan, message: String) {
        invalidateSessionSync()
        guard policy?.failed(message) == true else {
            onConfigurationFailure?()
            return
        }
        let generation = sessionGeneration
        // 让上一次 VideoToolbox 会话先释放资源。重试期间只持有最新样本，不阻塞采集线程。
        let delay = policy?.profile == .explicit444 ? 80 : 0
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.startCandidate(plan)
        }
    }

    private func startCandidate(_ plan: CapturePlan) {
        invalidateSessionSync()
        guard let policy else { return }
        let profile: CFString
        switch policy.profile {
        case .main444, .explicit444: profile = "HEVC_Main444_AutoLevel" as CFString
        case .main: profile = kVTProfileLevel_HEVC_Main_AutoLevel
        case .h264: profile = kVTProfileLevel_H264_High_AutoLevel
        }
        let codec: VideoCodecKind = policy.profile == .h264 ? .h264 : .hevc
        let explicit = policy.profile == .explicit444
        let hardwareKey = explicit ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
                                   : kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
        let spec = [hardwareKey as String: true] as CFDictionary
        let attributes: CFDictionary? = explicit
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] as CFDictionary : nil
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(plan.width), height: Int32(plan.height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec, imageBufferAttributes: attributes,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let candidate = newSession else {
            candidateFailed(plan, message: "\(policy.profile.name) 创建失败（\(status)）")
            return
        }
        session = candidate
        setSessionProperties(candidate, plan: plan)
        let setting = VTSessionSetProperty(candidate, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        guard setting == noErr else {
            candidateFailed(plan, message: "\(policy.profile.name) 配置未生效（\(setting)）")
            return
        }
        applyRateControlProperties(plan.tier)
        let ready = VTCompressionSessionPrepareToEncodeFrames(candidate)
        guard ready == noErr else {
            candidateFailed(plan, message: "\(policy.profile.name) 准备失败（\(ready)）")
            return
        }
        var hardware: Unmanaged<CFTypeRef>?
        let readStatus = VTSessionCopyProperty(candidate, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                               allocator: nil, valueOut: &hardware)
        let accelerated = readStatus == noErr ? hardware?.takeRetainedValue() as? Bool : nil
        metricsLock.withLock {
            measurements.encoderProfile = policy.profile.name
            measurements.hardwareAccelerated = accelerated
            measurements.chromaRetryCount = policy.retries
            measurements.chromaFallbackReason = policy.reason
            measurements.verifiedChroma = nil
        }
        activeCodec = codec
        configuredPlan = plan
        forceNextKeyFrame = true
        pump()
    }

    /// 调整区间时先放宽再收紧，避免从静止低 QP 切到 IDR 时出现 min > max。
    private func setQP(minimum: Int, maximum: Int, session: VTCompressionSession) {
        let raiseCeiling = lastMaximumQP.map { minimum > $0 } ?? false
        if raiseCeiling {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: maximum as CFNumber)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: minimum as CFNumber)
        if !raiseCeiling {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: maximum as CFNumber)
        }
        lastMaximumQP = maximum
    }

    private func setSessionProperties(_ session: VTCompressionSession, plan: CapturePlan) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // 保持精细文字的量化与色度，降低排队而不以降低画质换取回调速度。
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                             value: kCFBooleanFalse)

        // 显式写入 sRGB / Rec.709 色彩空间，消除远程桌面偏灰偏暗问题
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCMFormatDescriptionTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
    }

    private func applyRateControlProperties(_ tier: StreamQualityTier) {
        guard let session else { return }
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: tier.targetAverageBitrate as CFNumber
        )
        let windowSeconds: Double = tier.is5MCappedTier ? 1.5 : 2.0
        let windowBytes = Int(Double(tier.peakBytesPerSecond) * windowSeconds)
        let limits: [CFNumber] = [windowBytes as CFNumber, windowSeconds as CFNumber]
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: limits as CFArray
        )
        setQP(minimum: tier.motionMinQP, maximum: tier.motionMaxQP, session: session)
        // 按桌面 UI 真实平均变化帧率提示 ABR 分配单帧比特预算（不影响 60fps 实时输入采样），防止 5M 档把码率摊薄成 7KB/帧
        let abrExpectedFPS = tier == .wallPreview ? 5 : (tier.is5MCappedTier ? 24 : 30)
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: abrExpectedFPS as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: (tier.maxFPS * 20) as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            value: 20.0 as CFNumber
        )
    }

    private func invalidateSessionSync() {
        finalSampleTimer?.cancel()
        finalSampleTimer = nil
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }
        configuredPlan = nil
        hasPolishQPOverride = false
        pendingFrames.removeAll()
        awaitingFirstKeyFrame = true
        lastMaximumQP = nil
        consecutiveFailures = 0
        lastSubmittedPTS = nil
        sessionGeneration &+= 1
    }

    // MARK: - SampleBuffer Extraction

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, plan: CapturePlan,
                                           submittedAt: DispatchTime, completedAt: DispatchTime,
                                           polishStage: Int?, sample: Sample) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            noteEncodingFailure()
            return
        }

        let isKeyFrame = Self.isSyncSample(sampleBuffer)
        var paramSets: [Data] = []

        if isKeyFrame, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            paramSets = Self.extractParameterSets(from: formatDesc, codec: activeCodec)
        }

        var totalLength: Int = 0
        var contiguousLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &contiguousLength,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )

        let naluPayload: Data
        if blockStatus == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength > 0, contiguousLength == totalLength {
            naluPayload = Data(bytes: ptr, count: totalLength)
        } else {
            let byteLen = CMBlockBufferGetDataLength(dataBuffer)
            guard byteLen > 0 else {
                noteEncodingFailure()
                return
            }
            var temp = Data(count: byteLen)
            let copyRes = temp.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: byteLen, destination: base)
            }
            guard copyRes == kCMBlockBufferNoErr else {
                noteEncodingFailure()
                return
            }
            naluPayload = temp
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tsUs: UInt64 = pts.isNumeric
            ? UInt64(clamping: CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value)
            : 0

        let packet = VideoPacket(
            codec: activeCodec,
            isKeyFrame: isKeyFrame,
            includesCursor: plan.includesCursor,
            encodedWidth: UInt16(clamping: plan.width),
            encodedHeight: UInt16(clamping: plan.height),
            logicalWidth: UInt16(clamping: plan.logicalWidth),
            logicalHeight: UInt16(clamping: plan.logicalHeight),
            timestampUs: tsUs,
            parameterSets: paramSets,
            naluData: naluPayload
        )
        if isKeyFrame {
            let actual = packet.encodedChroma
            guard policy?.acceptKeyFrame(actual, at: .now()) == true else {
                let detail = actual.map { "实际码流为 " + $0.rawValue } ?? "无法核实色度参数"
                latest.retry(sample.retry, epoch: sampleEpoch)
                candidateFailed(plan, message: detail)
                return
            }
            awaitingFirstKeyFrame = false
            metricsLock.withLock {
                measurements.verifiedChroma = actual?.rawValue
                measurements.chromaFallbackReason = policy?.reason
            }
        } else if awaitingFirstKeyFrame {
            noteEncodingFailure()
            return
        }
        consecutiveFailures = 0
        if configuredPlan == plan {
            metricsLock.withLock {
                measurements.tier = plan.tier
                measurements.sourceWidth = plan.sourcePixelWidth
                measurements.sourceHeight = plan.sourcePixelHeight
                measurements.record(packet, submittedAt: submittedAt, completedAt: completedAt,
                                    polishStage: polishStage, sampledAt: sample.sampledAt, queuedAt: sample.queuedAt)
            }
        }
        if let onTimedPacket { onTimedPacket(packet, sample.displayTime) }
        else { onEncodedPacket?(packet) }
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }

    private static func extractParameterSets(from formatDesc: CMFormatDescription, codec: VideoCodecKind) -> [Data] {
        var result: [Data] = []
        switch codec {
        case .hevc:
            var count: Int = 0
            let headerStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard headerStatus == noErr, count > 0 else { return [] }
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let validPtr = ptr, size > 0 {
                    result.append(Data(bytes: validPtr, count: size))
                }
            }
        case .h264:
            var count: Int = 0
            let headerStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard headerStatus == noErr, count > 0 else { return [] }
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let validPtr = ptr, size > 0 {
                    result.append(Data(bytes: validPtr, count: size))
                }
            }
        }
        return result
    }
}
