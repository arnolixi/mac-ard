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
    private var forwarded = ForwardedInputState()
    private var physicalModifiers = CGEventFlags()
    private var equivalentKeys: [UInt16: CGEventFlags] = [:]
    private var commandHeld = false
    fileprivate var onReleaseCommand: (() -> Void)?
    fileprivate var onCancelPendingPaste: (() -> Void)?
    fileprivate var sessionReady: (() -> Bool)?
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
        if newWindow !== window {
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
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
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
        windowObservers.append(nc.addObserver(forName: NSWindow.willBeginSheetNotification, object: win, queue: .main) { [weak self] _ in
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
            && sessionReady?() != false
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
        releaseForwardedInput()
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
            view.releaseForwardedInput()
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
            forwardModifierChange(keyCode: keyCode, rawFlags: rawFlags)
            return nil
        }

        switch RemoteShortcutRouter.route(keyCode: keyCode, rawFlags: rawFlags, functionKeyDown: functionKeyDown) {
        case .releaseControl:
            if type == .keyDown {
                releaseSystemShortcutInterception()
                onEscapeReleaseShortcut?()
            }
            return nil

        case .passToLocalSystem:
            releaseForwardedInput()
            return Unmanaged.passUnretained(event)

        case let .forwardToRemote(modifiers, _):
            if type == .keyDown || type == .keyUp {
                forwardKey(type == .keyDown ? .keyDown : .keyUp, code: keyCode, modifiers: modifiers)
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
    }

    private var functionKeyDown: Bool { physicalModifiers.contains(.maskSecondaryFn) }

    // 悬浮菜单的 ⌘ 和物理键共用同一条输入通道，移动鼠标也必须保留虚拟按下态。
    fileprivate func setCommandHeld(_ held: Bool) {
        guard held != commandHeld, !held || shouldInterceptSystemHotKeys else { return }
        flushPendingMouseMoveBeforeAction()
        commandHeld = held
        if !physicalModifiers.contains(.maskCommand) {
            forward(InputPacket(kind: .flagsChanged, keyCode: 55, modifiers: physicalModifiers.rawValue))
        }
    }

    private func forward(_ packet: InputPacket) {
        var outgoing = packet
        if commandHeld {
            outgoing = InputPacket(kind: packet.kind, normX: packet.normX, normY: packet.normY,
                                   deltaX: packet.deltaX, deltaY: packet.deltaY,
                                   keyCode: packet.keyCode, clickCount: packet.clickCount,
                                   modifiers: packet.modifiers | CGEventFlags.maskCommand.rawValue)
        }
        if forwarded.accept(outgoing) { onInputPacket?(outgoing) }
    }

    private func forwardKey(_ kind: InputEventKind, code: UInt16, modifiers: UInt64) {
        flushPendingMouseMoveBeforeAction()
        if kind == .keyUp { equivalentKeys[code] = nil }
        forward(InputPacket(kind: kind, keyCode: code, modifiers: modifiers))
    }

    private func forwardModifierChange(keyCode: UInt16, rawFlags: CGEventFlags) {
        flushPendingMouseMoveBeforeAction()
        let flags = RemoteShortcutRouter.heldModifiers(from: rawFlags, changedKeyCode: keyCode, previous: physicalModifiers)
        // AppKit 消费菜单快捷键后不一定再给画布 keyUp。修饰键松开时才补齐，避免定时器截断长按。
        for (code, required) in equivalentKeys where !flags.contains(required) {
            forwardKey(.keyUp, code: code, modifiers: physicalModifiers.rawValue)
        }
        physicalModifiers = flags
        if commandHeld && (keyCode == 55 || keyCode == 54) { return }
        forward(InputPacket(kind: .flagsChanged, keyCode: keyCode, modifiers: flags.rawValue))
    }

    fileprivate func releaseForwardedInput() {
        trailingMouseWorkItem?.cancel()
        trailingMouseWorkItem = nil
        pendingTrailingMousePacket = nil
        physicalModifiers = []
        equivalentKeys.removeAll()
        if commandHeld {
            commandHeld = false
            let release = onReleaseCommand
            DispatchQueue.main.async { release?() }
        }
        // 已经发出的按下事件必须配对释放，即使此时窗口已进入观察模式。
        for packet in forwarded.releaseAll() { onInputPacket?(packet) }
        // 结束输入归属的控制消息必须排在所有补发的释放包之后。
        onCancelPendingPaste?()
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
            forward(packet)
            return
        }

        let elapsed = now - lastMoveSentTime
        if elapsed >= minMouseInterval {
            trailingMouseWorkItem?.cancel()
            trailingMouseWorkItem = nil
            pendingTrailingMousePacket = nil
            lastMoveSentTime = now
            forward(packet)
        } else {
            pendingTrailingMousePacket = packet
            guard trailingMouseWorkItem == nil else { return }
            let delay = max(0.001, minMouseInterval - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.trailingMouseWorkItem = nil
                guard self.shouldInterceptSystemHotKeys, let pending = self.pendingTrailingMousePacket else {
                    self.pendingTrailingMousePacket = nil
                    return
                }
                self.pendingTrailingMousePacket = nil
                self.lastMoveSentTime = ProcessInfo.processInfo.systemUptime
                self.forward(pending)
            }
            trailingMouseWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func flushPendingMouseMoveBeforeAction() {
        trailingMouseWorkItem?.cancel()
        trailingMouseWorkItem = nil
        if shouldInterceptSystemHotKeys, let pending = pendingTrailingMousePacket {
            pendingTrailingMousePacket = nil
            lastMoveSentTime = ProcessInfo.processInfo.systemUptime
            forward(pending)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        guard shouldInterceptSystemHotKeys else { return }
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
        guard event.buttonNumber == 2 else { return }
        sendMouseEvent(event, kind: .otherMouseDown, clamp: false, immediate: true)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        // 兼容旧包格式，被控端通过已按下的中键识别此移动为拖拽。
        guard event.buttonNumber == 2, forwarded.middleButtonDown else { return }
        sendMouseEvent(event, kind: .mouseMove, clamp: true, immediate: false)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        sendMouseEvent(event, kind: .otherMouseUp, clamp: true, immediate: true)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard shouldInterceptSystemHotKeys else { return }
        flushPendingMouseMoveBeforeAction()
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else { return }

        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
        let dx = Float(event.scrollingDeltaX * multiplier)
        let dy = Float(event.scrollingDeltaY * multiplier)
        guard abs(dx) >= 0.5 || abs(dy) >= 0.5 else { return }

        forward(InputPacket(
            kind: .scrollWheel,
            normX: nx,
            normY: ny,
            deltaX: dx,
            deltaY: dy,
            modifiers: cgModifiers(from: event.modifierFlags)
        ))
    }

    private func sendMouseEvent(_ event: NSEvent, kind: InputEventKind, clamp: Bool, immediate: Bool) {
        guard shouldInterceptSystemHotKeys else { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        let isRelease = kind == .leftMouseUp || kind == .rightMouseUp || kind == .otherMouseUp
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: clamp)
                ?? (isRelease ? forwarded.lastPoint : nil) else { return }
        dispatchOrCoalesceMousePacket(InputPacket(
            kind: kind,
            normX: nx,
            normY: ny,
            clickCount: UInt8(clamping: max(1, event.clickCount)),
            modifiers: cgModifiers(from: event.modifierFlags)
        ), immediate: immediate)
    }

    // MARK: - AppKit Keyboard Fallback (When EventTap Is Not Installed or Bypassed by Secure Input)

    private func acceptsKeyboardEvent(_ event: NSEvent) -> Bool {
        shouldInterceptSystemHotKeys && !(window?.firstResponder is NSTextView)
            && event.cgEvent?.getIntegerValueField(.eventSourceUserData) != ARDConstants.injectedEventUserData
    }

    public override func keyDown(with event: NSEvent) {
        guard acceptsKeyboardEvent(event) else { return super.keyDown(with: event) }
        switch RemoteShortcutRouter.route(keyCode: event.keyCode, rawFlags: cgFlags(from: event.modifierFlags),
                                          functionKeyDown: functionKeyDown) {
        case .releaseControl:
            releaseSystemShortcutInterception()
            onEscapeReleaseShortcut?()
        case .passToLocalSystem:
            releaseForwardedInput()
            super.keyDown(with: event)
        case let .forwardToRemote(modifiers, _):
            forwardKey(.keyDown, code: event.keyCode, modifiers: modifiers)
        }
    }

    public override func keyUp(with event: NSEvent) {
        guard acceptsKeyboardEvent(event) else { return super.keyUp(with: event) }
        let mods = cgModifiers(from: event.modifierFlags, keyCode: event.keyCode)
        forwardKey(.keyUp, code: event.keyCode, modifiers: mods)
    }

    public override func flagsChanged(with event: NSEvent) {
        guard acceptsKeyboardEvent(event) else { return super.flagsChanged(with: event) }
        forwardModifierChange(keyCode: event.keyCode, rawFlags: cgFlags(from: event.modifierFlags))
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, acceptsKeyboardEvent(event) else {
            return super.performKeyEquivalent(with: event)
        }
        let raw = cgFlags(from: event.modifierFlags)
        switch RemoteShortcutRouter.route(keyCode: event.keyCode, rawFlags: raw, functionKeyDown: functionKeyDown) {
        case .releaseControl:
            releaseSystemShortcutInterception()
            onEscapeReleaseShortcut?()
            return true
        case .passToLocalSystem:
            releaseForwardedInput()
            return super.performKeyEquivalent(with: event)
        case let .forwardToRemote(modifiers, _):
            let required = raw.intersection([.maskControl, .maskAlternate, .maskCommand])
            guard !required.isEmpty else { return super.performKeyEquivalent(with: event) }
            restoreFirstResponderIfNeeded()
            if !event.isARepeat, equivalentKeys[event.keyCode] != nil {
                forwardKey(.keyUp, code: event.keyCode, modifiers: modifiers)
            }
            equivalentKeys[event.keyCode] = required
            forwardKey(.keyDown, code: event.keyCode, modifiers: modifiers)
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

    private func cgFlags(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var cg = CGEventFlags()
        if flags.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if flags.contains(.shift) { cg.insert(.maskShift) }
        if flags.contains(.control) { cg.insert(.maskControl) }
        if flags.contains(.option) { cg.insert(.maskAlternate) }
        if flags.contains(.command) { cg.insert(.maskCommand) }
        if flags.contains(.numericPad) { cg.insert(.maskNumericPad) }
        if flags.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg
    }

    private func cgModifiers(from flags: NSEvent.ModifierFlags, keyCode: UInt16? = nil) -> UInt64 {
        RemoteShortcutRouter.sanitizedModifiers(from: cgFlags(from: flags), keyCode: keyCode,
                                                functionKeyDown: functionKeyDown).rawValue
    }
}

public struct InteractiveRemoteCanvasRepresentable: NSViewRepresentable {
    public let session: RemotePeerSession
    let renderDiagnostics: RenderDiagnosticsSource
    public let isControlEnabled: Bool
    @Binding var commandHeld: Bool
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
        nsView.isControlEnabled = false
        coordinator.detach()
    }

    private func updateCallbacks(_ view: InteractiveRemoteCanvasNSView) {
        renderDiagnostics.surface = view.surfaceView
        view.onInputPacket = { [weak session] pkt in session?.sendInput(pkt) }
        view.onCancelPendingPaste = { [weak session] in session?.cancelPendingPaste() }
        view.sessionReady = { [weak session] in session?.readyForRemoteInput == true }
        view.onReleaseCommand = { [binding = $commandHeld] in binding.wrappedValue = false }
        view.isControlEnabled = isControlEnabled
        view.setCommandHeld(commandHeld && isControlEnabled)
        view.scalingMode = scalingMode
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
            view.releaseForwardedInput()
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
                view?.surfaceView.enqueue(packet, measureSubmission: true)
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
