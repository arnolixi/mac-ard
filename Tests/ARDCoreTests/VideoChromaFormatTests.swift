import Foundation
import XCTest
@testable import ARDCore

final class VideoChromaFormatTests: XCTestCase {
    // 本地 VideoToolbox 编码 320×240 纯色 BGRA 图像得到的参数集，不包含任何桌面内容。
    private let main444 = [
        "QAEMAf//BAgAAAMAvggAAAMAADwXAkA=", "QgEBBAgAAAMAvggAAAMAADyQAUEB4sQL3Isil/5c/if0QA==", "RAHAcvRTZA=="
    ].map { Data(base64Encoded: $0)! }
    private let main420 = [
        "QAEMAf//AWAAAAMAsAAAAwAAAwA8FwJA", "QgEBAWAAAAMAsAAAAwAAAwA8oAoIDxYgXuRZFL/y5/E/og==", "RAHAcvRTZA=="
    ].map { Data(base64Encoded: $0)! }

    func testSyntheticEncoderSamplesSurvivePacketRoundTrip() throws {
        let high = ["J2QADaxWgUH5", "KO48sA=="].map { Data(base64Encoded: $0)! }
        let cases: [(VideoCodecKind, [Data], VideoChromaFormat)] = [
            (.hevc, main444, .yuv444), (.hevc, main420, .yuv420), (.h264, high, .yuv420)
        ]
        for (codec, sets, expected) in cases {
            let packet = VideoPacket(codec: codec, isKeyFrame: true, encodedWidth: 320, encodedHeight: 240,
                                     logicalWidth: 320, logicalHeight: 240, timestampUs: 1,
                                     parameterSets: sets, naluData: Data([1]))
            XCTAssertEqual(packet.encodedChroma, expected)
            let received = try XCTUnwrap(VideoPacket.deserialize(packet.serialize()))
            XCTAssertEqual(received.encodedChroma, expected)
            XCTAssertEqual(VideoChromaFormat.detect(codec: codec, parameterSets: sets.reversed()), expected)
        }
    }

    func testHEVCSublayersAndEscapedBytes() {
        let formats: [VideoChromaFormat] = [.monochrome, .yuv420, .yuv422, .yuv444]
        for layers in 0...6 {
            for (id, expected) in formats.enumerated() {
                for mask in [0, 1, 2, 3] {
                    let sps = makeSPS(flags: Array(repeating: mask, count: layers), id: 15, chroma: id)
                    XCTAssertEqual(VideoChromaFormat.detect(codec: .hevc, parameterSets: [sps]), expected)
                }
            }
        }
        let mixed = makeSPS(flags: [0, 2, 1, 3, 1], id: 3, chroma: 3)
        XCTAssertEqual(VideoChromaFormat.detect(codec: .hevc, parameterSets: [mixed]), .yuv444)
    }

    func testHEVCConflictsAndMissingInformationStayUnknown() {
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: []))
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: [main444[0], main444[2]]))
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: main444 + main420))
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: Array(repeating: main444[1], count: 17)))
        XCTAssertEqual(VideoChromaFormat.detect(codec: .hevc, parameterSets: main444 + main444), .yuv444)
        var hvcc = Data(repeating: 0, count: 24)
        hvcc[1] = 1
        hvcc[17] = 0xff
        XCTAssertEqual(VideoChromaFormat.detect(codec: .hevc, parameterSets: main444,
                                                hevcConfiguration: hvcc.dropFirst()), .yuv444)
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: main420, hevcConfiguration: hvcc.dropFirst()))
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: main444, hevcConfiguration: Data([1])))
        XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: main444, hevcConfiguration: hvcc))
    }

    func testMalformedAndTruncatedSPS() {
        let complete = makeSPS(flags: [3, 2, 0, 1], id: 0, chroma: 3)
        for length in 0..<complete.count {
            XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: [complete.prefix(length)]))
        }
        for bad in [
            makeSPS(flags: [], id: 16, chroma: 1),
            makeSPS(flags: [], id: 0, chroma: 4),
            makeSPS(flags: Array(repeating: 0, count: 7), id: 0, chroma: 3),
            Data([0x42, 0, 1]) + main444[1].dropFirst(3),
            Data([0x42, 1, 1, 0, 0, 3, 4]) + main444[1],
            Data([0xc2, 1]) + main444[1].dropFirst(2),
            Data([0x42, 1, 1]) + Data(repeating: 0, count: 65535)
        ] {
            XCTAssertNil(VideoChromaFormat.detect(codec: .hevc, parameterSets: [bad]))
        }
    }

    func testAVCProfilesAndSlices() {
        func parse(_ sps: Data) -> VideoChromaFormat? {
            VideoChromaFormat.detect(codec: .h264, parameterSets: [sps])
        }
        XCTAssertEqual(parse(Data([0x67, 77, 0, 31, 0x80])), .yuv420)
        XCTAssertEqual(parse(Data([0, 0x67, 100, 0, 31, 0xa0]).dropFirst()), .yuv420)
        XCTAssertEqual(parse(Data([0x67, 122, 0, 31, 0xb0])), .yuv422)
        XCTAssertEqual(parse(Data([0x67, 244, 0, 31, 0x90])), .yuv444)
        XCTAssertNil(parse(Data([0x67, 100, 0, 31, 0])))
        XCTAssertNil(parse(Data([0x68, 77, 0, 31, 0x80])))
    }

    /// 构造截止到 chroma_format_idc 的 SPS 前缀。flags 每层分别控制 profile 和 level 字段。
    private func makeSPS(flags: [Int], id: Int, chroma: Int) -> Data {
        var rbsp = [UInt8(flags.count * 2 + 1)] + [UInt8](repeating: 0, count: 12)
        if !flags.isEmpty {
            let mask = flags.enumerated().reduce(0) { $0 | ($1.element << (14 - 2 * $1.offset)) }
            rbsp += [UInt8(mask >> 8), UInt8(mask & 0xff)]
            for flag in flags {
                if flag & 2 != 0 { rbsp += [UInt8](repeating: 0, count: 11) }
                if flag & 1 != 0 { rbsp.append(3) }
            }
        }
        func ue(_ n: Int) -> String {
            let suffix = String(n + 1, radix: 2)
            return String(repeating: "0", count: suffix.count - 1) + suffix
        }
        var tail = ue(id) + ue(chroma) + "01"
        while tail.count % 8 != 0 { tail += "0" }
        while !tail.isEmpty {
            rbsp.append(UInt8(tail.prefix(8), radix: 2)!)
            tail.removeFirst(8)
        }
        var nal = Data([0xff, 0x42, 1])
        for byte in rbsp {
            if byte <= 3 && nal.suffix(2) == Data([0, 0]) { nal.append(3) }
            nal.append(byte)
        }
        return nal.dropFirst()
    }
}
