import AppKit
import ARDCore
import AVFoundation
import CoreMedia
import Foundation
import SwiftUI

/// 基于 AVSampleBufferDisplayLayer 的零拷贝 GPU 硬件解码渲染器（同时用于多机屏幕墙与全屏 HiDPI 远控窗口）
public final class HardwareVideoSurfaceView: NSView {
    public let videoLayer = AVSampleBufferDisplayLayer()

    /// 当远程画面逻辑尺寸更新时回调（用于远控窗口自适应宽高比）
    public var onRemoteDimensionsChanged: ((CGSize) -> Void)?
    /// 当发生解码缺关键帧时请求上游补发 IDR
    public var onNeedsKeyFrame: (() -> Void)?

    /// 提交成功、参考链失效和渲染器状态变化时在主线程更新输入门控。
    var onStreamStateChanged: ((_ valid: Bool, _ includesCursor: Bool) -> Void)?
    var localCursorFallback = false
    private var hasValidStream = false
    private var cursorInStream = false
    private let progressLock = NSLock()
    private var latestFrameArrival = 0.0
    var lastSubmittedArrival: Double { progressLock.withLock { latestFrameArrival } }

    private func publishStreamStateOnQueue(valid: Bool, includesCursor included: Bool, force: Bool = false) {
        guard force || hasValidStream != valid || cursorInStream != included else { return }
        hasValidStream = valid
        cursorInStream = included
        DispatchQueue.main.async { [weak self] in self?.onStreamStateChanged?(valid, included) }
    }

    /// 影像在检查与执行之间若已有进展，不得使新参考链失效。
    func recoverIfStalled(at lastArrival: Double) {
        decodeQueue.async { [weak self] in
            guard let self, self.lastSubmittedArrival <= lastArrival else { return }
            self.requestKeyFrameOnQueue()
        }
    }

    private var rendererStatusObserver: NSKeyValueObservation?
    // 解码状态只在 decodeQueue 上读写。没有格式描述时，丢弃依赖旧参考帧的 P 帧。
    private let decodeQueue = DispatchQueue(label: "com.macard.video.decoder", qos: .userInteractive)
    private var formatDescription: CMVideoFormatDescription?
    private var activeCodec: VideoCodecKind?
    private var activeEncodedWidth: UInt16 = 0
    private var activeEncodedHeight: UInt16 = 0
    private var activeLogicalSize: CGSize = .zero
    private var pendingKeyFrameRequest: DispatchWorkItem?
    private var nextKeyFrameRequest = DispatchTime.now()
    private var diagnosticsGeneration: UInt64 = 0
    private var submittedFrames = 0
    private var submissionNs: UInt64 = 0
    private var chroma: String?

    // 布局和键鼠坐标只使用主线程上的尺寸快照。
    private var remoteEncodedSize = CGSize(width: 1, height: 1)
    private(set) public var remoteLogicalSize: CGSize = .zero
    public var scalingMode: CanvasScalingMode = .aspectFit {
        didSet {
            guard oldValue != scalingMode else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.videoGravity = (scalingMode == .fillScreen) ? .resize : .resizeAspect
            CATransaction.commit()
        }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayer()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    private func setupLayer() {
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1.0).cgColor

        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.clear.cgColor
        videoLayer.anchorPoint = CGPoint(x: 0, y: 0)
        videoLayer.magnificationFilter = .trilinear
        videoLayer.minificationFilter = .trilinear
        layer?.addSublayer(videoLayer)
        syncRetinaBackingScale()

        // 解码失败可能发生在最后一帧入队之后，静止桌面未必再有下一帧。
        rendererStatusObserver = videoLayer.sampleBufferRenderer.observe(\.status, options: .new) { [weak self] _, _ in
            self?.decodeQueue.async { [weak self] in
                guard let self else { return }
                if self.videoLayer.sampleBufferRenderer.status == .failed {
                    self.requestKeyFrameOnQueue()
                } else if self.hasValidStream {
                    self.publishStreamStateOnQueue(valid: true, includesCursor: self.cursorInStream, force: true)
                }
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncRetinaBackingScale()
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.bounds = bounds
        videoLayer.position = .zero
        syncRetinaBackingScale()
        CATransaction.commit()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncRetinaBackingScale()
    }

    private func syncRetinaBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if layer?.contentsScale != scale {
            layer?.contentsScale = scale
        }
        if videoLayer.contentsScale != scale {
            videoLayer.contentsScale = scale
        }
    }

    /// 计算当前缩放模式下远程桌面画面在 NSView 内的精确显示区域（fillScreen 下全屏无黑边铺满且坐标 100% 自动对齐）
    public func activeVideoContentRect() -> CGRect {
        let viewBounds = bounds
        guard viewBounds.width > 1, viewBounds.height > 1 else { return viewBounds }
        if scalingMode == .fillScreen {
            return viewBounds
        }
        let refSize = remoteLogicalSize.width > 0 && remoteLogicalSize.height > 0
            ? remoteLogicalSize
            : remoteEncodedSize

        guard refSize.width > 0, refSize.height > 0 else { return viewBounds }

        let viewAspect = viewBounds.width / viewBounds.height
        let videoAspect = refSize.width / refSize.height

        if abs(viewAspect - videoAspect) < 0.002 {
            return viewBounds
        } else if viewAspect > videoAspect {
            // 左右留黑边
            let drawH = viewBounds.height
            let drawW = drawH * videoAspect
            let originX = (viewBounds.width - drawW) * 0.5
            return CGRect(x: originX, y: 0, width: drawW, height: drawH)
        } else {
            // 上下留黑边
            let drawW = viewBounds.width
            let drawH = drawW / videoAspect
            let originY = (viewBounds.height - drawH) * 0.5
            return CGRect(x: 0, y: originY, width: drawW, height: drawH)
        }
    }

    /// 将 NSView 内部的本地点转换为远程桌面左上角原点的归一化坐标 (0.0~1.0)
    public func normalizedRemotePoint(from viewPoint: CGPoint, clampToEdge: Bool = false) -> (Float, Float)? {
        let rect = activeVideoContentRect()
        guard rect.width > 1, rect.height > 1 else { return nil }

        if !clampToEdge && !rect.contains(viewPoint) {
            return nil
        }

        let rawX = (viewPoint.x - rect.minX) / rect.width
        // NSView 默认左下角为 (0,0)，而 macOS CGDisplay / CGEvent 桌面坐标左上角为 (0,0)，在此翻转 Y 轴
        let rawY = 1.0 - ((viewPoint.y - rect.minY) / rect.height)

        let clampedX = Float(min(1.0, max(0.0, rawX)))
        let clampedY = Float(min(1.0, max(0.0, rawY)))
        return (clampedX, clampedY)
    }

    public func resetDecoder() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.pendingKeyFrameRequest?.cancel()
            self.pendingKeyFrameRequest = nil
            self.formatDescription = nil
            self.activeCodec = nil
            self.publishStreamStateOnQueue(valid: false, includesCursor: false)
            self.progressLock.withLock { self.latestFrameArrival = 0 }
            self.resetDiagnosticsOnQueue()
            self.videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    /// 窗口挂接可能早于订阅升级，先等 streamConfig 触发的关键帧，超时再补请求。
    func awaitInitialKeyFrame() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.nextKeyFrameRequest = .now() + .milliseconds(500)
            self.requestKeyFrameOnQueue()
        }
    }

    private func requestKeyFrameOnQueue() {
        publishStreamStateOnQueue(valid: false, includesCursor: false)
        formatDescription = nil
        guard pendingKeyFrameRequest == nil else { return }
        let request = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingKeyFrameRequest = nil
            self.nextKeyFrameRequest = .now() + .milliseconds(500)
            DispatchQueue.main.async { [weak self] in self?.onNeedsKeyFrame?() }
        }
        pendingKeyFrameRequest = request
        decodeQueue.asyncAfter(deadline: nextKeyFrameRequest, execute: request)
    }

    /// 送入网络收到的二进制 HEVC/H.264 视频帧，由 GPU 直接零拷贝硬解上屏
    public func enqueue(_ packet: VideoPacket, measureSubmission: Bool = false,
                        onSubmitted: ((UInt64, DispatchTime) -> Void)? = nil) {
        let start = measureSubmission ? DispatchTime.now().uptimeNanoseconds : nil
        decodeQueue.async { [weak self] in
            self?.decodePacketOnQueue(packet, start: start, onSubmitted: onSubmitted)
        }
    }

    private func decodePacketOnQueue(_ packet: VideoPacket, start: UInt64?,
                                     onSubmitted: ((UInt64, DispatchTime) -> Void)?) {
        let resolutionChanged = (packet.encodedWidth != activeEncodedWidth)
            || (packet.encodedHeight != activeEncodedHeight)
            || (packet.codec != activeCodec)

        let renderer = videoLayer.sampleBufferRenderer
        let formatDesc: CMVideoFormatDescription
        if packet.isKeyFrame {
            guard let desc = Self.buildFormatDescription(codec: packet.codec, parameterSets: packet.parameterSets) else {
                requestKeyFrameOnQueue()
                return
            }
            formatDesc = desc
        } else {
            guard !resolutionChanged, let desc = formatDescription,
                  renderer.status != .failed, renderer.isReadyForMoreMediaData else {
                // 丢掉一帧后不能继续送依赖它的后续帧，合并请求直到下一帧 IDR。
                requestKeyFrameOnQueue()
                return
            }
            formatDesc = desc
        }

        guard let sampleBuffer = Self.createSampleBuffer(
            naluData: packet.naluData,
            formatDescription: formatDesc,
            timestampUs: packet.timestampUs,
            isKeyFrame: packet.isKeyFrame
        ) else {
            requestKeyFrameOnQueue()
            return
        }

        if packet.isKeyFrame {
            // 4:2:0 恢复到 4:4:4 时编码尺寸和 codec 可能完全相同，仍要切断旧参考链。
            let incoming = VideoRenderDiagnostics.chroma(codec: packet.codec, description: formatDesc,
                                                         parameterSets: packet.parameterSets)
            let chromaChanged = chroma != nil && incoming != nil && chroma != incoming
            if renderer.status == .failed || !renderer.isReadyForMoreMediaData || chromaChanged ||
                (activeCodec != nil && (resolutionChanged || formatDescription == nil)) {
                renderer.flush()
                resetDiagnosticsOnQueue()
            }
            pendingKeyFrameRequest?.cancel()
            pendingKeyFrameRequest = nil
            formatDescription = formatDesc
            chroma = incoming
            activeCodec = packet.codec
            activeEncodedWidth = packet.encodedWidth
            activeEncodedHeight = packet.encodedHeight
        }
        renderer.enqueue(sampleBuffer)
        let submittedAt = DispatchTime.now()
        guard renderer.status != .failed else { requestKeyFrameOnQueue(); return }
        if let start {
            submissionNs &+= submittedAt.uptimeNanoseconds - start
            submittedFrames += 1
            // 用进入解码队列的时间判断进度，积压的旧帧不算鼠标移动后的新响应。
            progressLock.withLock { latestFrameArrival = Double(start) / 1e9 }
            onSubmitted?(packet.timestampUs, submittedAt)
        }

        let logical = CGSize(width: CGFloat(packet.logicalWidth), height: CGFloat(packet.logicalHeight))
        if resolutionChanged || logical != activeLogicalSize {
            activeLogicalSize = logical
            let encoded = CGSize(width: CGFloat(max(1, packet.encodedWidth)), height: CGFloat(max(1, packet.encodedHeight)))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.remoteEncodedSize = encoded
                guard logical.width > 0, logical.height > 0, logical != self.remoteLogicalSize else { return }
                self.remoteLogicalSize = logical
                self.onRemoteDimensionsChanged?(logical)
            }
        }
        if packet.isKeyFrame && start != nil {
            publishStreamStateOnQueue(valid: true, includesCursor: packet.includesCursor, force: true)
        }
    }

    private func resetDiagnosticsOnQueue() {
        diagnosticsGeneration &+= 1
        submittedFrames = 0
        submissionNs = 0
        chroma = nil
    }

    /// AVFoundation 异步解码，enqueue 返回只代表提交完成。系统计数器单独读取。
    @MainActor
    func renderSnapshot() async -> VideoRenderDiagnostics.Snapshot {
        let metrics: VideoRenderDiagnostics.RendererCounters?
        if #available(macOS 14.4, *), let data = await videoLayer.sampleBufferRenderer.videoPerformanceMetrics {
            metrics = .init(total: data.totalNumberOfFrames, dropped: data.numberOfDroppedFrames,
                            delay: data.totalAccumulatedFrameDelay)
        } else {
            metrics = nil
        }
        let pixels = convertToBacking(activeVideoContentRect()).size
        let fallback = localCursorFallback
        return await withCheckedContinuation { continuation in
            decodeQueue.async {
                continuation.resume(returning: .init(timestamp: .now(), generation: self.diagnosticsGeneration,
                    submitted: self.submittedFrames, submissionNs: self.submissionNs, chroma: self.chroma,
                    viewportPixels: pixels, renderer: metrics, includesCursor: self.cursorInStream,
                    localCursorFallback: fallback))
            }
        }
    }

    // MARK: - CoreMedia Builders

    private static func buildFormatDescription(codec: VideoCodecKind, parameterSets: [Data]) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty, parameterSets.allSatisfy({ !$0.isEmpty }) else { return nil }
        return withPinnedPointers(of: parameterSets) { pointers, sizes in
            var desc: CMFormatDescription?
            let status: OSStatus
            switch codec {
            case .hevc:
                guard pointers.count >= 3 else { return nil }
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            case .h264:
                guard pointers.count >= 2 else { return nil }
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
            return status == noErr ? desc : nil
        }
    }

    private static func withPinnedPointers<R>(
        of buffers: [Data],
        body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        func recurse(index: Int, ptrs: [UnsafePointer<UInt8>], sizes: [Int]) -> R {
            if index == buffers.count {
                return body(ptrs, sizes)
            }
            return buffers[index].withUnsafeBytes { rawBuf in
                let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress!
                var nextPtrs = ptrs
                var nextSizes = sizes
                nextPtrs.append(ptr)
                nextSizes.append(buffers[index].count)
                return recurse(index: index + 1, ptrs: nextPtrs, sizes: nextSizes)
            }
        }
        return recurse(index: 0, ptrs: [], sizes: [])
    }

    private static func createSampleBuffer(
        naluData: Data,
        formatDescription: CMVideoFormatDescription,
        timestampUs: UInt64,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        let len = naluData.count
        guard len > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let replaceStatus = naluData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: len
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(timestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = len
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        // 指示 AVSampleBufferDisplayLayer 零排队缓冲立即硬解渲染上屏
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isKeyFrame {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }
        return sb
    }
}

/// 用于屏幕墙小卡片预览的轻量 SwiftUI 包装器
public struct PassiveVideoPreviewRepresentable: NSViewRepresentable {
    public let streamFeed: VideoFrameBroadcaster

    public init(streamFeed: VideoFrameBroadcaster) {
        self.streamFeed = streamFeed
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> HardwareVideoSurfaceView {
        let view = HardwareVideoSurfaceView()
        context.coordinator.bind(view: view, to: streamFeed)
        return view
    }

    public func updateNSView(_ nsView: HardwareVideoSurfaceView, context: Context) {
        context.coordinator.bind(view: nsView, to: streamFeed)
    }

    public static func dismantleNSView(_ nsView: HardwareVideoSurfaceView, coordinator: Coordinator) {
        coordinator.unbind()
    }

    public final class Coordinator {
        private weak var currentFeed: VideoFrameBroadcaster?
        private weak var surface: HardwareVideoSurfaceView?
        private var token: UUID?

        func bind(view: HardwareVideoSurfaceView, to feed: VideoFrameBroadcaster) {
            if currentFeed === feed, token != nil { return }
            unbind()
            currentFeed = feed
            surface = view
            view.onNeedsKeyFrame = { [weak feed] in
                feed?.onNeedsKeyFrame?()
            }
            token = feed.addListener(onSkippedOrMissingCache: { [weak view] in
                view?.awaitInitialKeyFrame()
            }) { [weak view] packet in
                view?.enqueue(packet)
            }
        }

        func unbind() {
            if let token, let currentFeed {
                currentFeed.removeListener(token)
            }
            surface?.onNeedsKeyFrame = nil
            surface?.resetDecoder()
            surface = nil
            token = nil
            currentFeed = nil
        }
    }
}
