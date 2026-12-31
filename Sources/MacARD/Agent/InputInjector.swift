import AppKit
import ARDCore
import CoreGraphics
import Foundation

/// 将控制端传来的紧凑二进制 InputPacket 精准还原为 macOS 全局 HID 事件（天然兼容多显示器与 4K->2K HiDPI 逻辑坐标）
public final class InputInjector {
    /// 当检测到远程触发了 Cmd+C / Cmd+X 复制剪切动作时通知剪贴板引擎立即检查同步
    public var onCopyShortcutTriggered: (() -> Void)?

    private let queue = DispatchQueue(label: "com.macard.input.injector", qos: .userInteractive)
    private var leftButtonDown = false
    private var rightButtonDown = false

    public init() {}

    public func inject(_ packet: InputPacket, targetDisplayID: UInt32?) {
        queue.async { [weak self] in
            self?.performInjection(packet, displayID: targetDisplayID)
        }
    }

    private func performInjection(_ packet: InputPacket, displayID: UInt32?) {
        guard AXIsProcessTrusted() else { return }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        let bounds = DisplayHiDPIManager.shared.logicalBounds(for: displayID)
        let x = bounds.minX + CGFloat(min(1.0, max(0.0, packet.normX))) * max(1.0, bounds.width - 1.0)
        let y = bounds.minY + CGFloat(min(1.0, max(0.0, packet.normY))) * max(1.0, bounds.height - 1.0)
        let point = CGPoint(x: x, y: y)
        let flags = CGEventFlags(rawValue: packet.modifiers)

        switch packet.kind {
        case .mouseMove:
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
                if flags.rawValue != 0 { ev.flags = flags }
                ev.post(tap: .cghidEventTap)
            }

        case .leftMouseDown:
            leftButtonDown = true
            postMouseButton(source: source, type: .leftMouseDown, point: point, button: .left, clickCount: packet.clickCount, flags: flags)

        case .leftMouseUp:
            leftButtonDown = false
            postMouseButton(source: source, type: .leftMouseUp, point: point, button: .left, clickCount: packet.clickCount, flags: flags)

        case .leftMouseDrag:
            leftButtonDown = true
            postMouseButton(source: source, type: .leftMouseDragged, point: point, button: .left, clickCount: 1, flags: flags)

        case .rightMouseDown:
            rightButtonDown = true
            postMouseButton(source: source, type: .rightMouseDown, point: point, button: .right, clickCount: packet.clickCount, flags: flags)

        case .rightMouseUp:
            rightButtonDown = false
            postMouseButton(source: source, type: .rightMouseUp, point: point, button: .right, clickCount: packet.clickCount, flags: flags)

        case .rightMouseDrag:
            rightButtonDown = true
            postMouseButton(source: source, type: .rightMouseDragged, point: point, button: .right, clickCount: 1, flags: flags)

        case .otherMouseDown:
            postMouseButton(source: source, type: .otherMouseDown, point: point, button: .center, clickCount: packet.clickCount, flags: flags)

        case .otherMouseUp:
            postMouseButton(source: source, type: .otherMouseUp, point: point, button: .center, clickCount: packet.clickCount, flags: flags)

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
                ev.post(tap: .cghidEventTap)
            }

        case .keyDown:
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(packet.keyCode), keyDown: true) {
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
            // Cmd+C (keyCode 8) 或 Cmd+X (keyCode 7)：延迟 90ms 触发剪贴板即时捕获回传
            if flags.contains(.maskCommand) && (packet.keyCode == 8 || packet.keyCode == 7) {
                let cb = onCopyShortcutTriggered
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                    cb?()
                }
            }

        case .keyUp:
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(packet.keyCode), keyDown: false) {
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }

        case .flagsChanged:
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(packet.keyCode), keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
        }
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
        if flags.rawValue != 0 {
            ev.flags = flags
        }
        ev.post(tap: .cghidEventTap)
    }
}
