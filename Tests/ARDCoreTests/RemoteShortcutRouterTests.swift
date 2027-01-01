import CoreGraphics
import XCTest
@testable import ARDCore

final class RemoteShortcutRouterTests: XCTestCase {
    func testWindowAndAppSwitchingShortcutsForwardToRemote() {
        // ⌘Tab (48), ⇧⌘Tab (48), ⌘` (50), ⌘Space (49), ⌘W (13), ⌘M (46), ⌘H (4)
        let forwardedCases: [(UInt16, CGEventFlags)] = [
            (48, .maskCommand),
            (48, [.maskCommand, .maskShift]),
            (50, .maskCommand),
            (50, [.maskCommand, .maskShift]),
            (49, .maskCommand),
            (13, .maskCommand),
            (46, .maskCommand),
            (4, .maskCommand)
        ]

        for (keyCode, flags) in forwardedCases {
            let route = RemoteShortcutRouter.route(keyCode: keyCode, rawFlags: flags)
            XCTAssertEqual(
                route,
                .forwardToRemote(modifiers: flags.rawValue, triggersPasteboardCheck: false),
                "快捷键 keyCode=\(keyCode) 应透传至远程桌面而非由本地拦截"
            )
        }
    }

    func testControlArrowSpaceSwitchingPreservesHardwareArrowBits() {
        for arrowKeyCode: UInt16 in [123, 124, 125, 126] {
            let route = RemoteShortcutRouter.route(keyCode: arrowKeyCode, rawFlags: .maskControl)
            let expectedFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
            XCTAssertEqual(
                route,
                .forwardToRemote(modifiers: expectedFlags.rawValue, triggersPasteboardCheck: false)
            )
        }
    }

    func testEmergencyEscapeAndLocalReservedShortcuts() {
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 53, rawFlags: [.maskControl, .maskAlternate, .maskCommand]),
            .releaseControl
        )
        // ⌘Q 退出本机客户端，但 ⌃⌘Q (锁屏) 应转发给远程被控机
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 12, rawFlags: .maskCommand),
            .passToLocalSystem
        )
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 12, rawFlags: [.maskControl, .maskCommand]),
            .forwardToRemote(modifiers: CGEventFlags([.maskControl, .maskCommand]).rawValue, triggersPasteboardCheck: false)
        )
        // ⌃⌘F 切换本机全屏，但普通 ⌘F (查找) 应转发给远程应用
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 3, rawFlags: [.maskControl, .maskCommand]),
            .passToLocalSystem
        )
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 3, rawFlags: .maskCommand),
            .forwardToRemote(modifiers: CGEventFlags.maskCommand.rawValue, triggersPasteboardCheck: false)
        )
        // ⌘V 触发本地剪贴板主动增量检查
        XCTAssertEqual(
            RemoteShortcutRouter.route(keyCode: 9, rawFlags: .maskCommand),
            .forwardToRemote(modifiers: CGEventFlags.maskCommand.rawValue, triggersPasteboardCheck: true)
        )
    }
}
