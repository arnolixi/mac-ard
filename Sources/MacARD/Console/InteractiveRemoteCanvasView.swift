import AppKit
import ApplicationServices
import ARDCore
import Carbon
import Foundation
import SwiftUI

/// 交互式高精度远程桌面画布：
/// - 零拷贝 GPU 硬件渲染 (支持等比适应与全屏零空地铺满模式)
/// - 聚焦态会话级 CGEventTap + Carbon PushSymbolicHotKeyMode 双层热键接管：
///   在 WindowServer / Dock / 本地菜单栏之前截获 ⌘Tab、⌘`、⌃方向键、⌘Space、⌘W/M/H 等跨窗口与切桌面快捷键并 100% 透传至远程桌面
/// - 自动维护 firstResponder 焦点与窗口失焦时的远端修饰键防粘连归零
public final class InteractiveRemoteCanvasNSView: NSView {
    public let surfaceView = HardwareVideoSurfaceView()

    public var isControlEnabled: Bool = false {
        didSet {
            guard oldValue != isControlEnabled else { return }
            if isControlEnabled {
                restoreFirstResponderIfNeeded()
            }
            updateSystemShortcutInterception()
        }
    }
    public var scalingMode: CanvasScalingMode = .aspectFit {
        didSet { surfaceView.scalingMode = scalingMode }
    }

    public var onInputPacket: ((InputPacket) -> Void)?
    public var onViewportPixelsChanged: ((CGSize) -> Void)?
    public var onRemoteLogicalSizeChanged: ((CGSize) -> Void)?
    public var onEscapeReleaseShortcut: (() -> Void)?
    public var onDroppedFileURLs: (([URL]) -> Void)?

    private var trackingArea: NSTrackingArea?
    private let minMouseInterval: TimeInterval = 0.006 // ~165Hz 采样上限，兼顾 ProMotion 120Hz 丝滑跟手与带宽控制
    private var lastMoveSentTime: TimeInterval = 0
    private var pendingTrailingMousePacket: InputPacket?
    private var trailingMouseWorkItem: DispatchWorkItem?
    private var lastReportedPixels: CGSize = .zero
    private var symbolicHotKeyToken: UnsafeMutableRawPointer?
    private var symbolicHotKeyTrustedWhenPushed = false
    private var eventTapPort: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var activeForwardedModifiers: CGEventFlags = []
    private var activeForwardedKeyCodes: Set<UInt16> = []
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
        trailingMouseWorkItem?.cancel()
        teardownEventTap()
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
            releaseSystemShortcutInterception()
            removeWindowObservers()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        if let win = window {
            win.acceptsMouseMovedEvents = true
            restoreFirstResponderIfNeeded()
            installWindowObservers(for: win)
        }
        reportViewportPixelsIfNeeded()
        updateSystemShortcutInterception()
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

    // MARK: - System Shortcut Interception (CGEventTap + Carbon SymbolicHotKey)

    private func installWindowObservers(for win: NSWindow) {
        let nc = NotificationCenter.default
        windowObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: win, queue: .main) { [weak self] _ in
            self?.restoreFirstResponderIfNeeded()
            self?.updateSystemShortcutInterception()
        })
        windowObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak self] _ in
            self?.releaseSystemShortcutInterception()
        })
        windowObservers.append(nc.addObserver(forName: NSWindow.didEndSheetNotification, object: win, queue: .main) { [weak self] _ in
            self?.restoreFirstResponderIfNeeded()
            self?.updateSystemShortcutInterception()
        })
        windowObservers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restoreFirstResponderIfNeeded()
            self?.updateSystemShortcutInterception()
        })
        windowObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.releaseSystemShortcutInterception()
        })
    }

    private func removeWindowObservers() {
        let nc = NotificationCenter.default
        for obs in windowObservers {
            nc.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    private func restoreFirstResponderIfNeeded() {
        guard isControlEnabled,
              let win = window,
              win.attachedSheet == nil,
              !(win.firstResponder is NSTextView) else {
            return
        }
        if win.firstResponder !== self {
            win.makeFirstResponder(self)
        }
    }

    private var shouldInterceptSystemHotKeys: Bool {
        isControlEnabled
            && (window?.isKeyWindow == true)
            && (window?.attachedSheet == nil)
            && NSApp.isActive
    }

    fileprivate func updateSystemShortcutInterception() {
        guard shouldInterceptSystemHotKeys else {
            releaseSystemShortcutInterception()
            return
        }

        restoreFirstResponderIfNeeded()
        let axTrusted = AXIsProcessTrusted()

        // 若用户在系统设置中刚授予辅助功能权限切回应用，重推一次 SymbolicHotKeyMode 以确保内核立即生效
        if let token = symbolicHotKeyToken, axTrusted && !symbolicHotKeyTrustedWhenPushed {
            PopSymbolicHotKeyMode(token)
            symbolicHotKeyToken = nil
        }
        if symbolicHotKeyToken == nil {
            symbolicHotKeyToken = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))
            symbolicHotKeyTrustedWhenPushed = axTrusted
        }

        if axTrusted {
            ensureEventTapActive()
        } else {
            teardownEventTap()
        }
    }

    private func releaseSystemShortcutInterception() {
        if let port = eventTapPort {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        releaseSymbolicHotKeyPassthrough()
        releaseForwardedModifiersIfNeeded()
    }

    private func releaseSymbolicHotKeyPassthrough() {
        if let token = symbolicHotKeyToken {
            PopSymbolicHotKeyMode(token)
            symbolicHotKeyToken = nil
            symbolicHotKeyTrustedWhenPushed = false
        }
    }

    private func ensureEventTapActive() {
        if let port = eventTapPort {
            if !CGEvent.tapIsEnabled(tap: port) {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return
        }

        // CGEvent.h: 若未获键盘监控授权，包含 flagsChanged 的掩码会被内核静默剥离 keyDown/keyUp 后返回非空端口。
        // 先用纯 keyDown|keyUp 掩码探测内核是否真正放行按键过滤，优先挂载最底层 cgHIDEventTap，不支持时回退 cgSessionEventTap。
        let keyOnlyMask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let fullMask: CGEventMask = keyOnlyMask | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        var resolvedLocation: CGEventTapLocation?
        for candidate in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            if let probe = CGEvent.tapCreate(
                tap: candidate,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: keyOnlyMask,
                callback: Self.eventTapCallback,
                userInfo: refcon
            ) {
                CFMachPortInvalidate(probe)
                resolvedLocation = candidate
                break
            }
        }

        guard let tapLocation = resolvedLocation,
              let port = CGEvent.tapCreate(
                  tap: tapLocation,
                  place: .headInsertEventTap,
                  options: .defaultTap,
                  eventsOfInterest: fullMask,
                  callback: Self.eventTapCallback,
                  userInfo: refcon
              ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        eventTapPort = port
        eventTapRunLoopSource = source
    }

    private func teardownEventTap() {
        if let source = eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapRunLoopSource = nil
        }
        if let port = eventTapPort {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            eventTapPort = nil
        }
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let view = Unmanaged<InteractiveRemoteCanvasNSView>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if view.shouldInterceptSystemHotKeys, let port = view.eventTapPort {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // 跳过本机被控端 InputInjector 合成注入的事件，杜绝任何重入可能
        if event.getIntegerValueField(.eventSourceUserData) == ARDConstants.injectedEventUserData {
            return Unmanaged.passUnretained(event)
        }

        guard view.shouldInterceptSystemHotKeys,
              let win = view.window,
              !(win.firstResponder is NSTextView),
              RunLoop.current.currentMode != .eventTracking else {
            return Unmanaged.passUnretained(event)
        }

        return view.handleTappedKeyboardEvent(type: type, event: event)
    }

    private func handleTappedKeyboardEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        let rawFlags = event.flags

        if type == .flagsChanged {
            let forwardedFlags = RemoteShortcutRouter.sanitizedModifiers(from: rawFlags)
            recordForwardedModifiers(forwardedFlags)
            onInputPacket?(InputPacket(kind: .flagsChanged, keyCode: keyCode, modifiers: forwardedFlags.rawValue))
            return nil
        }

        switch RemoteShortcutRouter.route(keyCode: keyCode, rawFlags: rawFlags) {
        case .releaseControl:
            if type == .keyDown {
                releaseSystemShortcutInterception()
                onEscapeReleaseShortcut?()
            }
            return nil

        case .passToLocalSystem:
            releaseForwardedModifiersIfNeeded()
            return Unmanaged.passUnretained(event)

        case let .forwardToRemote(modifiers, triggersPasteboardCheck):
            if type == .keyDown {
                if triggersPasteboardCheck {
                    ClipboardSyncEngine.shared.triggerImmediateCheck()
                }
                activeForwardedKeyCodes.insert(keyCode)
                onInputPacket?(InputPacket(kind: .keyDown, keyCode: keyCode, modifiers: modifiers))
                return nil
            } else if type == .keyUp {
                activeForwardedKeyCodes.remove(keyCode)
                onInputPacket?(InputPacket(kind: .keyUp, keyCode: keyCode, modifiers: modifiers))
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
    }

    private func recordForwardedModifiers(_ flags: CGEventFlags) {
        activeForwardedModifiers = flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
    }

    /// 窗口失焦或退出控制时，主动通知远端释放所有仍处于按下态的普通键与修饰键，彻底防止远端按键粘连
    private func releaseForwardedModifiersIfNeeded() {
        if !activeForwardedKeyCodes.isEmpty {
            let heldKeys = activeForwardedKeyCodes
            activeForwardedKeyCodes.removeAll()
            let currentMods = activeForwardedModifiers.rawValue
            for code in heldKeys {
                onInputPacket?(InputPacket(kind: .keyUp, keyCode: code, modifiers: currentMods))
            }
        }

        guard !activeForwardedModifiers.isEmpty else { return }
        let held = activeForwardedModifiers
        activeForwardedModifiers = []

        var remaining = held
        let pairs: [(CGEventFlags, UInt16)] = [
            (.maskCommand, 55),
            (.maskControl, 59),
            (.maskAlternate, 58),
            (.maskShift, 56)
        ]
        for (flag, code) in pairs where held.contains(flag) {
            remaining.remove(flag)
            onInputPacket?(InputPacket(kind: .flagsChanged, keyCode: code, modifiers: remaining.rawValue))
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

    // MARK: - Mouse Capture (165Hz + Guaranteed Trailing-Edge Coordinate Flush)

    private func dispatchOrCoalesceMousePacket(_ packet: InputPacket, immediate: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if immediate {
            trailingMouseWorkItem?.cancel()
            trailingMouseWorkItem = nil
            pendingTrailingMousePacket = nil
            lastMoveSentTime = now
            onInputPacket?(packet)
            return
        }

        let elapsed = now - lastMoveSentTime
        if elapsed >= minMouseInterval {
            trailingMouseWorkItem?.cancel()
            trailingMouseWorkItem = nil
            pendingTrailingMousePacket = nil
            lastMoveSentTime = now
            onInputPacket?(packet)
        } else {
            pendingTrailingMousePacket = packet
            guard trailingMouseWorkItem == nil else { return }
            let delay = max(0.001, minMouseInterval - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.trailingMouseWorkItem = nil
                guard self.isControlEnabled, let pending = self.pendingTrailingMousePacket else {
                    self.pendingTrailingMousePacket = nil
                    return
                }
                self.pendingTrailingMousePacket = nil
                self.lastMoveSentTime = ProcessInfo.processInfo.systemUptime
                self.onInputPacket?(pending)
            }
            trailingMouseWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func flushPendingMouseMoveBeforeAction() {
        trailingMouseWorkItem?.cancel()
        trailingMouseWorkItem = nil
        if let pending = pendingTrailingMousePacket {
            pendingTrailingMousePacket = nil
            lastMoveSentTime = ProcessInfo.processInfo.systemUptime
            onInputPacket?(pending)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        guard isControlEnabled else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else { return }
        dispatchOrCoalesceMousePacket(InputPacket(
            kind: .mouseMove,
            normX: nx,
            normY: ny,
            modifiers: cgModifiers(from: event.modifierFlags)
        ), immediate: false)
    }

    public override func mouseDown(with event: NSEvent) {
        restoreFirstResponderIfNeeded()
        updateSystemShortcutInterception()
        sendMouseEvent(event, kind: .leftMouseDown, clamp: false, immediate: true)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .leftMouseUp, clamp: true, immediate: true)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendMouseEvent(event, kind: .leftMouseDrag, clamp: true, immediate: false)
    }

    public override func rightMouseDown(with event: NSEvent) {
        restoreFirstResponderIfNeeded()
        updateSystemShortcutInterception()
        sendMouseEvent(event, kind: .rightMouseDown, clamp: false, immediate: true)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .rightMouseUp, clamp: true, immediate: true)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        sendMouseEvent(event, kind: .rightMouseDrag, clamp: true, immediate: false)
    }

    public override func otherMouseDown(with event: NSEvent) {
        sendMouseEvent(event, kind: .otherMouseDown, clamp: false, immediate: true)
    }

    public override func otherMouseUp(with event: NSEvent) {
        sendMouseEvent(event, kind: .otherMouseUp, clamp: true, immediate: true)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard isControlEnabled else { return }
        flushPendingMouseMoveBeforeAction()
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

    private func sendMouseEvent(_ event: NSEvent, kind: InputEventKind, clamp: Bool, immediate: Bool) {
        guard isControlEnabled else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: clamp) else { return }
        dispatchOrCoalesceMousePacket(InputPacket(
            kind: kind,
            normX: nx,
            normY: ny,
            clickCount: UInt8(clamping: max(1, event.clickCount)),
            modifiers: cgModifiers(from: event.modifierFlags)
        ), immediate: immediate)
    }

    // MARK: - AppKit Keyboard Fallback (When EventTap Is Not Installed or Bypassed by Secure Input)

    public override func keyDown(with event: NSEvent) {
        // 注：当 CGEventTap 生效并返回 nil 时，WindowServer 已在上游丢弃该事件，不会重复进入此处；
        // 若因第三方开启了 Secure Input 导致系统绕过 CGEventTap，此处会自动无缝接管，确保键盘永不失灵。
        switch RemoteShortcutRouter.route(keyCode: event.keyCode, rawFlags: cgFlags(from: event.modifierFlags, keyCode: event.keyCode)) {
        case .releaseControl:
            releaseSystemShortcutInterception()
            onEscapeReleaseShortcut?()
        case .passToLocalSystem:
            releaseForwardedModifiersIfNeeded()
        case let .forwardToRemote(modifiers, triggersPasteboardCheck):
            guard isControlEnabled else { return }
            if triggersPasteboardCheck {
                ClipboardSyncEngine.shared.triggerImmediateCheck()
            }
            activeForwardedKeyCodes.insert(event.keyCode)
            onInputPacket?(InputPacket(kind: .keyDown, keyCode: event.keyCode, modifiers: modifiers))
        }
    }

    public override func keyUp(with event: NSEvent) {
        guard isControlEnabled else { return }
        activeForwardedKeyCodes.remove(event.keyCode)
        let mods = cgFlags(from: event.modifierFlags, keyCode: event.keyCode).rawValue
        onInputPacket?(InputPacket(kind: .keyUp, keyCode: event.keyCode, modifiers: mods))
    }

    public override func flagsChanged(with event: NSEvent) {
        guard isControlEnabled else { return }
        let flags = cgFlags(from: event.modifierFlags)
        recordForwardedModifiers(flags)
        onInputPacket?(InputPacket(kind: .flagsChanged, keyCode: event.keyCode, modifiers: flags.rawValue))
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let raw = cgFlags(from: event.modifierFlags, keyCode: event.keyCode)
        switch RemoteShortcutRouter.route(keyCode: event.keyCode, rawFlags: raw) {
        case .releaseControl:
            releaseSystemShortcutInterception()
            onEscapeReleaseShortcut?()
            return true

        case .passToLocalSystem:
            releaseForwardedModifiersIfNeeded()
            return super.performKeyEquivalent(with: event)

        case let .forwardToRemote(modifiers, triggersPasteboardCheck):
            guard isControlEnabled,
                  window?.isKeyWindow == true,
                  window?.attachedSheet == nil,
                  !(window?.firstResponder is NSTextView) else {
                return super.performKeyEquivalent(with: event)
            }
            restoreFirstResponderIfNeeded()
            let cleanFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard !cleanFlags.intersection([.control, .option, .command]).isEmpty else {
                return super.performKeyEquivalent(with: event)
            }
            if triggersPasteboardCheck {
                ClipboardSyncEngine.shared.triggerImmediateCheck()
            }
            onInputPacket?(InputPacket(kind: .keyDown, keyCode: event.keyCode, modifiers: modifiers))
            let code = event.keyCode
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                self?.onInputPacket?(InputPacket(kind: .keyUp, keyCode: code, modifiers: modifiers))
            }
            return true
        }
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

    private func cgFlags(from flags: NSEvent.ModifierFlags, keyCode: UInt16? = nil) -> CGEventFlags {
        var cg = CGEventFlags()
        if flags.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if flags.contains(.shift) { cg.insert(.maskShift) }
        if flags.contains(.control) { cg.insert(.maskControl) }
        if flags.contains(.option) { cg.insert(.maskAlternate) }
        if flags.contains(.command) { cg.insert(.maskCommand) }
        if flags.contains(.numericPad) { cg.insert(.maskNumericPad) }
        if flags.contains(.function) { cg.insert(.maskSecondaryFn) }
        return RemoteShortcutRouter.sanitizedModifiers(from: cg, keyCode: keyCode)
    }

    private func cgModifiers(from flags: NSEvent.ModifierFlags, keyCode: UInt16? = nil) -> UInt64 {
        cgFlags(from: flags, keyCode: keyCode).rawValue
    }
}

public struct InteractiveRemoteCanvasRepresentable: NSViewRepresentable {
    public let session: RemotePeerSession
    public let isControlEnabled: Bool
    public let scalingMode: CanvasScalingMode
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
        updateCallbacks(nsView)
    }

    public static func dismantleNSView(_ nsView: InteractiveRemoteCanvasNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private func updateCallbacks(_ view: InteractiveRemoteCanvasNSView) {
        view.isControlEnabled = isControlEnabled
        view.scalingMode = scalingMode
        view.onInputPacket = { [weak session] pkt in
            guard let session, !session.waitingForRemoteFrame else { return }
            session.sendInput(pkt)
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
            view.surfaceView.onNeedsKeyFrame = { [weak self] in
                self?.boundSession?.requestKeyFrame()
            }
            // 若缓存已是正式高清关键帧则立即回放实现 0ms 秒开；若无缓存或仍为屏幕墙缩略图则等待升档关键帧并在 500ms 后兜底补求。
            token = session.videoFeed.addListener(
                replayCachedKeyFrame: true,
                skipWallPreviewCache: !session.videoSettings.adaptiveResolution,
                onSkippedOrMissingCache: { [weak view] in
                    view?.surfaceView.awaitInitialKeyFrame()
                }
            ) { [weak view, weak self] packet in
                // 用户开启窗口自适应后，小窗口的正式流也可能小于 800 像素。
                if packet.looksLikeWallPreview, self?.boundSession?.videoSettings.adaptiveResolution != true {
                    return
                }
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
