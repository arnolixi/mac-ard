import AppKit
import ApplicationServices
import AVFoundation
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
        didSet {
            guard oldValue != scalingMode else { return }
            surfaceView.scalingMode = scalingMode
            updateCursorRegion()
        }
    }

    public var onInputPacket: ((InputPacket) -> Void)?
    public var onViewportPixelsChanged: ((CGSize) -> Void)?
    public var onRemoteLogicalSizeChanged: ((CGSize) -> Void)?
    public var onEscapeReleaseShortcut: (() -> Void)?
    public var onDroppedFileURLs: (([URL]) -> Void)?

    // 用 AppKit 的视图光标区，避免系统全局 hide/unhide 计数影响其他窗口。
    private let videoCursor = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
        NSColor.clear.setFill()
        rect.fill(using: .copy)
        return true
    }, hotSpot: .zero)
    private var cursorInStream = false
    private var hasValidStream = false
    private var presentationReady = false
    private var cursorWatch = RemoteCursorWatch()
    private var cursorCheck: DispatchWorkItem?
    private var renderCheck: DispatchWorkItem?
    private var scroll = RemoteScrollAccumulator()
    private var lastScrollPoint: (Float, Float)?
    private var trackingMenu = false
    fileprivate var reportPresentation: ((Bool) -> Void)?
    fileprivate var remoteRTT: (() -> Int)?
    fileprivate var supportsExtendedInput = false
    private var isTrackingInput = false
    fileprivate var pointerOverTools = false {
        didSet {
            guard pointerOverTools != oldValue else { return }
            localPointerInteractionChanged()
        }
    }
    private var draggingLocalFiles = false {
        didSet { if draggingLocalFiles != oldValue { localPointerInteractionChanged() } }
    }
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
        renderCheck?.cancel()
        cursorCheck?.cancel()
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

        surfaceView.onStreamStateChanged = { [weak self] valid, included in
            guard let self else { return }
            let newlyEmbedded = self.isTrackingInput && !self.cursorInStream && included
            self.hasValidStream = valid
            self.cursorInStream = included
            self.updatePresentation()
            if newlyEmbedded { self.alignPointerIfNeeded() }
        }
        surfaceView.onRemoteDimensionsChanged = { [weak self] size in
            self?.updateCursorRegion()
            self?.onRemoteLogicalSizeChanged?(size)
        }

        registerForDraggedTypes([.fileURL])
    }

    public override func layout() {
        super.layout()
        surfaceView.frame = bounds
        updateCursorRegion()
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
            // 图层可能在视图移窗期间已经完成首帧，补查错过的就绪通知。
            if hasValidStream { updatePresentation() }
        }
        reportViewportPixelsIfNeeded()
        updateSystemShortcutInterception()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateCursorRegion()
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

    // 本机显示就绪独立于服务端首帧回执、控制权与观察模式，避免两端互相等待。
    private var displayReady: Bool {
        let layer = surfaceView.videoLayer
        var ready: Bool?
        if #available(macOS 14.4, *) { ready = layer.isReadyForDisplay }
        return RemoteCursorRegion.presentationReady(hasReference: hasValidStream,
            rendering: layer.sampleBufferRenderer.status == .rendering, layerReady: ready)
    }

    private func updatePresentation() {
        let ready = displayReady
        let becameReady = ready && !presentationReady
        if ready || !hasValidStream {
            renderCheck?.cancel()
            renderCheck = nil
        } else if renderCheck == nil {
            // 有效 IDR 已入队但图层迟迟未就绪，静止画面也需要重新请求。
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.renderCheck = nil
                guard self.hasValidStream, !self.displayReady, self.window?.isVisible == true else { return }
                self.surfaceView.recoverIfStalled(at: self.surfaceView.lastSubmittedArrival)
            }
            renderCheck = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
        }
        if !ready && presentationReady { releaseSystemShortcutInterception() }
        presentationReady = ready
        reportPresentation?(ready)
        // 失效与恢复可能在同一 SwiftUI 刷新周期发生，不能只依靠 isControlEnabled 的 didSet。
        if becameReady || (!isTrackingInput && shouldInterceptSystemHotKeys) {
            updateSystemShortcutInterception()
        }
        if !ready || !cursorInStream { stopCursorWatch() }
        updateCursorRegion()
    }

    private var inputRegion: CGRect? {
        guard let window else { return nil }
        return RemoteCursorRegion.rect(
            includesCursor: true, displayReady: presentationReady,
            controlling: isTrackingInput && shouldInterceptSystemHotKeys && !isHiddenOrHasHiddenAncestor,
            localInteraction: pointerOverTools || draggingLocalFiles,
            video: convert(surfaceView.activeVideoContentRect(), from: surfaceView),
            visible: visibleRect, content: convert(window.contentLayoutRect, from: nil)
        )
    }

    private var remoteCursorRect: CGRect? {
        guard cursorInStream, !surfaceView.localCursorFallback else { return nil }
        return inputRegion
    }

    private func localPointerInteractionChanged() {
        if pointerOverTools || draggingLocalFiles {
            cancelPendingHover()
            cancelScroll()
            stopCursorWatch()
        }
        updateCursorRegion()
        if !pointerOverTools && !draggingLocalFiles { alignPointerIfNeeded() }
    }

    /// 新窗口、首次上屏、切回控制和关闭工具浮层都可能发生在鼠标静止时。
    private func alignPointerIfNeeded() {
        guard let window, cursorInStream else { return }
        let location = window.mouseLocationOutsideOfEventStream
        guard RemoteCursorRegion.canAlign(point: convert(location, from: nil), region: inputRegion,
                                         heldInput: forwarded.hasHeldInput, buttons: NSEvent.pressedMouseButtons,
                                         editingText: window.firstResponder is NSTextView),
              let (x, y) = surfaceView.normalizedRemotePoint(from: surfaceView.convert(location, from: nil)) else { return }
        cancelPendingHover()
        // 主动对齐本身不能启动停滞判定；远端光标可能已在该位置。
        forward(InputPacket(kind: .mouseMove, normX: x, normY: y, modifiers: physicalModifiers.rawValue),
                monitorMovement: false)
    }

    private func notePointerMovement() {
        guard cursorInStream, presentationReady, !pointerOverTools, !draggingLocalFiles else { return }
        if let delay = cursorWatch.moved(at: Self.now, rttMs: remoteRTT?() ?? 0) {
            scheduleCursorCheck(after: delay)
        }
    }

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private func scheduleCursorCheck(after delay: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cursorCheck = nil
            guard self.shouldInterceptSystemHotKeys, self.cursorInStream else {
                self.stopCursorWatch()
                return
            }
            let lastFrame = self.surfaceView.lastSubmittedArrival
            let action = self.cursorWatch.check(at: Self.now, lastFrame: lastFrame)
            switch action {
            case .idle: break
            case .checkAfter(let delay): self.scheduleCursorCheck(after: delay)
            case .requestRefresh:
                self.surfaceView.onNeedsKeyFrame?()
                self.scheduleCursorCheck(after: 0.10)
            case .suspendUntilKeyFrame:
                self.surfaceView.recoverIfStalled(at: lastFrame)
                // 与恢复请求撞车的新画面无需清空解码器，也须撤销临时本机箭头。
                self.scheduleCursorCheck(after: 0.10)
                return
            }
            if self.surfaceView.localCursorFallback != self.cursorWatch.usesLocalCursor {
                self.surfaceView.localCursorFallback = self.cursorWatch.usesLocalCursor
                self.updateCursorRegion()
            }
        }
        cursorCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopCursorWatch() {
        cursorCheck?.cancel()
        cursorCheck = nil
        cursorWatch = RemoteCursorWatch()
        surfaceView.localCursorFallback = false
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        if let rect = remoteCursorRect { addCursorRect(rect, cursor: videoCursor) }
    }

    private func restoreLocalCursorIfNeeded() {
        if NSCursor.current === videoCursor { NSCursor.arrow.set() }
    }

    private func updateCursorRegion() {
        if let window {
            window.invalidateCursorRects(for: self)
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if remoteCursorRect?.contains(point) == true { return }
        }
        restoreLocalCursorIfNeeded()
    }

    private func cancelPendingHover() {
        guard pendingTrailingMousePacket?.kind == .mouseMove, !forwarded.middleButtonDown else { return }
        trailingMouseWorkItem?.cancel()
        trailingMouseWorkItem = nil
        pendingTrailingMousePacket = nil
    }

    // MARK: - System Shortcut Interception (CGEventTap + Carbon SymbolicHotKey)

    private func installWindowObservers(for win: NSWindow) {
        let nc = NotificationCenter.default
        if #available(macOS 14.4, *) {
            windowObservers.append(nc.addObserver(forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                                                  object: surfaceView.videoLayer, queue: .main) { [weak self] _ in
                self?.updatePresentation()
            })
        }
        windowObservers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window?.isKeyWindow == true else { return }
            self.trackingMenu = true
            self.releaseSystemShortcutInterception()
        })
        windowObservers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.trackingMenu else { return }
            self.trackingMenu = false
            self.updateSystemShortcutInterception()
        })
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
        trackingMenu = false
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
        isControlEnabled && presentationReady && displayReady && !trackingMenu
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

        if !isTrackingInput {
            isTrackingInput = true
            updateCursorRegion()
            alignPointerIfNeeded()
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
        let wasTracking = isTrackingInput
        isTrackingInput = false
        stopCursorWatch()
        draggingLocalFiles = false
        updateCursorRegion()
        if let port = eventTapPort {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        releaseSymbolicHotKeyPassthrough()
        if wasTracking || forwarded.hasHeldInput || commandHeld { releaseForwardedInput() }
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

    private func forward(_ packet: InputPacket, monitorMovement: Bool = true) {
        var outgoing = packet
        if commandHeld {
            outgoing = InputPacket(kind: packet.kind, normX: packet.normX, normY: packet.normY,
                                   deltaX: packet.deltaX, deltaY: packet.deltaY,
                                   keyCode: packet.keyCode, clickCount: packet.clickCount,
                                   modifiers: packet.modifiers | CGEventFlags.maskCommand.rawValue,
                                   buttonNumber: packet.buttonNumber, scrollPhase: packet.scrollPhase,
                                   momentumPhase: packet.momentumPhase)
            outgoing.feedbackID = packet.feedbackID
        }
        let moved = outgoing.normX != forwarded.lastPoint.x || outgoing.normY != forwarded.lastPoint.y
        guard forwarded.accept(outgoing) else { return }
        onInputPacket?(outgoing)
        if monitorMovement && moved {
            switch outgoing.kind {
            case .mouseMove, .leftMouseDrag, .rightMouseDrag, .otherMouseDrag: notePointerMovement()
            default: break
            }
        }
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
        cancelScroll()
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
        if let pending = pendingTrailingMousePacket, pending.kind != packet.kind || pending.buttonNumber != packet.buttonNumber {
            flushPendingMouseMoveBeforeAction()
        }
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

    public override func mouseEntered(with event: NSEvent) {
        // 鼠标刚进入视频就同步热点，不等到下一次点击才移动远程指针。
        alignPointerIfNeeded()
    }

    public override func mouseExited(with event: NSEvent) {
        cancelPendingHover()
        cancelScroll()
        restoreLocalCursorIfNeeded()
    }

    public override func mouseMoved(with event: NSEvent) {
        guard inputRegion?.contains(convert(event.locationInWindow, from: nil)) == true else {
            cancelPendingHover()
            restoreLocalCursorIfNeeded()
            return
        }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else {
            cancelPendingHover()
            restoreLocalCursorIfNeeded()
            return
        }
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
        guard let button = RemoteCursorRegion.button(event.buttonNumber, extended: supportsExtendedInput) else { return }
        sendMouseEvent(event, kind: .otherMouseDown, clamp: false, immediate: true, button: button)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard let button = RemoteCursorRegion.button(event.buttonNumber, extended: supportsExtendedInput),
              forwarded.isButtonDown(button) else { return }
        sendMouseEvent(event, kind: supportsExtendedInput ? .otherMouseDrag : .mouseMove,
                       clamp: true, immediate: false, button: button)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard let button = RemoteCursorRegion.button(event.buttonNumber, extended: supportsExtendedInput) else { return }
        sendMouseEvent(event, kind: .otherMouseUp, clamp: true, immediate: true, button: button)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard inputRegion?.contains(convert(event.locationInWindow, from: nil)) == true else {
            cancelScroll()
            return
        }
        flushPendingMouseMoveBeforeAction()
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        guard let point = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: false) else { return }
        lastScrollPoint = point
        guard let delta = scroll.consume(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, phase: UInt8(truncatingIfNeeded: event.phase.rawValue),
            momentum: UInt8(truncatingIfNeeded: event.momentumPhase.rawValue), extended: supportsExtendedInput) else { return }
        forward(InputPacket(kind: .scrollWheel, normX: point.0, normY: point.1, deltaX: delta.x, deltaY: delta.y,
                            modifiers: cgModifiers(from: event.modifierFlags),
                            scrollPhase: delta.phase, momentumPhase: delta.momentum))
    }

    private func cancelScroll() {
        defer { lastScrollPoint = nil }
        guard let end = scroll.cancel(), let point = lastScrollPoint else { return }
        forward(InputPacket(kind: .scrollWheel, normX: point.0, normY: point.1,
                            modifiers: physicalModifiers.rawValue, scrollPhase: end.phase, momentumPhase: end.momentum))
    }

    private func sendMouseEvent(_ event: NSEvent, kind: InputEventKind, clamp: Bool, immediate: Bool, button: UInt8 = 2) {
        guard shouldInterceptSystemHotKeys else { return }
        let local = convert(event.locationInWindow, from: nil)
        if !clamp && inputRegion?.contains(local) != true { return }
        let pt = surfaceView.convert(event.locationInWindow, from: nil)
        // 按下时必须位于画面内，已捕获的拖拽和抬起即使出界也须配对发送。
        if kind == .leftMouseDrag || kind == .rightMouseDrag || kind == .mouseMove || kind == .otherMouseDrag {
            let number: UInt8 = kind == .leftMouseDrag ? 0 : (kind == .rightMouseDrag ? 1 : button)
            guard forwarded.isButtonDown(number) else { return }
            if remoteCursorRect?.contains(local) == true {
                if NSCursor.current !== videoCursor { videoCursor.set() }
            } else {
                restoreLocalCursorIfNeeded()
            }
        }
        let isRelease = kind == .leftMouseUp || kind == .rightMouseUp || kind == .otherMouseUp
        guard let (nx, ny) = surfaceView.normalizedRemotePoint(from: pt, clampToEdge: clamp)
                ?? (isRelease ? forwarded.lastPoint : nil) else { return }
        dispatchOrCoalesceMousePacket(InputPacket(
            kind: kind,
            normX: nx,
            normY: ny,
            clickCount: UInt8(clamping: max(1, event.clickCount)),
            modifiers: cgModifiers(from: event.modifierFlags),
            buttonNumber: button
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
        draggingLocalFiles = true
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        draggingLocalFiles = false
    }

    public override func draggingEnded(_ sender: NSDraggingInfo) {
        draggingLocalFiles = false
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { draggingLocalFiles = false }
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
    let pointerOverTools: Bool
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
        nsView.reportPresentation = nil
        coordinator.detach()
    }

    private func updateCallbacks(_ view: InteractiveRemoteCanvasNSView) {
        renderDiagnostics.surface = view.surfaceView
        view.onInputPacket = { [weak session] pkt in session?.sendInput(pkt) }
        view.reportPresentation = { [weak session] ready in
            guard let session, session.presentationReady != ready else { return }
            session.setPresentationReady(ready)
        }
        view.remoteRTT = { [weak session] in session?.pingRTTMs ?? 0 }
        view.supportsExtendedInput = session.supportsExtendedInput
        view.onCancelPendingPaste = { [weak session] in session?.cancelPendingPaste() }
        view.sessionReady = { [weak session] in session?.readyForRemoteInput == true }
        view.onReleaseCommand = { [binding = $commandHeld] in binding.wrappedValue = false }
        view.pointerOverTools = pointerOverTools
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
            if boundSession != nil { view.surfaceView.resetDecoder() }
            detach()
            boundSession = session
            view.surfaceView.onNeedsKeyFrame = { [weak self] in
                self?.boundSession?.requestKeyFrame()
            }
            // 若缓存已是正式高清关键帧则立即回放实现 0ms 秒开；若无缓存或仍为屏幕墙缩略图则等待升档关键帧并在 500ms 后兜底补求。
            let submitted: (UInt64, DispatchTime) -> Void = { [weak session] timestamp, time in
                session?.noteFrameSubmitted(timestampUs: timestamp, at: time)
            }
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
                view?.surfaceView.enqueue(packet, measureSubmission: true, onSubmitted: submitted)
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
