import ARDCore
import CryptoKit
import Foundation
import XCTest
@testable import MacARD

final class ReleaseValidationTests: XCTestCase {
    private let data = Data("test asset".utf8)

    private func release(_ version: String, digest: String? = nil, name: String = ReleaseValidation.archive,
                         root: String = ARDVersion.repoWebURL.absoluteString) -> GitHubReleaseManifest {
        let zip = GitHubReleaseManifest.Asset(name: name, browserDownloadUrl: root + "/releases/download/v" + version + "/" + name,
                                              size: Int64(data.count), digest: digest)
        return GitHubReleaseManifest(tagName: "v" + version, name: nil, body: nil, htmlUrl: root,
                                     publishedAt: nil, prerelease: false, draft: false, assets: [zip])
    }

    func testRejectsWrongHostVersionOrArchive() throws {
        let current = try XCTUnwrap(SemanticVersion("0.0.13"))
        _ = try ReleaseValidation.validate(release("0.0.14"), current: current)
        XCTAssertThrowsError(try ReleaseValidation.validate(release("0.0.13"), current: current))
        XCTAssertThrowsError(try ReleaseValidation.validate(release("0.0.12"), current: current))
        XCTAssertThrowsError(try ReleaseValidation.validate(release("0.0.14-rc1"), current: current))
        XCTAssertThrowsError(try ReleaseValidation.validate(release("0.0.14", name: "MacARD-test.zip"), current: current))
        XCTAssertThrowsError(try ReleaseValidation.validate(release("0.0.14", root: "https://example.org"), current: current))
    }

    func testMissingDigestAndMismatchedDigestStopInstall() throws {
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let legacy = try XCTUnwrap(release("0.0.14").preferredMacZipAsset)
        let asset = try XCTUnwrap(release("0.0.14", digest: "sha256:" + expected).preferredMacZipAsset)
        try ReleaseValidation.checkArchive(data, asset: asset, publishedChecksum: nil)
        try ReleaseValidation.checkArchive(data, asset: legacy, publishedChecksum: expected)
        XCTAssertThrowsError(try ReleaseValidation.checkArchive(data, asset: legacy, publishedChecksum: nil))
        XCTAssertThrowsError(try ReleaseValidation.checkArchive(data, asset: asset, publishedChecksum: "mismatch"))
        XCTAssertThrowsError(try ReleaseValidation.checkArchive(Data(data.reversed()), asset: asset, publishedChecksum: nil))
        XCTAssertThrowsError(try ReleaseValidation.checkArchive(Data(), asset: asset, publishedChecksum: nil))
    }

    func testBundleMetadataIsBoundToRelease() throws {
        let metadata = ["CFBundleIdentifier": ARDVersion.bundleIdentifier, "CFBundleExecutable": "MacARD",
                        "CFBundleShortVersionString": "0.0.14", "CFBundleVersion": "0.0.14"]
        try ReleaseValidation.checkMetadata(metadata, version: "0.0.14")
        for key in metadata.keys {
            var wrong = metadata
            wrong[key] = "unexpected"
            XCTAssertThrowsError(try ReleaseValidation.checkMetadata(wrong, version: "0.0.14"))
        }
    }
}
