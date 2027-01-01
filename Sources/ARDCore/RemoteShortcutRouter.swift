import CoreGraphics
import Foundation

/// 远控激活态下的键盘与系统快捷键路由策略：
/// 统一判定哪些组合键应吞掉本地响应直传远端（如 ⌘Tab、⌘`、⌃方向键、⌘Space、⌘W/M/H），哪些保留给本机系统。
public enum RemoteShortcutRoute: Equatable, Sendable {
    /// 紧急释放远控键鼠捕获（⌃⌥⌘Esc）
    case releaseControl
    /// 放行给本机系统处理（如 ⌘Q 退出本机 MacARD、⌃⌘F 切换本机全屏），放行前需清空已转发给远端的修饰键
    case passToLocalSystem
    /// 吞掉本地事件并转发给远程被控机（携带已补齐方向键硬件标志位的修饰掩码）
    case forwardToRemote(modifiers: UInt64, triggersPasteboardCheck: Bool)
}

public enum RemoteShortcutRouter {
    private static let primaryModifierMask: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand
    ]
    public static let functionKeyCode: UInt16 = 63
    public static let modifierKeys: [(flag: CGEventFlags, keyCode: UInt16)] = [
        (.maskCommand, 55), (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56),
        (.maskSecondaryFn, functionKeyCode)
    ]

    public static func route(keyCode: UInt16, rawFlags: CGEventFlags,
                             functionKeyDown: Bool = false) -> RemoteShortcutRoute {
        // 1. 紧急释放控制热键：Ctrl + Option + Cmd + Esc (keyCode 53)
        if keyCode == 53 && rawFlags.contains([.maskControl, .maskAlternate, .maskCommand]) {
            return .releaseControl
        }

        let primaryMods = rawFlags.intersection(primaryModifierMask)

        // 2. 仅保留 ⌘Q (退出本机客户端) 与 ⌃⌘F (切换本机远控窗口全屏) 给本地 macOS
        if (primaryMods == .maskCommand && keyCode == 12)
            || (primaryMods == [.maskControl, .maskCommand] && keyCode == 3) {
            return .passToLocalSystem
        }

        // 3. 其余按键与跨窗口/跨桌面系统热键（⌘Tab、⇧⌘Tab、⌘`、⌃←/→/↑/↓、⌘Space、⌘W/M/H 等）全部透传至远端
        let sanitized = sanitizedModifiers(from: rawFlags, keyCode: keyCode, functionKeyDown: functionKeyDown)
        let isPaste = rawFlags.contains(.maskCommand) && keyCode == 9
        return .forwardToRemote(modifiers: sanitized.rawValue, triggersPasteboardCheck: isPaste)
    }

    /// 只有 Fn/地球仪键自身的 flagsChanged 才能建立按下状态。方向键附带的 Fn 只属于那次按键。
    public static func heldModifiers(from raw: CGEventFlags, changedKeyCode: UInt16?,
                                     previous: CGEventFlags) -> CGEventFlags {
        let functionKeyDown = changedKeyCode == functionKeyCode || previous.contains(.maskSecondaryFn)
        return sanitizedModifiers(from: raw, functionKeyDown: functionKeyDown)
    }

    public static func sanitizedModifiers(from raw: CGEventFlags, keyCode: UInt16? = nil,
                                          functionKeyDown: Bool = false) -> CGEventFlags {
        var flags = raw.intersection(primaryModifierMask.union(.maskAlphaShift))
        if functionKeyDown && raw.contains(.maskSecondaryFn) { flags.insert(.maskSecondaryFn) }
        guard let keyCode else { return flags }
        switch keyCode {
        case 123...126: // 方向键，包括 Control + 方向键切换空间
            flags.insert([.maskNumericPad, .maskSecondaryFn])
        case 64, 79, 80, 90, 96...101, 103, 105...107, 109, 111, 113...122: // F1–F20、导航键
            flags.formUnion(raw.intersection([.maskSecondaryFn, .maskNumericPad]))
        case 65, 67, 69, 71, 75, 76, 78, 81...89, 91, 92, 95: // 数字小键盘
            flags.formUnion(raw.intersection(.maskNumericPad))
        default:
            break
        }
        return flags
    }
}

/// CGEvent 的聚合标志不区分左右修饰键，补发抬起事件时要沿用按下的键码。
public struct RemoteModifierCodes {
    private static let rightToLeft: [UInt16: UInt16] = [54: 55, 60: 56, 61: 58, 62: 59]
    private var codes: [UInt16: UInt16] = [:]

    public init() {}

    public mutating func record(changedKeyCode: UInt16, flags: CGEventFlags) {
        let primary = Self.rightToLeft[changedKeyCode] ?? changedKeyCode
        for (flag, code) in RemoteShortcutRouter.modifierKeys {
            if !flags.contains(flag) {
                codes[code] = nil
            } else if code == primary {
                codes[code] = changedKeyCode
            }
        }
    }

    public mutating func releaseCode(for primary: UInt16) -> UInt16 {
        codes.removeValue(forKey: primary) ?? primary
    }
}

/// 每个画布独立记录已发送的按下事件。拖动从黑边开始或窗口失焦后，忽略无对应按下的事件。
public struct ForwardedInputState {
    private var keys: Set<UInt16> = []
    private var mouseUps: Set<InputEventKind> = []
    private var otherButtons: Set<UInt8> = []
    private var modifierCodes = RemoteModifierCodes()
    public private(set) var modifiers = CGEventFlags()
    public private(set) var lastPoint: (x: Float, y: Float) = (0, 0)
    public var middleButtonDown: Bool { otherButtons.contains(2) }
    public func isButtonDown(_ button: UInt8) -> Bool {
        switch button {
        case 0: return mouseUps.contains(.leftMouseUp)
        case 1: return mouseUps.contains(.rightMouseUp)
        default: return otherButtons.contains(button)
        }
    }
    public var hasHeldInput: Bool {
        !keys.isEmpty || !mouseUps.isEmpty || !otherButtons.isEmpty || !modifiers.isEmpty
    }

    public init() {}

    public mutating func accept(_ packet: InputPacket) -> Bool {
        switch packet.kind {
        case .keyDown:
            keys.insert(packet.keyCode)
            return true
        case .keyUp:
            return keys.remove(packet.keyCode) != nil
        case .flagsChanged:
            modifiers = CGEventFlags(rawValue: packet.modifiers).subtracting(.maskAlphaShift)
            modifierCodes.record(changedKeyCode: packet.keyCode, flags: modifiers)
            return true
        case .leftMouseDown: mouseUps.insert(.leftMouseUp)
        case .rightMouseDown: mouseUps.insert(.rightMouseUp)
        case .otherMouseDown:
            guard (2...4).contains(packet.buttonNumber), otherButtons.insert(packet.buttonNumber).inserted else { return false }
        case .otherMouseUp:
            guard otherButtons.remove(packet.buttonNumber) != nil else { return false }
        case .otherMouseDrag:
            guard otherButtons.contains(packet.buttonNumber) else { return false }
        case .leftMouseUp, .rightMouseUp:
            guard mouseUps.remove(packet.kind) != nil else { return false }
        case .leftMouseDrag:
            guard mouseUps.contains(.leftMouseUp) else { return false }
        case .rightMouseDrag:
            guard mouseUps.contains(.rightMouseUp) else { return false }
        case .mouseMove: break
        case .scrollWheel: return true
        }
        lastPoint = (packet.normX, packet.normY)
        return true
    }

    public mutating func releaseAll() -> [InputPacket] {
        var packets = mouseUps.map {
            InputPacket(kind: $0, normX: lastPoint.x, normY: lastPoint.y, modifiers: modifiers.rawValue)
        }
        for button in otherButtons.sorted() {
            packets.append(InputPacket(kind: .otherMouseUp, normX: lastPoint.x, normY: lastPoint.y,
                                       modifiers: modifiers.rawValue, buttonNumber: button))
        }
        for code in keys {
            packets.append(InputPacket(kind: .keyUp, keyCode: code, modifiers: modifiers.rawValue))
        }
        var remaining = modifiers
        for (flag, primary) in RemoteShortcutRouter.modifierKeys where remaining.contains(flag) {
            remaining.remove(flag)
            packets.append(InputPacket(kind: .flagsChanged, keyCode: modifierCodes.releaseCode(for: primary),
                                       modifiers: remaining.rawValue))
        }
        self = ForwardedInputState()
        return packets
    }
}
