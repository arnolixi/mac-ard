import AppKit
import ARDCore
import Foundation
import SwiftUI

/// 交互式高精度远程桌面画布：
/// - 零拷贝 GPU 硬件渲染 (HardwareVideoSurfaceView)
/// - 精准归一化键鼠事件捕获 + 60Hz 移动微节流省带宽
/// - 监听画布物理像素尺寸变化驱动远程自适应分辨率
/// - 原生支持拖拽 Finder 文件到画面上直接投递
public final class InteractiveRemoteCanvasNSView: NSView {
    public let surfaceView = HardwareVideoSurfaceView()

    public var isControlEnabled: Bool = false
    public var onInputPacket: ((InputPacket) -> Void)?
    public var onViewportPixelsChanged: ((CGSize) -> Void)?
    public var onRemoteLogicalSizeChanged: ((CGSize) -> Void)?
    public var onEscapeReleaseShortcut: (() -> Void)?
    public var onDroppedFileURLs: (([URL]) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastMoveSentTime: TimeInterval = 0
    private var lastReportedPixels: CGSize = .zero

    public override var acceptsFirstResponder: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        surfaceView.frame = bounds
        surfaceView.autoresizingMask = [.width, .height]
        addSubview(surfaceView)

        surfaceView.onRemoteDimensionsChanged = { [weak self] size in
            self?.onRemoteLogicalSizeChanged?(size)
        }

        registerForDraggedTypes([.fileURL])
    }

    public override func layout() {
        super.layout()
        surfaceView.frame = bounds
        reportViewportPixelsIfNeeded()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
        reportViewportPixelsIfNeeded()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportViewportPixelsIfNeeded()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func reportViewportPixelsIfNeeded() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pxW = (bounds.width * scale).rounded()
        let pxH = (bounds.height * scale).rounded()
        guard pxW >= 200, pxH >= 150 else { return }
        let pxSize = CGSize(width: pxW, height: pxH)
        if pxSize != lastReportedPixels {
            lastReportedPixels = pxSize
            onViewportPixelsChanged?(pxSize)
        }
    }

    // MARK: - Mouse Capture

    public override func mouseMoved(with event: NSEvent) {
        guard isControlEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 限制纯移动事件最高 ~75 Hz，丝滑跟手的同时杜绝高回报率电竞鼠标打爆上行小包
        guard now - lastMoveSentTime >= 0.013 else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else { return }
        lastMoveSentTime = now
        onInputPacket?(InputPacket(
            kind: .mouseMove,
            normX: nx,
            normY: ny,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseEvent(event, kind: .leftMouseDown, clamp: false)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .leftMouseUp, clamp: true)
    }

    public override func mouseDragged(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMoveSentTime >= 0.012 else { return }
        lastMoveSentTime = now
        sendMouseEvent(event, kind: .leftMouseDrag, clamp: true)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseEvent(event, kind: .rightMouseDown, clamp: false)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .rightMouseUp, clamp: true)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMoveSentTime >= 0.012 else { return }
        lastMoveSentTime = now
        sendMouseEvent(event, kind: .rightMouseDrag, clamp: true)
    }

    public override func otherMouseDown(with event: NSEvent) {
        sendMouseEvent(event, kind: .otherMouseDown, clamp: false)
    }

    public override func otherMouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .otherMouseUp, clamp: true)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard isControlEnabled else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else { return }

        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
        let dx = Float(event.scrollingDeltaX * multiplier)
        let dy = Float(event.scrollingDeltaY * multiplier)
        guard abs(dx) >= 0.5 || abs(dy) >= 0.5 else { return }

        onInputPacket?(InputPacket(
            kind: .scrollWheel,
            normX: nx,
            normY: ny,
            deltaX: dx,
            deltaY: dy,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    private func sendMouseEvent(_ event: NSEvent, kind: InputEventKind, clamp: Bool) {
        guard isControlEnabled else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: clamp) else { return }
        onInputPacket?(InputPacket(
            kind: kind,
            normX: nx,
            normY: ny,
            clickCount: UInt8(clamping: max(1, event.clickCount)),
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    // MARK: - Keyboard Capture

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 紧急释放控制热键：Ctrl + Option + Cmd + Esc (keyCode 53)
        if flags.contains([.control, .option, .command]) && event.keyCode == 53 {
            onEscapeReleaseShortcut?()
            return
        }

        guard isControlEnabled else { return }

        // 当用户在远控窗口按下 Cmd+V (keyCode 9) 时，先确保本机刚复制的内容立刻推送到远端
        if flags.contains(.command) && event.keyCode == 9 {
            ClipboardSyncEngine.shared.triggerImmediateCheck()
        }

        onInputPacket?(InputPacket(
            kind: .keyDown,
            keyCode: event.keyCode,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    public override func keyUp(with event: NSEvent) {
        guard isControlEnabled else { return }
        onInputPacket?(InputPacket(
            kind: .keyUp,
            keyCode: event.keyCode,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    public override func flagsChanged(with event: NSEvent) {
        guard isControlEnabled else { return }
        onInputPacket?(InputPacket(
            kind: .flagsChanged,
            keyCode: event.keyCode,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isControlEnabled, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        // 将 Cmd+C / Cmd+V / Cmd+A / Cmd+Z / Cmd+W(除关闭窗口外常见编辑快捷键) 透传给远程桌面
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            let passthroughKeys: Set<UInt16> = [0, 6, 7, 8, 9, 13, 15, 17, 31, 35, 45] // A,Z,X,C,V,W,R,T,O,P,N
            if passthroughKeys.contains(event.keyCode) {
                keyDown(with: event)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    self?.keyUp(with: event)
                }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Drag & Drop File Upload

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !urls.isEmpty else {
            return false
        }
        onDroppedFileURLs?(urls)
        return true
    }

    private func cgModifiers(from flags: NSEvent.ModifierFlags) -> UInt64 {
        var cg = CGEventFlags()
        if flags.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if flags.contains(.shift) { cg.insert(.maskShift) }
        if flags.contains(.control) { cg.insert(.maskControl) }
        if flags.contains(.option) { cg.insert(.maskAlternate) }
        if flags.contains(.command) { cg.insert(.maskCommand) }
        return cg.rawValue
    }
}

public struct InteractiveRemoteCanvasRepresentable: NSViewRepresentable {
    public let session: RemotePeerSession
    public let isControlEnabled: Bool
    public let onRemoteLogicalSizeChanged: (CGSize) -> Void
    public let onEscapeReleaseShortcut: () -> Void
    public let onDroppedFiles: ([URL]) -> Void

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> InteractiveRemoteCanvasNSView {
        let view = InteractiveRemoteCanvasNSView()
        context.coordinator.attach(view: view, session: session)
        updateCallbacks(view)
        return view
    }

    public func updateNSView(_ nsView: InteractiveRemoteCanvasNSView, context: Context) {
        context.coordinator.attach(view: nsView, session: session)
        nsView.isControlEnabled = isControlEnabled
        updateCallbacks(nsView)
    }

    public static func dismantleNSView(_ nsView: InteractiveRemoteCanvasNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private func updateCallbacks(_ view: InteractiveRemoteCanvasNSView) {
        view.isControlEnabled = isControlEnabled
        view.onInputPacket = { [weak session] pkt in
            session?.sendInput(pkt)
        }
        view.onViewportPixelsChanged = { [weak session] pxSize in
            session?.updateRemoteViewportPixels(pxSize)
        }
        view.onRemoteLogicalSizeChanged = onRemoteLogicalSizeChanged
        view.onEscapeReleaseShortcut = onEscapeReleaseShortcut
        view.onDroppedFileURLs = onDroppedFiles
    }

    public final class Coordinator {
        private weak var boundSession: RemotePeerSession?
        private var token: UUID?

        func attach(view: InteractiveRemoteCanvasNSView, session: RemotePeerSession) {
            if boundSession === session, token != nil { return }
            detach()
            boundSession = session
            view.surfaceView.onNeedsKeyFrame = { [weak session] in
                session?.requestKeyFrame()
            }
            token = session.videoFeed.addListener { [weak view] packet in
                view?.surfaceView.enqueue(packet)
            }
        }

        func detach() {
            if let token, let boundSession {
                boundSession.videoFeed.removeListener(token)
            }
            token = nil
            boundSession = nil
        }
    }
}
