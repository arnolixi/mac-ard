import ARDCore
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 针对 ≤ 5 Mbps 带宽深度调优的硬件实时视频编码器（首选 HEVC/H.265，自动回退 H.264）
public final class HardwareVideoEncoder {
    public var onEncodedPacket: ((VideoPacket) -> Void)?

    private let queue = DispatchQueue(label: "com.macard.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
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

    /// 动态配置编码目标分辨率与 5M 限流码率（若分辨率未变则热更新码率，不中断编码流）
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
            let needsRebuild = (self.session == nil)
                || (self.encodedWidth != evenW)
                || (self.encodedHeight != evenH)
                || (self.activeCodec != targetCodec)

            if needsRebuild {
                self.rebuildSession(
                    width: evenW,
                    height: evenH,
                    preferHEVC: preferHEVC,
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

    /// 送入 ScreenCaptureKit 采集的零拷贝 NV12 PixelBuffer
    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        queue.async { [weak self] in
            guard let self, let session = self.session else { return }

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

            if status != noErr {
                // 编码器会话被系统重置时下次重建
                self.forceNextKeyFrame = true
            }
        }
    }

    // MARK: - Private Session Setup

    private func rebuildSession(
        width: Int,
        height: Int,
        preferHEVC: Bool,
        averageBitrate: Int,
        peakBytesPerSec: Int,
        fps: Int
    ) {
        invalidateSessionSync()

        let encoderSpec: CFDictionary = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: kCFBooleanTrue!,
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
        self.encodedWidth = width
        self.encodedHeight = height
        self.forceNextKeyFrame = true

        // 零延迟实时硬件编码核心属性：禁用 B 帧重排、最小化缓冲深度
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)

        if chosenCodec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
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
        // 1 秒滑动窗口硬峰值限流，严守 5 Mbps 带宽不突发拥塞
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
        // 10 秒长 GOP：平时全发轻量增量 P 帧省流，新客户端或切换时按需触发 ForceKeyFrame
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: (self.currentFPS * 10) as CFNumber
        )
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            value: 10.0 as CFNumber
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
