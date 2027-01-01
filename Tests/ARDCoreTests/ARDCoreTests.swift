import XCTest
@testable import ARDCore

final class ARDCoreTests: XCTestCase {
    func testWireFrameStreamingFragmentationAndCoalescing() throws {
        let f1 = try ControlEnvelope.ping(timestampMs: 123_456).encodeFrame()
        let f2 = WireFrame(
            channel: .input,
            payload: InputPacket(
                kind: .mouseMove,
                normX: 0.25,
                normY: 0.75,
                clickCount: 1,
                modifiers: 0x100
            ).serialize()
        )
        let f3 = WireFrame(
            channel: .video,
            payload: VideoPacket(
                codec: .hevc,
                isKeyFrame: true,
                encodedWidth: 2560,
                encodedHeight: 1440,
                logicalWidth: 2560,
                logicalHeight: 1440,
                timestampUs: 999_888,
                parameterSets: [Data([0x40, 0x01]), Data([0x42, 0x01]), Data([0x44, 0x01])],
                naluData: Data([0x00, 0x00, 0x00, 0x03, 0x26, 0x01, 0xFF])
            ).serialize()
        )

        var combined = Data()
        combined.append(f1.encode())
        combined.append(f2.encode())
        combined.append(f3.encode())

        // 模拟极端逐 3 字节分片到达的 TCP 字节流
        let decoder = WireFrameDecoder()
        var decoded: [WireFrame] = []
        var idx = 0
        while idx < combined.count {
            let end = min(idx + 3, combined.count)
            let slice = combined.subdata(in: idx..<end)
            decoded.append(contentsOf: try decoder.feed(slice))
            idx = end
        }

        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0], f1)
        XCTAssertEqual(decoded[1], f2)
        XCTAssertEqual(decoded[2], f3)

        let env = try ControlEnvelope.decode(from: decoded[0].payload)
        XCTAssertEqual(env, .ping(timestampMs: 123_456))

        let input = InputPacket.deserialize(decoded[1].payload)
        XCTAssertEqual(input?.kind, .mouseMove)
        XCTAssertEqual(Double(input?.normX ?? 0), 0.25, accuracy: 0.0001)
        XCTAssertEqual(Double(input?.normY ?? 0), 0.75, accuracy: 0.0001)

        let video = VideoPacket.deserialize(decoded[2].payload)
        XCTAssertEqual(video?.codec, .hevc)
        XCTAssertEqual(video?.isKeyFrame, true)
        XCTAssertEqual(video?.encodedWidth, 2560)
        XCTAssertEqual(video?.logicalHeight, 1440)
        XCTAssertEqual(video?.parameterSets.count, 3)

        // 验证一步零冗余直封 WireFrame 与两步封包结果 100% 字节级一致
        XCTAssertEqual(video?.encodeDirectlyAsWireFrame(), f3.encode())
    }

    func testHMACChallengeResponseVerification() {
        let nonce = AuthCrypto.generateNonce()
        let sig = AuthCrypto.computeResponse(passcode: "ard-2026", nonce: nonce, clientDeviceId: "mac-studio-01")
        XCTAssertTrue(AuthCrypto.verifyResponse(
            expectedPasscode: "ard-2026",
            nonce: nonce,
            clientDeviceId: "mac-studio-01",
            responseHex: sig
        ))
        XCTAssertFalse(AuthCrypto.verifyResponse(
            expectedPasscode: "wrong-pass",
            nonce: nonce,
            clientDeviceId: "mac-studio-01",
            responseHex: sig
        ))
    }

    func testFileChunkPacketRoundTrip() throws {
        let id = UUID()
        let raw = Data("hello remote desktop file transfer".utf8)
        let packet = FileChunkPacket(transferId: id, data: raw)
        let parsed = FileChunkPacket.deserialize(packet.serialize())
        XCTAssertEqual(parsed, packet)

        let offer = FileTransferOffer(transferId: id, fileName: "../secret/report.pdf", totalBytes: Int64(raw.count))
        let offerEnv = try ControlEnvelope.decode(from: try ControlEnvelope.fileOffer(offer).encodeFrame().payload)
        XCTAssertEqual(offerEnv, .fileOffer(offer))

        let status = FileTransferStatus(transferId: id, finished: true, savedPath: "/Users/demo/Downloads/report.pdf")
        let statusEnv = try ControlEnvelope.decode(from: try ControlEnvelope.fileStatus(status).encodeFrame().payload)
        XCTAssertEqual(statusEnv, .fileStatus(status))

        for action in [AdminActionKind.missionControl, .openAppLauncher, .showDesktop, .applicationWindows] {
            let req = AdminActionRequest(action: action)
            let decoded = try ControlEnvelope.decode(from: try ControlEnvelope.adminAction(req).encodeFrame().payload)
            XCTAssertEqual(decoded, .adminAction(req))
        }
    }

    func testBandwidthTiersStrictlyStayUnder5MbpsCeiling() {
        for tier in StreamQualityTier.allCases where tier.is5MCappedTier {
            XCTAssertLessThanOrEqual(
                tier.targetAverageBitrate,
                4_600_000,
                "\(tier.rawValue) 5M 档位平均码率必须预留余量低于 5 Mbps"
            )
            XCTAssertLessThanOrEqual(
                tier.peakBytesPerSecond * 8,
                4_980_000,
                "\(tier.rawValue) 5M 档位每秒峰值速率必须严守 < 5 Mbps 红线"
            )
        }
        // 验证所有远控档位均解锁 60fps 高刷运动流畅度、严禁跌入 QP > 34 模糊区间，且首帧 QP 区间合法
        for tier in StreamQualityTier.remoteSelectableTiers {
            XCTAssertEqual(tier.maxFPS, 60)
            XCTAssertLessThanOrEqual(tier.motionMaxQP, 34, "\(tier.rawValue) 动态帧必须限制最差 QP 防止文字糊成马赛克")
            let idrRange = tier.initialKeyFrameQPRange
            XCTAssertLessThanOrEqual(idrRange.minQP, idrRange.maxQP)
            XCTAssertGreaterThanOrEqual(idrRange.minQP, 16)
        }
        XCTAssertTrue(StreamQualityTier.highSpeed12M.usesChroma444)
        XCTAssertTrue(StreamQualityTier.lanReference.usesChroma444)
        XCTAssertEqual(StreamQualityTier.highSpeed12M.targetAverageBitrate, 16_000_000)
        XCTAssertLessThanOrEqual(StreamQualityTier.highSpeed12M.motionMaxQP, 18)
        XCTAssertLessThan(StreamQualityTier.highSpeed12M.stillPolishQPs.stage2, StreamQualityTier.highSpeed12M.stillPolishQPs.stage1)
        XCTAssertGreaterThanOrEqual(StreamQualityTier.highSpeed12M.maxInFlightBytesWatermark, 960 * 1024)
        XCTAssertGreaterThanOrEqual(StreamQualityTier.highSpeed12M.maxInFlightFramesWatermark, 10)
        XCTAssertEqual(StreamQualityTier.lanReference.targetAverageBitrate, 35_000_000)
        XCTAssertLessThanOrEqual(StreamQualityTier.lanReference.motionMaxQP, 13)
        XCTAssertEqual(CanvasScalingMode.allCases.count, 2)
    }

    func testHiDPIDisplayAndClipboardControlEnvelopes() throws {
        let mode2K = DisplayModeOption(
            modeID: 42,
            width: 2560,
            height: 1440,
            pixelWidth: 5120,
            pixelHeight: 2880,
            refreshRate: 60,
            isHiDPI: true,
            isCurrent: true
        )
        XCTAssertTrue(mode2K.label.contains("2K HiDPI"))

        let clip = ClipboardSyncMessage(
            kind: .plainText,
            contentHash: AuthCrypto.shortHash(Data("测试双向剪贴板".utf8)),
            textValue: "测试双向剪贴板"
        )
        let clipFrame = try ControlEnvelope.clipboardSync(clip).encodeFrame()
        let decodedEnv = try ControlEnvelope.decode(from: clipFrame.payload)
        XCTAssertEqual(decodedEnv, .clipboardSync(clip))

        // 验证默认连接分辨率智能匹配（含 16:9 预设对 16:10 远程显示器的自适应匹配）
        let modes16x10 = [
            DisplayModeOption(modeID: 1, width: 3840, height: 2400, pixelWidth: 3840, pixelHeight: 2400, refreshRate: 60, isHiDPI: false, isCurrent: true),
            DisplayModeOption(modeID: 2, width: 2560, height: 1600, pixelWidth: 5120, pixelHeight: 3200, refreshRate: 60, isHiDPI: true, isCurrent: false),
            DisplayModeOption(modeID: 3, width: 1920, height: 1200, pixelWidth: 3840, pixelHeight: 2400, refreshRate: 60, isHiDPI: true, isCurrent: false)
        ]
        let preferred2K = PreferredResolutionSpec(width: 2560, height: 1440, isHiDPI: true)
        let matched = preferred2K.bestMatch(in: modes16x10)
        XCTAssertEqual(matched?.modeID, 2)
        XCTAssertEqual(matched?.isHiDPI, true)
    }

    func testSemanticVersionAndGitHubUpdaterManifestParsing() throws {
        XCTAssertNotNil(SemanticVersion(ARDVersion.fallback))
        XCTAssertEqual(SemanticVersion("v0.0.1"), SemanticVersion(major: 0, minor: 0, patch: 1))
        XCTAssertTrue(SemanticVersion("0.0.1")! < SemanticVersion("v0.0.2")!)
        XCTAssertTrue(SemanticVersion("0.0.2-beta.1")! < SemanticVersion("0.0.2")!)
        XCTAssertTrue(SemanticVersion("0.0.9")! < SemanticVersion("0.1.0")!)

        let cur = ARDVersion.currentSemantic
        let nextVer = "\(cur.major).\(cur.minor).\(cur.patch + 1)"
        let sampleJSON = """
        {
          "tag_name": "v\(nextVer)",
          "name": "MacARD v\(nextVer)",
          "body": "### 变更摘要\\n- 优化 5M 码率",
          "html_url": "https://github.com/arnolixi/mac-ard/releases/tag/v\(nextVer)",
          "published_at": "2026-12-31T12:00:00Z",
          "prerelease": false,
          "draft": false,
          "assets": [
            {
              "name": "MacARD-macos-arm64.zip",
              "browser_download_url": "https://github.com/arnolixi/mac-ard/releases/download/v\(nextVer)/MacARD-macos-arm64.zip",
              "size": 1350000
            },
            {
              "name": "MacARD-macos-arm64.zip.sha256",
              "browser_download_url": "https://github.com/arnolixi/mac-ard/releases/download/v\(nextVer)/MacARD-macos-arm64.zip.sha256",
              "size": 92
            }
          ]
        }
        """.data(using: .utf8)!

        let manifest = try JSONDecoder().decode(GitHubReleaseManifest.self, from: sampleJSON)
        XCTAssertEqual(manifest.cleanVersionString, nextVer)
        XCTAssertTrue(manifest.semanticVersion! > ARDVersion.currentSemantic)
        XCTAssertEqual(manifest.preferredMacZipAsset?.name, "MacARD-macos-arm64.zip")
        XCTAssertEqual(manifest.sha256Asset?.name, "MacARD-macos-arm64.zip.sha256")

        let dummyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let parsedHash = GitHubReleaseManifest.parseSHA256Hex(from: "\(dummyHash)  MacARD-macos-arm64.zip\n")
        XCTAssertEqual(parsedHash, dummyHash)
    }
}
