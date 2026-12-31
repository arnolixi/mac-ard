import AppKit
import ARDCore
import Carbon
import Foundation
import SwiftUI

/// 交互式高精度远程桌面画布：
/// - 零拷贝 GPU 硬件渲染 (支持等比适应与全屏零空地铺满模式)
/// - 基于 Carbon PushSymbolicHotKeyMode 自动在远控窗口聚焦时挂起本地系统热键拦截，让 Control + 方向键 100% 透传切换远程桌面
/// - 全屏顶部边缘鼠标移动感应，驱动自动隐藏悬浮工具栏
public final class InteractiveRemoteCanvasNSView: NSView {
    public let surfaceView = HardwareVideoSurfaceView()

    public var isControlEnabled: Bool = false {
        didSet { updateSymbolicHotKeyPassthrough() }
    }
    public var isLocalLoopback: Bool = false {
        didSet { updateSymbolicHotKeyPassthrough() }
    }
    public var scalingMode: CanvasScalingMode = .aspectFit {
        didSet { surfaceView.scalingMode = scalingMode }
    }

    public var onInputPacket: ((InputPacket) -> Void)?
    public var onViewportPixelsChanged: ((CGSize) -> Void)?
    public var onRemoteLogicalSizeChanged: ((CGSize) -> Void)?
    public var onEscapeReleaseShortcut: (() -> Void)?
    public var onDroppedFileURLs: (([URL]) -> Void)?
    public var onTopEdgeHoverChanged: ((Bool) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastMoveSentTime: TimeInterval = 0
    private var lastReportedPixels: CGSize = .zero
    private var isNearTopEdge = false
    private var symbolicHotKeyToken: UnsafeMutableRawPointer?
    private var windowObservers: [NSObjectProtocol] = []

    public override var acceptsFirstResponder: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        releaseSymbolicHotKeyPassthrough()
        removeWindowObservers()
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

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            releaseSymbolicHotKeyPassthrough()
            removeWindowObservers()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        if let win = window {
            win.acceptsMouseMovedEvents = true
            win.makeFirstResponder(self)
            installWindowObservers(for: win)
        }
        reportViewportPixelsIfNeeded()
        updateSymbolicHotKeyPassthrough()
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
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Carbon Symbolic HotKey Passthrough (Control + Arrow Keys)

    private func installWindowObservers(for win: NSWindow) {
        let nc = NotificationCenter.default
        windowObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: win, queue: .main) { [weak self] _ in
            self?.updateSymbolicHotKeyPassthrough()
        })
        windowObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak self] _ in
            self?.releaseSymbolicHotKeyPassthrough()
        })
        windowObservers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateSymbolicHotKeyPassthrough()
        })
        windowObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.releaseSymbolicHotKeyPassthrough()
        })
    }

    private func removeWindowObservers() {
        let nc = NotificationCenter.default
        for obs in windowObservers {
            nc.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    private func updateSymbolicHotKeyPassthrough() {
        let shouldCaptureSystemHotKeys = isControlEnabled
            && !isLocalLoopback
            && (window?.isKeyWindow == true)
            && NSApp.isActive

        if shouldCaptureSystemHotKeys {
            if symbolicHotKeyToken == nil {
                symbolicHotKeyToken = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))
            }
        } else {
            releaseSymbolicHotKeyPassthrough()
        }
    }

    private func releaseSymbolicHotKeyPassthrough() {
        if let token = symbolicHotKeyToken {
            PopSymbolicHotKeyMode(token)
            symbolicHotKeyToken = nil
        }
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

    // MARK: - Mouse Capture & Fullscreen Top-Edge HUD Detection

    public override func mouseMoved(with event: NSEvent) {
        let pt = surfaceView.convert(event.locationInWindow, from: nil)

        // 全屏顶部自动隐藏悬浮控制条检测（NSView 左下角为 0,0，顶部为 bounds.height）
        let distanceFromTop = bounds.height - pt.y
        if !isNearTopEdge && distanceFromTop >= -4 && distanceFromTop <= 8 {
            isNearTopEdge = true
            onTopEdgeHoverChanged?(true)
        } else if isNearTopEdge && distanceFromTop > 68 {
            isNearTopEdge = false
            onTopEdgeHoverChanged?(false)
        }

        guard isControlEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMoveSentTime >= 0.012 else { return }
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
        updateSymbolicHotKeyPassthrough()
        sendMouseEvent(event, kind: .leftMouseDown, clamp: false)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .leftMouseUp, clamp: true)
    }

    public override func mouseDragged(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMoveSentTime >= 0.010 else { return }
        lastMoveSentTime = now
        sendMouseEvent(event, kind: .leftMouseDrag, clamp: true)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        updateSymbolicHotKeyPassthrough()
        sendMouseEvent(event, kind: .rightMouseDown, clamp: false)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .rightMouseUp, clamp: true)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMoveSentTime >= 0.010 else { return }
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

        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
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

    // MARK: - Keyboard Capture (Full System Shortcut Forwarding)

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 紧急释放控制热键：Ctrl + Option + Cmd + Esc (keyCode 53)
        if flags.contains([.control, .option, .command]) && event.keyCode == 53 {
            releaseSymbolicHotKeyPassthrough()
            onEscapeReleaseShortcut?()
            return
        }

        guard isControlEnabled else { return }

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
        let cleanFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // 优先保留本地紧急释放热键 Ctrl + Option + Cmd + Esc
        if cleanFlags.contains([.control, .option, .command]) && event.keyCode == 53 {
            releaseSymbolicHotKeyPassthrough()
            onEscapeReleaseShortcut?()
            return true
        }

        // 保留本地退出 MacARD (Cmd+Q, keyCode 12) 与本地窗口全屏切换 (Ctrl+Cmd+F, keyCode 3)
        if cleanFlags == .command && event.keyCode == 12 {
            return super.performKeyEquivalent(with: event)
        }
        if cleanFlags == [.control, .command] && event.keyCode == 3 {
            return super.performKeyEquivalent(with: event)
        }

        guard isControlEnabled, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }

        // 透传所有带 Control / Option / Command 的组合键（包括 Control + 左右上下方向键切换远程桌面空间！）
        if !cleanFlags.intersection([.control, .option, .command]).isEmpty {
            if cleanFlags.contains(.command) && event.keyCode == 9 {
                ClipboardSyncEngine.shared.triggerImmediateCheck()
            }
            let mods = cgModifiers(from: event.modifierFlags)
            onInputPacket?(InputPacket(kind: .keyDown, keyCode: event.keyCode, modifiers: mods))
            // 对于被 performKeyEquivalent 拦截的系统等效键，确保若 AppKit 未配对派发 keyUp 时在 35ms 后安全释放按键防粘连
            let code = event.keyCode
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                self?.onInputPacket?(InputPacket(kind: .keyUp, keyCode: code, modifiers: mods))
            }
            return true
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
        // 关键：保留方向键与功能键的底层硬件位，使被控端 macOS Dock 能准确识别 Control+方向键切换桌面
        if flags.contains(.numericPad) { cg.insert(.maskNumericPad) }
        if flags.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg.rawValue
    }
}

public struct InteractiveRemoteCanvasRepresentable: NSViewRepresentable {
    public let session: RemotePeerSession
    public let isControlEnabled: Bool
    public let scalingMode: CanvasScalingMode
    public let onRemoteLogicalSizeChanged: (CGSize) -> Void
    public let onEscapeReleaseShortcut: () -> Void
    public let onDroppedFiles: ([URL]) -> Void
    public let onTopEdgeHoverChanged: (Bool) -> Void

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
        updateCallbacks(nsView)
    }

    public static func dismantleNSView(_ nsView: InteractiveRemoteCanvasNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private func updateCallbacks(_ view: InteractiveRemoteCanvasNSView) {
        view.isLocalLoopback = session.isLocalMachine
        view.isControlEnabled = isControlEnabled
        view.scalingMode = scalingMode
        view.onInputPacket = { [weak session] pkt in
            session?.sendInput(pkt)
        }
        view.onViewportPixelsChanged = { [weak session] pxSize in
            session?.updateRemoteViewportPixels(pxSize)
        }
        view.onRemoteLogicalSizeChanged = onRemoteLogicalSizeChanged
        view.onEscapeReleaseShortcut = onEscapeReleaseShortcut
        view.onDroppedFileURLs = onDroppedFiles
        view.onTopEdgeHoverChanged = onTopEdgeHoverChanged
    }

    public final class Coordinator {
        private weak var boundSession: RemotePeerSession?
        private var token: UUID?

        func attach(view: InteractiveRemoteCanvasNSView, session: RemotePeerSession) {
            if boundSession === session, token != nil { return }
            detach()
            boundSession = session
            view.surfaceView.onNeedsKeyFrame = { [weak self] in
                self?.boundSession?.requestKeyFrame()
            }
            // 若缓存已是正式高清关键帧则立即回放实现 0ms 秒开；若无缓存或仍为屏幕墙缩略图则等待升档关键帧并在 500ms 后兜底补求。
            token = session.videoFeed.addListener(
                replayCachedKeyFrame: true,
                skipWallPreviewCache: true,
                onSkippedOrMissingCache: { [weak view] in
                    view?.surfaceView.awaitInitialKeyFrame()
                }
            ) { [weak view] packet in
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
