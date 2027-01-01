import CoreGraphics
import XCTest
@testable import ARDCore

final class RemoteShortcutRouterTests: XCTestCase {
    func testFocusLossReleasesDragBeforeKeysAtLastForwardedPosition() {
        var state = ForwardedInputState()
        let shift = CGEventFlags.maskShift.rawValue
        XCTAssertTrue(state.accept(InputPacket(kind: .flagsChanged, keyCode: 60, modifiers: shift)))
        XCTAssertTrue(state.accept(InputPacket(kind: .keyDown, keyCode: 2, modifiers: shift)))
        XCTAssertTrue(state.accept(InputPacket(kind: .leftMouseDown, normX: 0.1, normY: 0.2, modifiers: shift)))
        XCTAssertTrue(state.accept(InputPacket(kind: .leftMouseDrag, normX: 0.6, normY: 0.8, modifiers: shift)))
        XCTAssertEqual(state.releaseAll(), [
            InputPacket(kind: .leftMouseUp, normX: 0.6, normY: 0.8, modifiers: shift),
            InputPacket(kind: .keyUp, keyCode: 2, modifiers: shift),
            InputPacket(kind: .flagsChanged, keyCode: 60)
        ])
        XCTAssertTrue(state.releaseAll().isEmpty)
        XCTAssertFalse(state.accept(InputPacket(kind: .leftMouseUp)))
        XCTAssertFalse(state.accept(InputPacket(kind: .keyUp, keyCode: 2)))
    }

    func testIgnoreDragFromOutsideAndTrackMiddleButton() {
        var state = ForwardedInputState()
        XCTAssertFalse(state.accept(InputPacket(kind: .leftMouseDrag)))
        XCTAssertFalse(state.accept(InputPacket(kind: .rightMouseDrag)))
        XCTAssertFalse(state.accept(InputPacket(kind: .otherMouseUp)))
        XCTAssertTrue(state.accept(InputPacket(kind: .otherMouseDown)))
        XCTAssertTrue(state.middleButtonDown)
        XCTAssertTrue(state.accept(InputPacket(kind: .mouseMove, normX: 0.1, normY: 0.8)))
        XCTAssertEqual(state.releaseAll(), [InputPacket(kind: .otherMouseUp, normX: 0.1, normY: 0.8)])
        XCTAssertFalse(state.middleButtonDown)
        XCTAssertTrue(state.accept(InputPacket(kind: .rightMouseDown)))
        XCTAssertTrue(state.accept(InputPacket(kind: .rightMouseDrag)))
        XCTAssertTrue(state.accept(InputPacket(kind: .rightMouseUp)))
        XCTAssertTrue(state.releaseAll().isEmpty)
    }

    func testReleaseAllBalancesFunctionAndRightModifiersWithoutExtraRepeatUps() {
        var state = ForwardedInputState()
        let command = CGEventFlags.maskCommand
        let chord = command.union(.maskSecondaryFn)
        XCTAssertTrue(state.accept(InputPacket(kind: .flagsChanged, keyCode: 54, modifiers: command.rawValue)))
        XCTAssertTrue(state.accept(InputPacket(kind: .flagsChanged, keyCode: 63, modifiers: chord.rawValue)))
        for _ in 0..<3 {
            XCTAssertTrue(state.accept(InputPacket(kind: .keyDown, keyCode: 2, modifiers: chord.rawValue)))
        }
        XCTAssertEqual(state.releaseAll(), [
            InputPacket(kind: .keyUp, keyCode: 2, modifiers: chord.rawValue),
            InputPacket(kind: .flagsChanged, keyCode: 54, modifiers: CGEventFlags.maskSecondaryFn.rawValue),
            InputPacket(kind: .flagsChanged, keyCode: 63)
        ])
        XCTAssertTrue(state.modifiers.isEmpty)
    }

    func testLettersIgnoreOrphanedFunctionAndKeypadFlags() {
        let stray: CGEventFlags = [.maskSecondaryFn, .maskNumericPad]
        for mods: CGEventFlags in [[], .maskShift, .maskAlphaShift, .maskCommand, [.maskControl, .maskAlternate]] {
            for code: UInt16 in [2, 46, 0, 38] { // D、M、A、J
                XCTAssertEqual(
                    RemoteShortcutRouter.route(keyCode: code, rawFlags: mods.union(stray)),
                    .forwardToRemote(modifiers: mods.rawValue, triggersPasteboardCheck: false)
                )
            }
        }
    }

    func testArrowThenDDoesNotStartDictationEvenForLegacyPackets() throws {
        let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
        let stale: CGEventFlags = [.maskSecondaryFn, .maskNumericPad]
        var held: CGEventFlags = []
        for kind in [InputEventKind.keyDown, .keyUp] {
            let arrow = InputPacket(kind: kind, keyCode: 123, modifiers: arrowFlags.rawValue)
            held = RemoteShortcutRouter.heldModifiers(from: CGEventFlags(rawValue: arrow.modifiers),
                                                       changedKeyCode: nil, previous: held)
            XCTAssertEqual(held, .maskControl)
        }
        for kind in [InputEventKind.keyDown, .keyUp] {
            let packet = InputPacket(kind: kind, keyCode: 2, modifiers: stale.rawValue)
            let remote = try XCTUnwrap(InputPacket.deserialize(packet.serialize()))
            let raw = CGEventFlags(rawValue: remote.modifiers)
            held = RemoteShortcutRouter.heldModifiers(from: raw, changedKeyCode: nil, previous: held)
            XCTAssertTrue(held.isEmpty)
            XCTAssertTrue(RemoteShortcutRouter.sanitizedModifiers(
                from: raw, keyCode: remote.keyCode, functionKeyDown: held.contains(.maskSecondaryFn)
            ).isEmpty)
        }
    }

    func testExplicitFunctionChordAndRelease() {
        let fn: CGEventFlags = .maskSecondaryFn
        let pressed = RemoteShortcutRouter.heldModifiers(from: fn, changedKeyCode: 63, previous: [])
        XCTAssertEqual(pressed, fn)
        XCTAssertEqual(RemoteShortcutRouter.route(keyCode: 2, rawFlags: fn, functionKeyDown: pressed.contains(fn)),
                       .forwardToRemote(modifiers: fn.rawValue, triggersPasteboardCheck: false))
        XCTAssertTrue(RemoteShortcutRouter.heldModifiers(from: [], changedKeyCode: 63, previous: pressed).isEmpty)
        XCTAssertTrue(RemoteShortcutRouter.heldModifiers(from: [], changedKeyCode: nil, previous: pressed).isEmpty)
        XCTAssertEqual(RemoteShortcutRouter.heldModifiers(from: [fn, .maskShift], changedKeyCode: 56, previous: []), .maskShift)
        XCTAssertTrue(RemoteShortcutRouter.modifierKeys.contains { $0.flag == fn && $0.keyCode == 63 })
    }

    func testInputSourceShortcutFunctionAndKeypadKeys() {
        XCTAssertEqual(RemoteShortcutRouter.route(keyCode: 49, rawFlags: [.maskControl, .maskSecondaryFn]),
                       .forwardToRemote(modifiers: CGEventFlags.maskControl.rawValue, triggersPasteboardCheck: false))
        XCTAssertEqual(RemoteShortcutRouter.sanitizedModifiers(from: .maskSecondaryFn, keyCode: 122), .maskSecondaryFn)
        XCTAssertEqual(RemoteShortcutRouter.sanitizedModifiers(from: .maskSecondaryFn, keyCode: 117), .maskSecondaryFn)
        XCTAssertEqual(RemoteShortcutRouter.sanitizedModifiers(from: [.maskNumericPad, .maskSecondaryFn], keyCode: 83),
                       .maskNumericPad)
    }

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
