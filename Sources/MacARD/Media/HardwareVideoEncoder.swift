import ARDCore
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 实时桌面编码。优先尝试请求的 HEVC 配置，不支持时回退到 Main 或 H.264。
public final class HardwareVideoEncoder {
    public var onEncodedPacket: ((VideoPacket) -> Void)?
    var onConfigurationFailure: (() -> Void)?
    var onEncodingFailure: (() -> Void)?

    private let queue = DispatchQueue(label: "com.macard.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
    private var configuredPlan: CapturePlan?
    private var sessionGeneration: UInt64 = 0
    private var forceNextKeyFrame: Bool = true
    private var hasPolishQPOverride = false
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

    public func requestKeyFrame() {
        queue.async { [weak self] in
            self?.forceNextKeyFrame = true
        }
    }

    public func stop() {
        // 保持编码器存活到队列清理完毕，避免在采集队列析构时同步等待 VideoToolbox。
        queue.async {
            self.invalidateSessionSync()
        }
    }

    public func configure(_ plan: CapturePlan) {
        configure(plan, fallbackLevel: 0)
    }

    func configure(_ plan: CapturePlan, fallbackLevel: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            if let old = self.configuredPlan, self.session != nil,
               plan.canReuseCapture(from: old), plan.preferHEVC == old.preferHEVC {
                self.configuredPlan = plan
                if old.tier != plan.tier {
                    self.metricsLock.withLock {
                        let hardware = self.measurements.hardwareAccelerated
                        self.measurements = .init()
                        self.measurements.hardwareAccelerated = hardware
                    }
                    self.applyRateControlProperties(plan.tier)
                }
                return
            }
            self.rebuildSession(plan, fallbackLevel: fallbackLevel)
        }
    }

    /// 常规动态帧编码
    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        let queued = DispatchTime.now()
        queue.async { [weak self] in
            guard let self else { return }
            // 网络在途量看不到硬编内部的排队。只丢尚未送编的过时采样，保留首帧和静止补帧。
            guard self.forceNextKeyFrame || (self.pendingFrames.count < 3 && .now() < queued + .milliseconds(50)) else {
                self.recordSkippedSample()
                return
            }
            self.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime, polishMaxQP: nil)
        }
    }

    /// 静止桌面渐进式超清锐化帧：直接通过硬件 MaxAllowedFrameQP 压低量化步长（取代在 ABR 模式下被硬编忽略的 Quality 属性）
    public func encodeStillPolishFrame(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, maxQP: Int,
                                       sampledAt: DispatchTime? = nil) {
        queue.async { [weak self] in
            self?.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime,
                                polishMaxQP: maxQP, sampledAt: sampledAt)
        }
    }

    // MARK: - Private Session Setup

    private func encodeOnQueue(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, polishMaxQP: Int?,
                               sampledAt: DispatchTime? = nil) {
        guard let session, let plan = configuredPlan,
              CVPixelBufferGetWidth(pixelBuffer) == plan.width,
              CVPixelBufferGetHeight(pixelBuffer) == plan.height else { return }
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
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: clampedMin as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: clampedMax as CFNumber)
            hasPolishQPOverride = true
        } else if isForcedIDR {
            // 控制首张全量 IDR 关键帧体积在 ~150-450KB 内，杜绝满桶 QP=6 产生 3~4MB 巨帧冲爆 UDP 引起数秒黑屏等待
            let idrQP = plan.tier.initialKeyFrameQPRange
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: idrQP.minQP as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: idrQP.maxQP as CFNumber)
            hasPolishQPOverride = true
        } else if hasPolishQPOverride {
            // 恢复当前画质档位的动态帧 QP 上下界
            applyRateControlProperties(plan.tier)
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
                                               completedAt: completedAt, polishStage: stage, sampledAt: sampledAt)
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

    private func rebuildSession(_ plan: CapturePlan, fallbackLevel: Int) {
        invalidateSessionSync()
        metricsLock.withLock { measurements = .init() }
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        var candidates: [(VideoCodecKind, CFString)] = []
        // 仅在有像素但无有效关键帧的重试中跳过已尝试的配置，保留原尺寸与码率。
        if plan.preferHEVC && fallbackLevel < (plan.tier.usesChroma444 ? 2 : 1) {
            if plan.tier.usesChroma444 && fallbackLevel == 0 {
                candidates.append((.hevc, "HEVC_Main444_AutoLevel" as CFString))
            }
            candidates.append((.hevc, kVTProfileLevel_HEVC_Main_AutoLevel))
        }
        candidates.append((.h264, kVTProfileLevel_H264_High_AutoLevel))

        for (codec, profile) in candidates {
            var newSession: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(plan.width), height: Int32(plan.height),
                codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: spec, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &newSession
            )
            guard status == noErr, let candidate = newSession else { continue }

            session = candidate
            setSessionProperties(candidate, plan: plan)
            let profileStatus = VTSessionSetProperty(candidate, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
            applyRateControlProperties(plan.tier)
            guard profileStatus == noErr, VTCompressionSessionPrepareToEncodeFrames(candidate) == noErr else {
                invalidateSessionSync()
                continue
            }
            var hardware: Unmanaged<CFTypeRef>?
            if VTSessionCopyProperty(candidate, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                     allocator: nil, valueOut: &hardware) == noErr {
                let enabled = hardware?.takeRetainedValue() as? Bool
                metricsLock.withLock { measurements.hardwareAccelerated = enabled }
            }
            activeCodec = codec
            configuredPlan = plan
            forceNextKeyFrame = true
            return
        }
        onConfigurationFailure?()
    }

    private func setSessionProperties(_ session: VTCompressionSession, plan: CapturePlan) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Apple Silicon Media Engine 硬编 4K/5K 60fps 余量充裕，始终启用精细 RDO 画质优先模式以最大化文字与暗部清晰度。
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
        // 写入硬件量化上下界：高码率档强制低 MaxAllowedFrameQP，促使编码器主动投入基础带宽提升动态与局部文字锐度
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MinAllowedFrameQP,
            value: tier.motionMinQP as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
            value: tier.motionMaxQP as CFNumber
        )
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
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }
        configuredPlan = nil
        hasPolishQPOverride = false
        pendingFrames.removeAll()
        consecutiveFailures = 0
        lastSubmittedPTS = nil
        sessionGeneration &+= 1
    }

    // MARK: - SampleBuffer Extraction

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, plan: CapturePlan,
                                           submittedAt: DispatchTime, completedAt: DispatchTime,
                                           polishStage: Int?, sampledAt: DispatchTime?) {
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
            encodedWidth: UInt16(clamping: plan.width),
            encodedHeight: UInt16(clamping: plan.height),
            logicalWidth: UInt16(clamping: plan.logicalWidth),
            logicalHeight: UInt16(clamping: plan.logicalHeight),
            timestampUs: tsUs,
            parameterSets: paramSets,
            naluData: naluPayload
        )
        consecutiveFailures = 0
        if configuredPlan == plan {
            metricsLock.withLock {
                measurements.tier = plan.tier
                measurements.sourceWidth = plan.sourcePixelWidth
                measurements.sourceHeight = plan.sourcePixelHeight
                measurements.record(packet, submittedAt: submittedAt, completedAt: completedAt,
                                    polishStage: polishStage, sampledAt: sampledAt)
            }
        }
        onEncodedPacket?(packet)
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
