import AppKit
import ARDCore
import CoreGraphics
import Foundation

/// 将控制端传来的紧凑二进制 InputPacket 精准还原为 macOS 全局 HID 事件
/// 使用独立事件源，修饰键只取自当前远控会话和具体按键。
public final class InputInjector {
    public var onCopyShortcutTriggered: (() -> Void)?

    private let queue = DispatchQueue(label: "com.macard.input.injector", qos: .userInteractive)
    private var persistentSource = CGEventSource(stateID: .privateState)
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var otherButtons = Set<UInt8>()
    private var observedPost: DispatchTime?
    private var trackingPost = false
    var canInject: () -> Bool = { true }
    private let generationLock = NSLock()
    private var generation: UInt64 = 0
    private var lastMousePoint = CGPoint.zero
    private var activeModifierFlags = CGEventFlags()
    private var modifierCodes = RemoteModifierCodes()
    private var synthesizedTemporaryModifiers = CGEventFlags()
    // 按下状态以有序输入包和会话结束为准，关闭连发时长按也不能提前抬起。
    private var pressedKeys: [CGKeyCode: CGEventFlags] = [:]

    public init() {}

    public func inject(_ packet: InputPacket, targetDisplayID: UInt32?,
                       posted: ((DispatchTime) -> Void)? = nil) {
        let token = generationLock.withLock { generation }
        queue.async { [weak self] in
            guard let self, self.generationLock.withLock({ self.generation == token }),
                  self.canInject() else { return }
            self.observedPost = nil
            self.trackingPost = posted != nil
            self.performInjection(packet, displayID: targetDisplayID)
            self.trackingPost = false
            if let instant = self.observedPost { posted?(instant) }
        }
    }

    /// 紧急解锁、隐私重新验证或换屏时，同时撤销尚未执行的输入。
    func invalidatePendingInput() {
        generationLock.withLock { generation &+= 1 }
        resetAllInputState()
    }

    private func post(_ event: CGEvent) {
        Self.postTagged(event)
        if trackingPost { observedPost = .now() }
    }

    /// 控制端断开连接或退回待机时调用：释放所有残留按键/修饰键/鼠标状态并重建 CGEventSource
    public func resetAllInputState() {
        queue.async { [weak self] in
            self?.performFullStateResetOnQueue()
        }
    }

    private func performFullStateResetOnQueue() {
        if AXIsProcessTrusted(), let source = persistentSource ?? CGEventSource(stateID: .privateState) {
            for keyCode in pressedKeys.keys {
                if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    up.flags = RemoteShortcutRouter.sanitizedModifiers(
                        from: activeModifierFlags, keyCode: keyCode,
                        functionKeyDown: activeModifierFlags.contains(.maskSecondaryFn)
                    )
                    Self.postTagged(up)
                }
            }
            if !activeModifierFlags.isEmpty {
                var remaining = activeModifierFlags
                for (modFlag, modKeyCode) in RemoteShortcutRouter.modifierKeys.reversed() where remaining.contains(modFlag) {
                    remaining.remove(modFlag)
                    postFlagsChanged(source: source, keyCode: modifierCodes.releaseCode(for: modKeyCode), flags: remaining)
                }
            }
            if leftButtonDown {
                postMouseButton(source: source, type: .leftMouseUp, point: lastMousePoint, button: .left, clickCount: 1, flags: [])
            }
            if rightButtonDown {
                postMouseButton(source: source, type: .rightMouseUp, point: lastMousePoint, button: .right, clickCount: 1, flags: [])
            }
            for number in otherButtons.sorted() {
                postMouseButton(source: source, type: .otherMouseUp, point: lastMousePoint,
                                button: .center, clickCount: 1, flags: [], number: number)
            }
        }

        otherButtons.removeAll()
        modifierCodes = RemoteModifierCodes()
        pressedKeys.removeAll()
        activeModifierFlags = []
        synthesizedTemporaryModifiers = []
        leftButtonDown = false
        rightButtonDown = false
        // 释放此会话私有的按键状态表。
        persistentSource = CGEventSource(stateID: .privateState)
    }

    private func performInjection(_ packet: InputPacket, displayID: UInt32?) {
        guard AXIsProcessTrusted() else { return }
        if persistentSource == nil {
            persistentSource = CGEventSource(stateID: .privateState)
        }
        guard let source = persistentSource else { return }

        // 显示器可能在排队期间被移除。避免把过期的点击落到另一块屏幕。
        let bounds = CGDisplayBounds(displayID ?? CGMainDisplayID())
        guard !bounds.isNull, !bounds.isInfinite, bounds.width > 0, bounds.height > 0 else {
            performFullStateResetOnQueue()
            return
        }
        let x = bounds.minX + CGFloat(min(1.0, max(0.0, packet.normX))) * max(1.0, bounds.width - 1.0)
        let y = bounds.minY + CGFloat(min(1.0, max(0.0, packet.normY))) * max(1.0, bounds.height - 1.0)
        let point = CGPoint(x: x, y: y)
        // 兼容旧主控的原始标志。绝不合并 CGEvent 初始化时可能带入的 Fn 或小键盘位。
        let raw = CGEventFlags(rawValue: packet.modifiers)
        let packetBaseMods = RemoteShortcutRouter.heldModifiers(
            from: raw, changedKeyCode: packet.kind == .flagsChanged ? packet.keyCode : nil,
            previous: activeModifierFlags
        )

        switch packet.kind {
        case .mouseMove:
            if !leftButtonDown && !rightButtonDown && otherButtons.isEmpty {
                reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
            }
            let eventType: CGEventType
            let button: CGMouseButton
            if leftButtonDown {
                eventType = .leftMouseDragged
                button = .left
            } else if rightButtonDown {
                eventType = .rightMouseDragged
                button = .right
            } else if otherButtons.contains(2) {
                eventType = .otherMouseDragged
                button = .center
            } else {
                eventType = .mouseMoved
                button = .left
            }
            if let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: point, mouseButton: button) {
                lastMousePoint = point
                ev.flags = packetBaseMods
                post(ev)
            }

        case .leftMouseDown:
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
            leftButtonDown = true
            postMouseButton(source: source, type: .leftMouseDown, point: point, button: .left, clickCount: packet.clickCount, flags: packetBaseMods)

        case .leftMouseUp:
            guard leftButtonDown else { return }
            leftButtonDown = false
            postMouseButton(source: source, type: .leftMouseUp, point: point, button: .left, clickCount: packet.clickCount, flags: packetBaseMods)

        case .leftMouseDrag:
            guard leftButtonDown else { return }
            postMouseButton(source: source, type: .leftMouseDragged, point: point, button: .left, clickCount: 1, flags: packetBaseMods)

        case .rightMouseDown:
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
            rightButtonDown = true
            postMouseButton(source: source, type: .rightMouseDown, point: point, button: .right, clickCount: packet.clickCount, flags: packetBaseMods)

        case .rightMouseUp:
            guard rightButtonDown else { return }
            rightButtonDown = false
            postMouseButton(source: source, type: .rightMouseUp, point: point, button: .right, clickCount: packet.clickCount, flags: packetBaseMods)

        case .rightMouseDrag:
            guard rightButtonDown else { return }
            postMouseButton(source: source, type: .rightMouseDragged, point: point, button: .right, clickCount: 1, flags: packetBaseMods)

        case .otherMouseDown, .otherMouseUp, .otherMouseDrag:
            let number = packet.buttonNumber
            guard (2...4).contains(number) else { return }
            let type: CGEventType
            if packet.kind == .otherMouseDown {
                guard otherButtons.insert(number).inserted else { return }
                reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
                type = .otherMouseDown
            } else if packet.kind == .otherMouseDrag {
                guard otherButtons.contains(number) else { return }
                type = .otherMouseDragged
            } else {
                guard otherButtons.remove(number) != nil else { return }
                type = .otherMouseUp
            }
            postMouseButton(source: source, type: type, point: point, button: .center,
                            clickCount: packet.clickCount, flags: packetBaseMods, number: number)

        case .scrollWheel:
            guard let dy = Int32(exactly: packet.deltaY.rounded()),
                  let dx = Int32(exactly: packet.deltaX.rounded()),
                  dx != 0 || dy != 0 || packet.scrollPhase != 0 || packet.momentumPhase != 0 else { return }
            if let ev = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                if packet.scrollPhase != 0 || packet.momentumPhase != 0 {
                    ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: ScrollPhaseMapping.scroll(packet.scrollPhase))
                    ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: ScrollPhaseMapping.momentum(packet.momentumPhase))
                }
                ev.location = point
                ev.flags = packetBaseMods
                post(ev)
            }

        case .keyDown:
            let cgKey = CGKeyCode(packet.keyCode)
            let flags = RemoteShortcutRouter.sanitizedModifiers(
                from: raw, keyCode: cgKey, functionKeyDown: packetBaseMods.contains(.maskSecondaryFn)
            )

            // 1. 先清理远端残留但当前按键包已不携带的粘连修饰键（根治 Control/Command 粘连导致 d/m 被当成快捷键吞掉）
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)

            // 2. 若快捷动作只发来带修饰位的主键，自动补齐缺失修饰键按下态并在 keyUp 时归还
            for (modFlag, modKeyCode) in RemoteShortcutRouter.modifierKeys where packetBaseMods.contains(modFlag) && !activeModifierFlags.contains(modFlag) {
                activeModifierFlags.insert(modFlag)
                synthesizedTemporaryModifiers.insert(modFlag)
                postFlagsChanged(source: source, keyCode: modKeyCode, flags: activeModifierFlags)
            }

            let isAutorepeat = pressedKeys.updateValue(packetBaseMods, forKey: cgKey) != nil
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: cgKey, keyDown: true) {
                ev.flags = flags
                if isAutorepeat {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                }
                post(ev)
            }

            if flags.contains(.maskCommand) && (packet.keyCode == 8 || packet.keyCode == 7) {
                let cb = onCopyShortcutTriggered
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                    cb?()
                }
            }

        case .keyUp:
            let cgKey = CGKeyCode(packet.keyCode)
            guard pressedKeys.removeValue(forKey: cgKey) != nil else { return }
            let flags = RemoteShortcutRouter.sanitizedModifiers(
                from: raw, keyCode: cgKey, functionKeyDown: packetBaseMods.contains(.maskSecondaryFn)
            )

            if let ev = CGEvent(keyboardEventSource: source, virtualKey: cgKey, keyDown: false) {
                ev.flags = flags
                post(ev)
            }

            if !synthesizedTemporaryModifiers.isEmpty {
                // 交叠的组合键可能共用一个临时修饰键，直到最后一个使用者抬起。
                let retained = pressedKeys.values.reduce(CGEventFlags()) { $0.union($1) }
                let temp = synthesizedTemporaryModifiers.subtracting(retained)
                synthesizedTemporaryModifiers.subtract(temp)
                for (modFlag, modKeyCode) in RemoteShortcutRouter.modifierKeys.reversed() where temp.contains(modFlag) {
                    activeModifierFlags.remove(modFlag)
                    postFlagsChanged(source: source, keyCode: modifierCodes.releaseCode(for: modKeyCode), flags: activeModifierFlags)
                }
            }

        case .flagsChanged:
            modifierCodes.record(changedKeyCode: packet.keyCode, flags: packetBaseMods)
            synthesizedTemporaryModifiers = []
            activeModifierFlags = packetBaseMods
            postFlagsChanged(source: source, keyCode: CGKeyCode(packet.keyCode), flags: packetBaseMods)
        }
    }

    /// 对比并释放 activeModifierFlags 中存在、但当前新事件已不再携带的残留修饰键
    private func reconcileStaleModifiers(source: CGEventSource, targetMods: CGEventFlags) {
        let stale = activeModifierFlags.subtracting(targetMods)
        guard !stale.isEmpty else { return }
        for (modFlag, modKeyCode) in RemoteShortcutRouter.modifierKeys.reversed() where stale.contains(modFlag) {
            activeModifierFlags.remove(modFlag)
            synthesizedTemporaryModifiers.remove(modFlag)
            postFlagsChanged(source: source, keyCode: modifierCodes.releaseCode(for: modKeyCode), flags: activeModifierFlags)
        }
    }

    private func postFlagsChanged(source: CGEventSource, keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        ev.type = .flagsChanged
        ev.flags = flags
        post(ev)
    }

    private func postMouseButton(
        source: CGEventSource,
        type: CGEventType,
        point: CGPoint,
        button: CGMouseButton,
        clickCount: UInt8,
        flags: CGEventFlags,
        number: UInt8? = nil
    ) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        if let number { ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number)) }
        lastMousePoint = point
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        ev.flags = flags
        post(ev)
    }

    static func postTagged(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: ARDConstants.injectedEventUserData)
        event.post(tap: .cghidEventTap)
    }
}

/// NSEvent.Phase 是位掩码，CGEvent 的滚动阶段和惯性阶段分别使用两套不同的值。
enum ScrollPhaseMapping {
    static func scroll(_ raw: UInt8) -> Int64 {
        let phase = NSEvent.Phase(rawValue: UInt(raw))
        if phase.contains(.cancelled) { return 8 }
        if phase.contains(.ended) { return 4 }
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) || phase.contains(.stationary) { return 2 }
        if phase.contains(.mayBegin) { return 128 }
        return 0
    }

    static func momentum(_ raw: UInt8) -> Int64 {
        let phase = NSEvent.Phase(rawValue: UInt(raw))
        if phase.contains(.ended) || phase.contains(.cancelled) { return 3 }
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) || phase.contains(.stationary) { return 2 }
        return 0
    }
}
