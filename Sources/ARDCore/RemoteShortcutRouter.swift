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

    public static func route(keyCode: UInt16, rawFlags: CGEventFlags) -> RemoteShortcutRoute {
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
        let sanitized = sanitizedModifiers(from: rawFlags, keyCode: keyCode)
        let isPaste = rawFlags.contains(.maskCommand) && keyCode == 9
        return .forwardToRemote(modifiers: sanitized.rawValue, triggersPasteboardCheck: isPaste)
    }

    public static func sanitizedModifiers(from raw: CGEventFlags, keyCode: UInt16? = nil) -> CGEventFlags {
        var cg = CGEventFlags()
        if raw.contains(.maskAlphaShift) { cg.insert(.maskAlphaShift) }
        if raw.contains(.maskShift) { cg.insert(.maskShift) }
        if raw.contains(.maskControl) { cg.insert(.maskControl) }
        if raw.contains(.maskAlternate) { cg.insert(.maskAlternate) }
        if raw.contains(.maskCommand) { cg.insert(.maskCommand) }

        let isArrow = keyCode.map { (123...126).contains($0) } ?? false
        if raw.contains(.maskNumericPad) || isArrow {
            cg.insert(.maskNumericPad)
        }
        if raw.contains(.maskSecondaryFn) || isArrow {
            cg.insert(.maskSecondaryFn)
        }
        return cg
    }
}
