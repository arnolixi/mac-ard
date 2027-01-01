import Foundation
import XCTest
@testable import ARDCore

final class RemoteCursorTests: XCTestCase {
    private let interactive = StreamConfigRequest(tier: .lanReference, wantsEmbeddedCursor: true)
    private let legacy = StreamConfigRequest(tier: .lanReference)
    private let preview = StreamConfigRequest(tier: .wallPreview)

    private func plan(_ request: StreamConfigRequest) -> CapturePlan {
        CapturePlan(request: request, displayID: 41, logicalWidth: 2560, logicalHeight: 1440,
                    sourcePixelWidth: 5120, sourcePixelHeight: 2880)
    }

    func testNegotiatesCursorOnlyWithCapableInteractiveViewers() throws {
        for group in [[interactive], [interactive, preview], [preview, interactive],
                      [interactive, StreamConfigRequest(tier: .balanced5M, wantsEmbeddedCursor: true)]] {
            let merged = try XCTUnwrap(StreamConfigRequest.merged(group, forceKeyFrame: true))
            let active = plan(merged)
            XCTAssertTrue(active.includesCursor)
            XCTAssertEqual(active.width, 5120)
            XCTAssertEqual(active.height, 2880)
        }
        for group in [[legacy], [preview], [interactive, legacy], [legacy, interactive]] {
            let merged = try XCTUnwrap(StreamConfigRequest.merged(group, forceKeyFrame: false))
            XCTAssertFalse(plan(merged).includesCursor)
        }
        XCTAssertFalse(plan(legacy).canReuseCapture(from: plan(interactive)))
        XCTAssertFalse(plan(interactive).canReuseCapture(from: plan(legacy)))
    }

    func testLegacyConfigHasNoCursorOptInAndResubscriptionIsExplicit() throws {
        struct LegacyRequest: Decodable {
            let tier: StreamQualityTier
            let forceKeyFrame: Bool
        }
        let old = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("wantsEmbeddedCursor"))
        XCTAssertNil(try JSONDecoder().decode(StreamConfigRequest.self, from: old).wantsEmbeddedCursor)
        let new = try JSONEncoder().encode(interactive)
        XCTAssertEqual(try JSONDecoder().decode(LegacyRequest.self, from: new).tier, .lanReference)
        let envelope = try ControlEnvelope.streamConfig(interactive).encodeFrame()
        XCTAssertEqual(try ControlEnvelope.decode(from: envelope.payload), .streamConfig(interactive))
    }

    func testCursorAndKeyframeFlagsRemainIndependentOnBothVideoPaths() throws {
        for cursor in [false, true] {
            for key in [false, true] {
                let packet = VideoPacket(codec: .hevc, isKeyFrame: key, includesCursor: cursor,
                                         encodedWidth: 5120, encodedHeight: 2880,
                                         logicalWidth: 2560, logicalHeight: 1440, timestampUs: 42,
                                         parameterSets: key ? [Data([1]), Data([2]), Data([3])] : [],
                                         naluData: Data([4, 5, 6]))
                let payload = packet.serialize()
                XCTAssertEqual(payload[1] & 1, key ? 1 : 0)
                XCTAssertEqual(payload[1] & 2, cursor ? 2 : 0)
                let framed = packet.encodeDirectlyAsWireFrame()
                let tcp = try XCTUnwrap(WireFrameDecoder().feed(framed).first)
                XCTAssertEqual(tcp.payload, payload)
                XCTAssertEqual(VideoPacket.deserialize(tcp.payload), packet)
                XCTAssertEqual(VideoPacket.deserialize(framed.dropFirst(WireFrame.headerSize)), packet)
            }
        }
    }
}
