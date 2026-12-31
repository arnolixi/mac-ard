import ARDCore
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 高保真低延迟硬件视频编码器：
/// - 远控模式默认启用 Apple Media Engine `HEVC Main 4:4:4` 全色度编码（彻底解决 4:2:0 彩色文字边缘发虚）
/// - 显式绑定 sRGB / ITU-R BT.709 色彩空间，还原与原生「屏幕共享」一致的通透对比度与色彩
/// - 支持「动静双态 · 静止画面无损精修帧 (Still-Frame Polish)」：运动停止瞬间补发高精度残差修补帧，5M 带宽也可获得原生级文字锐度
public final class HardwareVideoEncoder {
    public var onEncodedPacket: ((VideoPacket) -> Void)?

    private let queue = DispatchQueue(label: "com.macard.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
    private var activeChroma444: Bool = true
    private var encodedWidth: Int = 0
    private var encodedHeight: Int = 0
    private var logicalWidth: UInt16 = 1920
    private var logicalHeight: UInt16 = 1080
    private var currentAverageBitrate: Int = 0
    private var currentPeakBytesPerSec: Int = 0
    private var currentFPS: Int = 30
    private var forceNextKeyFrame: Bool = true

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

    public func configure(
        width: Int,
        height: Int,
        logicalWidth: Int,
        logicalHeight: Int,
        tier: StreamQualityTier,
        preferHEVC: Bool
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard tier != .idle, width > 0, height > 0 else {
                self.invalidateSessionSync()
                return
            }

            let evenW = max(128, width & ~1)
            let evenH = max(128, height & ~1)
            self.logicalWidth = UInt16(clamping: max(1, logicalWidth))
            self.logicalHeight = UInt16(clamping: max(1, logicalHeight))

            let targetCodec: VideoCodecKind = preferHEVC ? .hevc : .h264
            let want444 = preferHEVC && tier.usesChroma444
            let needsRebuild = (self.session == nil)
                || (self.encodedWidth != evenW)
                || (self.encodedHeight != evenH)
                || (self.activeCodec != targetCodec)
                || (self.activeChroma444 != want444)

            if needsRebuild {
                self.rebuildSession(
                    width: evenW,
                    height: evenH,
                    preferHEVC: preferHEVC,
                    useChroma444: want444,
                    averageBitrate: tier.targetAverageBitrate,
                    peakBytesPerSec: tier.peakBytesPerSecond,
                    fps: tier.maxFPS
                )
            } else if self.currentAverageBitrate != tier.targetAverageBitrate || self.currentFPS != tier.maxFPS {
                self.applyRateControlProperties(
                    averageBitrate: tier.targetAverageBitrate,
                    peakBytesPerSec: tier.peakBytesPerSecond,
                    fps: tier.maxFPS
                )
            }
        }
    }

    /// 常规动态帧编码
    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        queue.async { [weak self] in
            self?.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime, isPolishPass: false)
        }
    }

    /// 静止桌面无损精修帧：当画面刚停止运动 140ms 后调用，临时提升瞬时残差精度抹平运动模糊，随后恢复常规码率上限
    public func encodeStillPolishFrame(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        queue.async { [weak self] in
            self?.encodeOnQueue(pixelBuffer: pixelBuffer, presentationTime: presentationTime, isPolishPass: true)
        }
    }

    // MARK: - Private Session Setup

    private func encodeOnQueue(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, isPolishPass: Bool) {
        guard let session = self.session else { return }

        if isPolishPass {
            // 临时放宽静态残差补偿质量与瞬时上限，让静止下来的文字一步收敛至接近无损清晰度
            let boostAvg = min(28_000_000, max(currentAverageBitrate * 3, 10_000_000))
            let boostPeak = min(4_000_000, max(currentPeakBytesPerSec * 2, 1_200_000))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 0.96 as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: boostAvg as CFNumber)
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_DataRateLimits,
                value: [boostPeak as CFNumber, 1.0 as CFNumber] as CFArray
            )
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
            presentationTimeStamp: presentationTime,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] encodeStatus, _, sampleBuffer in
            guard let self, encodeStatus == noErr, let sampleBuffer else { return }
            self.handleEncodedSampleBuffer(sampleBuffer)
        }

        if isPolishPass {
            // 精修帧送入硬件管线后立即恢复当前档位的严格码率约束
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 0.90 as CFNumber)
            applyRateControlProperties(
                averageBitrate: currentAverageBitrate,
                peakBytesPerSec: currentPeakBytesPerSec,
                fps: currentFPS
            )
        }

        if status != noErr {
            self.forceNextKeyFrame = true
        }
    }

    private func rebuildSession(
        width: Int,
        height: Int,
        preferHEVC: Bool,
        useChroma444: Bool,
        averageBitrate: Int,
        peakBytesPerSec: Int,
        fps: Int
    ) {
        invalidateSessionSync()

        // 注意：故意不开启 EnableLowLatencyRateControl（它会强制粗量化破坏桌面 UI 字体锐度）
        // 仅保留硬件加速 + RealTime + 禁 B 帧，兼顾毫秒级零重排延迟与极致静态清晰度
        let encoderSpec: CFDictionary = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: kCFBooleanTrue!
        ] as CFDictionary

        var newSession: VTCompressionSession?
        var chosenCodec: VideoCodecKind = preferHEVC ? .hevc : .h264

        if preferHEVC {
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: encoderSpec,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &newSession
            )
            if status != noErr || newSession == nil {
                chosenCodec = .h264
                newSession = nil
            }
        }

        if newSession == nil {
            chosenCodec = .h264
            _ = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: encoderSpec,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &newSession
            )
        }

        guard let session = newSession else { return }
        self.session = session
        self.activeCodec = chosenCodec
        self.activeChroma444 = useChroma444 && (chosenCodec == .hevc)
        self.encodedWidth = width
        self.encodedHeight = height
        self.forceNextKeyFrame = true

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 0.90 as CFNumber)

        // 显式写入 sRGB / Rec.709 色彩空间，消除远程桌面偏灰偏暗问题
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCMFormatDescriptionTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)

        if chosenCodec == .hevc {
            if useChroma444 {
                let profile444 = "HEVC_Main444_AutoLevel" as CFString
                let st444 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile444)
                if st444 != noErr {
                    self.activeChroma444 = false
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
                }
            } else {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
            }
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        applyRateControlProperties(averageBitrate: averageBitrate, peakBytesPerSec: peakBytesPerSec, fps: fps)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    private func applyRateControlProperties(averageBitrate: Int, peakBytesPerSec: Int, fps: Int) {
        guard let session else { return }
        self.currentAverageBitrate = averageBitrate
        self.currentPeakBytesPerSec = peakBytesPerSec
        self.currentFPS = max(1, fps)

        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: averageBitrate as CFNumber
        )
        let limits: [CFNumber] = [peakBytesPerSec as CFNumber, 1.0 as CFNumber]
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: limits as CFArray
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: self.currentFPS as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: (self.currentFPS * 12) as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            value: 12.0 as CFNumber
        )
    }

    private func invalidateSessionSync() {
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }
        encodedWidth = 0
        encodedHeight = 0
    }

    // MARK: - SampleBuffer Extraction

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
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
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )

        let naluPayload: Data
        if blockStatus == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength > 0 {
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
        let tsUs: UInt64 = pts.isNumeric ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : 0

        let packet = VideoPacket(
            codec: activeCodec,
            isKeyFrame: isKeyFrame,
            encodedWidth: UInt16(clamping: encodedWidth),
            encodedHeight: UInt16(clamping: encodedHeight),
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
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
