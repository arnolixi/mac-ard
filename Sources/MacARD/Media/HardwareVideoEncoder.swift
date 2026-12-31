import ARDCore
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 实时桌面编码。优先尝试请求的 HEVC 配置，不支持时回退到 Main 或 H.264。
public final class HardwareVideoEncoder {
    public var onEncodedPacket: ((VideoPacket) -> Void)?

    private let queue = DispatchQueue(label: "com.macard.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
    private var configuredPlan: CapturePlan?
    private var sessionGeneration: UInt64 = 0
    private var forceNextKeyFrame: Bool = true
    private var hasCustomQuality = false
    private var pendingFrames = 0
    private var lastSubmittedPTS: CMTime?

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
        queue.async { [weak self] in
            self?.invalidateSessionSync()
        }
    }

    public func configure(_ plan: CapturePlan) {
        queue.async { [weak self] in
            guard let self else { return }
            if let old = self.configuredPlan, self.session != nil,
               plan.canReuseCapture(from: old), plan.preferHEVC == old.preferHEVC {
                self.configuredPlan = plan
                if old.tier != plan.tier {
                    self.applyRateControlProperties(plan.tier)
                }
                return
            }
            self.rebuildSession(plan)
        }
    }

    /// 常规动态帧编码
    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        let queued = DispatchTime.now()
        queue.async { [weak self] in
            guard let self else { return }
            // 网络在途量看不到硬编内部的排队。只丢尚未送编的过时采样，保留首帧和静止补帧。
            guard self.forceNextKeyFrame || (self.pendingFrames < 3 && .now() < queued + .milliseconds(50)) else { return }
            self.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime, polishQuality: nil)
        }
    }

    /// 静止桌面渐进式超清锐化帧（Stage 1 = 0.85 快速消除运动毛刺；Stage 2 = 0.95 深度锐化静态文字边缘）
    public func encodeStillPolishFrame(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, quality: Float = 0.86) {
        queue.async { [weak self] in
            self?.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime, polishQuality: quality)
        }
    }

    // MARK: - Private Session Setup

    private func encodeOnQueue(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, polishQuality: Float?) {
        guard let session, let plan = configuredPlan,
              CVPixelBufferGetWidth(pixelBuffer) == plan.width,
              CVPixelBufferGetHeight(pixelBuffer) == plan.height else { return }
        let generation = sessionGeneration
        // 手动刷新复用静止帧时，其合成时间有可能超过下一次采集的时间。
        var pts = presentationTime
        if let lastSubmittedPTS, pts <= lastSubmittedPTS {
            pts = CMTimeAdd(lastSubmittedPTS, CMTime(value: 1, timescale: 1_000_000))
        }

        if let q = polishQuality {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)
            hasCustomQuality = true
        } else if hasCustomQuality {
            // VTSession.h: 传入 NULL (nil) 恢复默认行为，解除静止精修设定的固定 QP 约束。
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: nil)
            applyRateControlProperties(plan.tier)
            hasCustomQuality = false
        }

        var frameProps: CFDictionary?
        if self.forceNextKeyFrame {
            self.forceNextKeyFrame = false
            frameProps = [
                kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue!
            ] as CFDictionary
        }

        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] encodeStatus, flags, sampleBuffer in
            // VideoToolbox 可以在重建会话后才交付旧帧，不能用新尺寸给旧帧打包。
            self?.queue.async { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.pendingFrames = max(0, self.pendingFrames - 1)
                guard encodeStatus == noErr, !flags.contains(.frameDropped), let sampleBuffer else {
                    self.forceNextKeyFrame = true
                    return
                }
                self.handleEncodedSampleBuffer(sampleBuffer, plan: plan)
            }
        }

        if status == noErr {
            lastSubmittedPTS = pts
            pendingFrames += 1
        }
        if status != noErr || infoFlags.contains(.frameDropped) { forceNextKeyFrame = true }
    }

    private func rebuildSession(_ plan: CapturePlan) {
        invalidateSessionSync()
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        var candidates: [(VideoCodecKind, CFString)] = []
        if plan.preferHEVC {
            if plan.tier.usesChroma444 {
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
            activeCodec = codec
            configuredPlan = plan
            forceNextKeyFrame = true
            return
        }
    }

    private func setSessionProperties(_ session: VTCompressionSession, plan: CapturePlan) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // 高码率 4K/5K 实时桌面优先避免积压，保留全尺寸和色度请求。
        let highResolution = plan.tier.usesChroma444 && max(plan.width, plan.height) >= 3840
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                             value: highResolution ? kCFBooleanTrue : kCFBooleanFalse)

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
        // 采用 1.5 秒弹性平滑窗口：允许桌面整屏切换那几帧平滑借用余量，避免单帧被压爆到 QP 51 马赛克
        let windowSeconds: Double = 1.5
        let windowBytes = Int(Double(tier.peakBytesPerSecond) * windowSeconds)
        let limits: [CFNumber] = [windowBytes as CFNumber, windowSeconds as CFNumber]
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: limits as CFArray
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: tier.maxFPS as CFNumber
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
        hasCustomQuality = false
        pendingFrames = 0
        lastSubmittedPTS = nil
        sessionGeneration &+= 1
    }

    // MARK: - SampleBuffer Extraction

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, plan: CapturePlan) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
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
            guard byteLen > 0 else { return }
            var temp = Data(count: byteLen)
            let copyRes = temp.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: byteLen, destination: base)
            }
            guard copyRes == kCMBlockBufferNoErr else { return }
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
