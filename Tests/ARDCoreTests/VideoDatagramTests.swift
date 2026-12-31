import XCTest
@testable import ARDCore

final class VideoDatagramTests: XCTestCase {
    private let session = UUID()
    private let size = VideoDatagramCodec.fragmentBytes

    private func codec(
        id: UUID? = nil, passcode: String = "test-code", challenge: String = "test-challenge", client: String = "test-client"
    ) -> VideoDatagramCodec {
        VideoDatagramCodec(sessionID: id ?? session, passcode: passcode, challenge: challenge, clientID: client)
    }

    func testProbeAndAckVerifyFullPathInTheirOwnDirection() throws {
        let controller = codec()
        let agent = codec()
        let probe = try XCTUnwrap(controller.seal(.probe(1)))
        let ack = try XCTUnwrap(agent.seal(.probeAck(1)))
        let fragment = VideoDatagram.fragment(
            sequence: 1, index: 0, totalBytes: size, payload: Data(repeating: 7, count: size)
        )
        let video = try XCTUnwrap(agent.seal(fragment))
        XCTAssertEqual(video.count, VideoDatagramCodec.maxDatagramBytes)
        XCTAssertEqual(probe.count, video.count)
        XCTAssertEqual(ack.count, probe.count)
        XCTAssertEqual(agent.open(probe, from: .controller), .probe(1))
        XCTAssertEqual(controller.open(ack, from: .agent), .probeAck(1))
        XCTAssertEqual(controller.open(video, from: .agent), fragment)
        XCTAssertNil(controller.open(probe, from: .agent))
        XCTAssertNil(agent.open(ack, from: .controller))
        XCTAssertNil(agent.open(video, from: .controller))
    }

    func testShortFinalFragmentsAndNonzeroDataStartIndex() throws {
        let codec = codec()
        for total in [1, size + 1, size * 3, VideoDatagramCodec.maxFrameBytes] {
            let index = (total - 1) / size
            let count = total - index * size
            let fragment = VideoDatagram.fragment(
                sequence: UInt64.max, index: index, totalBytes: total, payload: Data(repeating: 0xAB, count: count)
            )
            let packet = try XCTUnwrap(codec.seal(fragment))
            XCTAssertEqual(packet.count, VideoDatagramCodec.maxDatagramBytes - size + count)
            let slice = (Data([0, 1, 2]) + packet).dropFirst(3)
            XCTAssertEqual(VideoDatagramCodec.sessionID(in: slice), session)
            XCTAssertEqual(codec.open(slice), fragment)
        }
    }

    func testSessionBindingAndAuthentication() throws {
        let message = VideoDatagram.probe(42)
        let packet = try XCTUnwrap(codec().seal(message))
        XCTAssertNotEqual(packet, try XCTUnwrap(codec().seal(message)))
        XCTAssertNil(codec(id: UUID()).open(packet))
        XCTAssertNil(codec(passcode: "different").open(packet))
        XCTAssertNil(codec(challenge: "different").open(packet))
        XCTAssertNil(codec(client: "different").open(packet))
        for index in [0, 20, 21, 37, 54, packet.count - 1] {
            var altered = packet
            altered[index] ^= 1
            if index <= 20 { XCTAssertNil(VideoDatagramCodec.sessionID(in: altered)) }
            XCTAssertNil(codec().open(altered))
        }
        for data in [Data(), packet.prefix(37), packet.dropLast(), packet + Data([1])] {
            XCTAssertNil(codec().open(data))
        }
    }

    func testInvalidFragmentBoundsAndSequenceNumbers() {
        let codec = codec()
        let payload = Data(repeating: 0xFF, count: size)
        let invalid: [VideoDatagram] = [
            .probe(0), .probeAck(0),
            .fragment(sequence: 0, index: 0, totalBytes: size, payload: payload),
            .fragment(sequence: 1, index: -1, totalBytes: size, payload: payload),
            .fragment(sequence: 1, index: Int.max, totalBytes: size, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: 0, payload: Data()),
            .fragment(sequence: 1, index: 0, totalBytes: VideoDatagramCodec.maxFrameBytes + 1, payload: payload),
            .fragment(sequence: 1, index: 1, totalBytes: size, payload: Data()),
            .fragment(sequence: 1, index: 0, totalBytes: size + 1, payload: payload.dropLast()),
            .fragment(sequence: 1, index: 1, totalBytes: size + 1, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: size + 1, payload: payload + Data([0]))
        ]
        for datagram in invalid { XCTAssertNil(codec.seal(datagram)) }
    }
}
