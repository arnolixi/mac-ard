import Foundation
import XCTest
@testable import ARDCore

final class ExtendedInputTests: XCTestCase {
    func testLegacyBytesAndOptInExtensions() throws {
        let legacy = InputPacket(kind: .otherMouseDown, normX: 0.2, normY: 0.3)
        XCTAssertEqual(legacy.serialize().count, 28)
        XCTAssertEqual(InputPacket.deserialize(legacy.serialize()), legacy)
        var button = InputPacket(kind: .otherMouseDrag, normX: 0.2, normY: 0.3, buttonNumber: 4)
        XCTAssertEqual(button.serialize().count, 31)
        button.feedbackID = 123
        XCTAssertEqual(button.serialize().count, 39)
        let wheel = InputPacket(kind: .scrollWheel, deltaX: -1, deltaY: 2, scrollPhase: 8, momentumPhase: 1)
        for event in [button, wheel] {
            XCTAssertEqual(InputPacket.deserialize(event.serialize()), event)
            XCTAssertNil(InputPacket.deserialize(event.serialize().dropLast()))
        }
        XCTAssertNil(InputPacket.deserialize(InputPacket(kind: .otherMouseDown, buttonNumber: 1).serialize()))
        XCTAssertNil(InputPacket.deserialize(InputPacket(kind: .mouseMove, normX: .nan).serialize()))
        let messages: [ControlEnvelope] = [
            .inputBusy(true), .inputBusy(false), .inputFeedback(id: 3, timestampUs: 123),
            .streamConfig(StreamConfigRequest(tier: .lanReference, wantsEmbeddedCursor: true, extendedInput: true))
        ]
        for message in messages {
            XCTAssertEqual(try ControlEnvelope.decode(from: message.encodeFrame().payload), message)
        }
    }

    func testIndependentSideButtonsAndLastPointOnFocusLoss() {
        var state = ForwardedInputState()
        XCTAssertFalse(state.accept(InputPacket(kind: .otherMouseDrag, buttonNumber: 4)))
        for button: UInt8 in 2...4 {
            XCTAssertTrue(state.accept(InputPacket(kind: .otherMouseDown, buttonNumber: button)))
            XCTAssertTrue(state.isButtonDown(button))
        }
        XCTAssertTrue(state.accept(InputPacket(kind: .otherMouseUp, buttonNumber: 3)))
        XCTAssertFalse(state.accept(InputPacket(kind: .otherMouseUp, buttonNumber: 3)))
        XCTAssertTrue(state.accept(InputPacket(kind: .otherMouseDrag, normX: 0.4, normY: 0.6, buttonNumber: 4)))
        let ups = state.releaseAll()
        XCTAssertEqual(ups.map(\.buttonNumber), [2, 4])
        XCTAssertTrue(ups.allSatisfy { $0.kind == .otherMouseUp && $0.normX == 0.4 && $0.normY == 0.6 })
        XCTAssertTrue(state.releaseAll().isEmpty)
        XCTAssertFalse(state.hasHeldInput)
    }

    func testDragCannotBeInterruptedByAnotherControllersClicksOrWheel() {
        let a = UUID(), b = UUID()
        var owner = RemoteInputOwner()
        var resets = 0
        func accept(_ kind: InputEventKind, _ client: UUID) -> Bool {
            owner.accept(InputPacket(kind: kind, modifiers: 0x100000), from: client) { resets += 1 }
        }
        XCTAssertTrue(accept(.leftMouseDown, a))
        for kind: InputEventKind in [.mouseMove, .scrollWheel, .flagsChanged, .keyDown, .otherMouseDown, .leftMouseDown, .rightMouseDown] {
            XCTAssertTrue(owner.isBusy(for: b))
            XCTAssertFalse(accept(kind, b))
            XCTAssertTrue(accept(.leftMouseDrag, a))
        }
        XCTAssertEqual(resets, 0)
        XCTAssertTrue(accept(.leftMouseUp, a))
        XCTAssertFalse(owner.isBusy(for: b))
        XCTAssertTrue(accept(.otherMouseDown, b))
        XCTAssertEqual(resets, 1)
        owner.release(b) { resets += 1 }
        XCTAssertFalse(owner.isBusy(for: a))
        XCTAssertTrue(accept(.scrollWheel, a))
    }
}
