import XCTest
@testable import ARDCore

final class VideoStartupTests: XCTestCase {
    func testLegacySubscriptionAndOneShotRestart() throws {
        let old = Data(#"{"tier":"ultra5M","viewportPixelWidth":0,"viewportPixelHeight":0,"preferHEVC":true,"forceKeyFrame":true}"#.utf8)
        let original = try JSONDecoder().decode(StreamConfigRequest.self, from: old)
        XCTAssertNil(original.restartVideo)

        let manual = StreamConfigRequest(tier: .ultra5M, forceKeyFrame: true, restartVideo: true)
        let envelope = ControlEnvelope.streamConfig(manual)
        XCTAssertEqual(try ControlEnvelope.decode(from: envelope.encodeFrame().payload), envelope)
        // 多个订阅者共用采集流。一次手动重启不能在之后的常规合并时反复生效。
        XCTAssertEqual(StreamConfigRequest.merged([manual], forceKeyFrame: true), original)
    }

    func testStatusIsOptionalForLegacyTelemetry() throws {
        let legacy = SystemTelemetry(
            deviceId: "test", hostName: "test", userName: "", osVersion: "", chipModel: "",
            cpuUsagePercent: 0, memoryUsedGB: 0, memoryTotalGB: 0, screenRecordingGranted: true,
            accessibilityGranted: true, curtainModeActive: true, virtualDisplayActive: true,
            virtualDisplayID: 7, activeControllerCount: 1, displays: []
        )
        let old = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("videoStartupStatus"))
        XCTAssertNil(try JSONDecoder().decode(SystemTelemetry.self, from: old).videoStartupStatus)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        for failed in [false, true] {
            fields["videoStartupStatus"] = ["message": "远端虚拟屏尚未就绪", "failed": failed]
            let info = try JSONDecoder().decode(SystemTelemetry.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertEqual(info.videoStartupStatus, VideoStartupStatus("远端虚拟屏尚未就绪", failed: failed))
            let update = ControlEnvelope.telemetryUpdate(info)
            XCTAssertEqual(try ControlEnvelope.decode(from: update.encodeFrame().payload), update)
        }
    }

    func testOnlyKeyFramesWithParameterSetsCanStartVideo() {
        let data = Data([1, 2, 3])
        func packet(_ codec: VideoCodecKind, _ sets: [Data], key: Bool = true, empty: Bool = false) -> VideoPacket {
            VideoPacket(codec: codec, isKeyFrame: key, encodedWidth: 3200, encodedHeight: 1800,
                        logicalWidth: 2560, logicalHeight: 1440, timestampUs: 0, parameterSets: sets,
                        naluData: empty ? Data() : data)
        }
        XCTAssertTrue(packet(.hevc, [data, data, data]).hasKeyFrameData)
        XCTAssertTrue(packet(.h264, [data, data]).hasKeyFrameData)
        XCTAssertFalse(packet(.hevc, [data, data]).hasKeyFrameData)
        XCTAssertFalse(packet(.hevc, [data, Data(), data]).hasKeyFrameData)
        XCTAssertFalse(packet(.h264, [data, data], key: false).hasKeyFrameData)
        XCTAssertFalse(packet(.h264, [data, data], empty: true).hasKeyFrameData)
    }
}
