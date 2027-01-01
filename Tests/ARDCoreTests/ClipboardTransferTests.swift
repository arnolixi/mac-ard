import Foundation
import XCTest
@testable import ARDCore

final class ClipboardTransferTests: XCTestCase {
    private let queue = DispatchQueue(label: "clipboard.tests")
    private func image(_ count: Int) -> ClipboardSyncMessage {
        let data = Data(repeating: 0x42, count: count)
        return ClipboardSyncMessage(kind: .pngImage, contentHash: AuthCrypto.shortHash(data), imagePNGData: data)
    }

    func testFullSizePictureAllowsControlFramesAndWaitsForApplication() throws {
        var sent: [ClipboardChunk] = []
        var result: Bool?
        var complete: ((Bool) -> Void)?
        let message = image(ARDConstants.maxAutoClipboardBytes)
        let sender = ClipboardTransfer(queue: queue) {
            if case .clipboardChunk(let part) = $0 { sent.append(part) }
        }
        let receiver = ClipboardTransfer(queue: queue) {
            guard case let .clipboardAck(id, offset, ok) = $0 else { return XCTFail() }
            sender.acknowledge(id: id, nextOffset: offset, accepted: ok)
        }
        try queue.sync {
            sender.send(message)
            sender.send(message) { result = $0 }
            var count = 0
            while !sent.isEmpty {
                XCTAssertLessThanOrEqual(sent.count, 4)
                let chunk = sent.removeFirst()
                let frame = try ControlEnvelope.clipboardChunk(chunk).encodeFrame()
                XCTAssertLessThan(frame.payload.count, 17_000)
                XCTAssertEqual(try ControlEnvelope.decode(from: frame.payload), .clipboardChunk(chunk))
                receiver.receive(chunk) { actual, _, apply in
                    XCTAssertNil(complete)
                    XCTAssertEqual(actual, message)
                    complete = apply
                }
                count += 1
            }
            XCTAssertEqual(count, 123)
            XCTAssertNil(result)
            XCTAssertNotNil(complete)
            complete?(true)
        }
        queue.sync { XCTAssertEqual(result, true) }
    }

    func testWriteFailureAndStaleReceiptDoNotAuthorizePaste() {
        var chunks: [ClipboardChunk] = []
        var results: [Bool] = []
        let sender = ClipboardTransfer(queue: queue) {
            if case .clipboardChunk(let part) = $0 { chunks.append(part) }
        }
        queue.sync {
            sender.send(image(5)) { results.append($0) }
            sender.send(image(6)) { results.append($0) }
            sender.acknowledge(id: chunks[0].id, nextOffset: 5, accepted: false)
            sender.acknowledge(id: chunks[0].id, nextOffset: 5, accepted: true)
            XCTAssertEqual(results, [false])
            sender.reset()
            sender.acknowledge(id: chunks[1].id, nextOffset: 6, accepted: true)
            XCTAssertEqual(results, [false, false])
        }
    }

    func testDisableSuppressesQueuedWriteAndIgnoresLateCompletion() {
        var receipt: ControlEnvelope?
        let receiver = ClipboardTransfer(queue: queue) { receipt = $0 }
        queue.sync {
            let chunk = ClipboardChunk(id: UUID(), kind: .plainText, total: 3, offset: 0, data: Data("字".utf8))
            receiver.receive(chunk) { msg, lifetime, complete in
                XCTAssertEqual(msg.textValue, "字")
                receiver.reset()
                XCTAssertTrue(lifetime.isCancelled)
                complete(true)
            }
        }
        queue.sync { XCTAssertNil(receipt) }
    }

    func testRejectsInvalidLengthOrderEncodingAndOversize() {
        let id = UUID()
        var rejected = 0
        let receiver = ClipboardTransfer(queue: queue) {
            if case .clipboardAck(_, _, false) = $0 { rejected += 1 }
        }
        queue.sync {
            for (total, offset) in [(2,1), (0,0), (1,0), (1_500_001,0)] {
                receiver.receive(ClipboardChunk(id: id, kind: .plainText, total: total, offset: offset, data: Data([0xff]))) {
                    _, _, _ in XCTFail("不完整的内容不能写入剪贴板")
                }
            }
            XCTAssertEqual(rejected, 4)
            receiver.send(image(1_500_001)) { XCTAssertFalse($0) }
        }
    }

    func testLegacySubscriptionAndNewControlMessagesRoundTrip() throws {
        var request = StreamConfigRequest(tier: .balanced5M)
        let legacy = try JSONEncoder().encode(request)
        XCTAssertNil(try JSONDecoder().decode(StreamConfigRequest.self, from: legacy).clipboardSyncEnabled)
        request.clipboardSyncEnabled = false
        let id = UUID()
        let messages: [ControlEnvelope] = [
            .streamConfig(request), .inputTarget(ready: false, message: "目标已改变"),
            .receivedKeyFrame(timestampUs: 32), .releaseInput, .clipboardPreference(enabled: false),
            .clipboardAck(id: id, nextOffset: 123, accepted: true), .fileCancel(transferId: id),
            .fileStatus(FileTransferStatus(transferId: id, finished: false))
        ]
        for message in messages {
            let decoded = try ControlEnvelope.decode(from: message.encodeFrame().payload)
            XCTAssertEqual(decoded, message)
        }
    }
}
