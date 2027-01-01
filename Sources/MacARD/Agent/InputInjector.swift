import AppKit
import ARDCore
import CoreGraphics
import Foundation

/// 将控制端传来的紧凑二进制 InputPacket 精准还原为 macOS 全局 HID 事件
/// - 双向修饰键自愈对齐：每次按键或鼠标点击自动对比并释放远端残留但主控端已松开的修饰键，根治 Control/Command 粘连导致 d/m 等字母无法输入
/// - 单键按下表 + Autorepeat 硬件标记 + 超时卡键自动解锁 + 会话断开全量重置 CGEventSource，无需重启被控程序即可 100% 自愈
public final class InputInjector {
    public var onCopyShortcutTriggered: (() -> Void)?

    private static let modifierFlagMask: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift
    ]
    private static let modifierKeyMap: [(flag: CGEventFlags, keyCode: CGKeyCode)] = [
        (.maskCommand, 55),
        (.maskControl, 59),
        (.maskAlternate, 58),
        (.maskShift, 56)
    ]

    private let queue = DispatchQueue(label: "com.macard.input.injector", qos: .userInteractive)
    private var persistentSource = CGEventSource(stateID: .hidSystemState)
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var activeModifierFlags = CGEventFlags()
    private var synthesizedTemporaryModifiers = CGEventFlags()
    private var pressedKeyTimestamps: [CGKeyCode: TimeInterval] = [:]
    private var stuckKeyWatchdogWorkItem: DispatchWorkItem?

    public init() {}

    public func inject(_ packet: InputPacket, targetDisplayID: UInt32?) {
        queue.async { [weak self] in
            self?.performInjection(packet, displayID: targetDisplayID)
        }
    }

    /// 控制端断开连接或退回待机时调用：释放所有残留按键/修饰键/鼠标状态并重建 CGEventSource
    public func resetAllInputState() {
        queue.async { [weak self] in
            self?.performFullStateResetOnQueue()
        }
    }

    private func performFullStateResetOnQueue() {
        stuckKeyWatchdogWorkItem?.cancel()
        stuckKeyWatchdogWorkItem = nil

        if AXIsProcessTrusted(), let source = persistentSource ?? CGEventSource(stateID: .hidSystemState) {
            for keyCode in pressedKeyTimestamps.keys {
                if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    up.flags = []
                    postTagged(up)
                }
            }
            if !activeModifierFlags.isEmpty {
                var remaining = activeModifierFlags
                for (modFlag, modKeyCode) in Self.modifierKeyMap.reversed() where remaining.contains(modFlag) {
                    remaining.remove(modFlag)
                    postFlagsChanged(source: source, keyCode: modKeyCode, flags: remaining)
                }
            }
            if leftButtonDown {
                let loc = NSEvent.mouseLocation
                postMouseButton(source: source, type: .leftMouseUp, point: loc, button: .left, clickCount: 1, flags: [])
            }
            if rightButtonDown {
                let loc = NSEvent.mouseLocation
                postMouseButton(source: source, type: .rightMouseUp, point: loc, button: .right, clickCount: 1, flags: [])
            }
        }

        pressedKeyTimestamps.removeAll()
        activeModifierFlags = []
        synthesizedTemporaryModifiers = []
        leftButtonDown = false
        rightButtonDown = false
        // 重建全新的 CGEventSource，彻底清除内核中可能残留的任何按键状态位图
        persistentSource = CGEventSource(stateID: .hidSystemState)
    }

    private func performInjection(_ packet: InputPacket, displayID: UInt32?) {
        guard AXIsProcessTrusted() else { return }
        if persistentSource == nil {
            persistentSource = CGEventSource(stateID: .hidSystemState)
        }
        guard let source = persistentSource else { return }

        let bounds = DisplayHiDPIManager.shared.logicalBounds(for: displayID)
        let x = bounds.minX + CGFloat(min(1.0, max(0.0, packet.normX))) * max(1.0, bounds.width - 1.0)
        let y = bounds.minY + CGFloat(min(1.0, max(0.0, packet.normY))) * max(1.0, bounds.height - 1.0)
        let point = CGPoint(x: x, y: y)
        var flags = CGEventFlags(rawValue: packet.modifiers)
        let packetBaseMods = flags.intersection(Self.modifierFlagMask)

        switch packet.kind {
        case .mouseMove:
            if !leftButtonDown && !rightButtonDown {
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
            } else {
                eventType = .mouseMoved
                button = .left
            }
            if let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: point, mouseButton: button) {
                ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(packetBaseMods)
                postTagged(ev)
            }

        case .leftMouseDown:
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
            leftButtonDown = true
            postMouseButton(source: source, type: .leftMouseDown, point: point, button: .left, clickCount: packet.clickCount, flags: packetBaseMods)

        case .leftMouseUp:
            leftButtonDown = false
            postMouseButton(source: source, type: .leftMouseUp, point: point, button: .left, clickCount: packet.clickCount, flags: packetBaseMods)

        case .leftMouseDrag:
            leftButtonDown = true
            postMouseButton(source: source, type: .leftMouseDragged, point: point, button: .left, clickCount: 1, flags: packetBaseMods)

        case .rightMouseDown:
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)
            rightButtonDown = true
            postMouseButton(source: source, type: .rightMouseDown, point: point, button: .right, clickCount: packet.clickCount, flags: packetBaseMods)

        case .rightMouseUp:
            rightButtonDown = false
            postMouseButton(source: source, type: .rightMouseUp, point: point, button: .right, clickCount: packet.clickCount, flags: packetBaseMods)

        case .rightMouseDrag:
            rightButtonDown = true
            postMouseButton(source: source, type: .rightMouseDragged, point: point, button: .right, clickCount: 1, flags: packetBaseMods)

        case .otherMouseDown:
            postMouseButton(source: source, type: .otherMouseDown, point: point, button: .center, clickCount: packet.clickCount, flags: packetBaseMods)

        case .otherMouseUp:
            postMouseButton(source: source, type: .otherMouseUp, point: point, button: .center, clickCount: packet.clickCount, flags: packetBaseMods)

        case .scrollWheel:
            let dy = Int32(packet.deltaY.rounded())
            let dx = Int32(packet.deltaX.rounded())
            guard dx != 0 || dy != 0 else { return }
            if let ev = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(packetBaseMods)
                postTagged(ev)
            }

        case .keyDown:
            let cgKey = CGKeyCode(packet.keyCode)
            let isArrowKey = (123...126).contains(packet.keyCode)
            if isArrowKey {
                flags.insert([.maskNumericPad, .maskSecondaryFn])
            }

            // 1. 先清理远端残留但当前按键包已不携带的粘连修饰键（根治 Control/Command 粘连导致 d/m 被当成快捷键吞掉）
            reconcileStaleModifiers(source: source, targetMods: packetBaseMods)

            // 2. 若快捷动作只发来带修饰位的主键，自动补齐缺失修饰键按下态并在 keyUp 时归还
            for (modFlag, modKeyCode) in Self.modifierKeyMap where packetBaseMods.contains(modFlag) && !activeModifierFlags.contains(modFlag) {
                activeModifierFlags.insert(modFlag)
                synthesizedTemporaryModifiers.insert(modFlag)
                postFlagsChanged(source: source, keyCode: modKeyCode, flags: activeModifierFlags)
            }

            // 3. 检测单键重复或历史遗漏 keyUp 卡死：
            //    - < 0.6s 内连续 keyDown 标记为标准硬件长按连发 (keyboardEventAutorepeat = 1)
            //    - >= 0.6s 仍未收到 keyUp 说明上次抬起事件丢失，先补发一次 keyUp 解锁内核按键位再按下
            let now = ProcessInfo.processInfo.systemUptime
            var isAutorepeat = false
            if let previousDown = pressedKeyTimestamps[cgKey] {
                if now - previousDown < 0.60 {
                    isAutorepeat = true
                } else if let unlockUp = CGEvent(keyboardEventSource: source, virtualKey: cgKey, keyDown: false) {
                    unlockUp.flags = unlockUp.flags.subtracting(Self.modifierFlagMask).union(flags)
                    postTagged(unlockUp)
                }
            }
            pressedKeyTimestamps[cgKey] = now

            if let ev = CGEvent(keyboardEventSource: source, virtualKey: cgKey, keyDown: true) {
                ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(flags)
                if isAutorepeat {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                }
                postTagged(ev)
            }

            scheduleStuckKeyWatchdog()

            if flags.contains(.maskCommand) && (packet.keyCode == 8 || packet.keyCode == 7) {
                let cb = onCopyShortcutTriggered
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                    cb?()
                }
            }

        case .keyUp:
            let cgKey = CGKeyCode(packet.keyCode)
            pressedKeyTimestamps.removeValue(forKey: cgKey)
            let isArrowKey = (123...126).contains(packet.keyCode)
            if isArrowKey {
                flags.insert([.maskNumericPad, .maskSecondaryFn])
            }

            if let ev = CGEvent(keyboardEventSource: source, virtualKey: cgKey, keyDown: false) {
                ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(flags)
                postTagged(ev)
            }

            if !synthesizedTemporaryModifiers.isEmpty {
                let temp = synthesizedTemporaryModifiers
                synthesizedTemporaryModifiers = []
                for (modFlag, modKeyCode) in Self.modifierKeyMap.reversed() where temp.contains(modFlag) {
                    activeModifierFlags.remove(modFlag)
                    postFlagsChanged(source: source, keyCode: modKeyCode, flags: activeModifierFlags)
                }
            }

            if pressedKeyTimestamps.isEmpty {
                stuckKeyWatchdogWorkItem?.cancel()
                stuckKeyWatchdogWorkItem = nil
            }

        case .flagsChanged:
            let cleanMods = flags.intersection(Self.modifierFlagMask)
            synthesizedTemporaryModifiers.subtract(cleanMods)
            activeModifierFlags = cleanMods
            postFlagsChanged(source: source, keyCode: CGKeyCode(packet.keyCode), flags: cleanMods)
        }
    }

    /// 对比并释放 activeModifierFlags 中存在、但当前新事件已不再携带的残留修饰键
    private func reconcileStaleModifiers(source: CGEventSource, targetMods: CGEventFlags) {
        let stale = activeModifierFlags.subtracting(targetMods)
        guard !stale.isEmpty else { return }
        for (modFlag, modKeyCode) in Self.modifierKeyMap.reversed() where stale.contains(modFlag) {
            activeModifierFlags.remove(modFlag)
            synthesizedTemporaryModifiers.remove(modFlag)
            postFlagsChanged(source: source, keyCode: modKeyCode, flags: activeModifierFlags)
        }
    }

    /// 若键盘停止输入超过 1.2 秒仍有普通按键未收到 keyUp（如主控端断网/切焦点瞬时丢包），自动补发 keyUp 防止卡键
    private func scheduleStuckKeyWatchdog() {
        stuckKeyWatchdogWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pressedKeyTimestamps.isEmpty else { return }
            guard let source = self.persistentSource else {
                self.pressedKeyTimestamps.removeAll()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            for (keyCode, downTime) in self.pressedKeyTimestamps where now - downTime >= 1.15 {
                self.pressedKeyTimestamps.removeValue(forKey: keyCode)
                if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    up.flags = up.flags.subtracting(Self.modifierFlagMask).union(self.activeModifierFlags)
                    self.postTagged(up)
                }
            }
            if !self.pressedKeyTimestamps.isEmpty {
                self.scheduleStuckKeyWatchdog()
            }
        }
        stuckKeyWatchdogWorkItem = work
        queue.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func postFlagsChanged(source: CGEventSource, keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        ev.type = .flagsChanged
        ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(flags)
        postTagged(ev)
    }

    private func postMouseButton(
        source: CGEventSource,
        type: CGEventType,
        point: CGPoint,
        button: CGMouseButton,
        clickCount: UInt8,
        flags: CGEventFlags
    ) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        ev.flags = ev.flags.subtracting(Self.modifierFlagMask).union(flags)
        postTagged(ev)
    }

    private func postTagged(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: ARDConstants.injectedEventUserData)
        event.post(tap: .cghidEventTap)
    }
}
