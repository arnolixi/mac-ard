import ARDCore
import CryptoKit
import Foundation

enum ReleaseValidation {
    // 由 0.0.12、0.0.13 的正式发行包交叉核对。轮换前须在旧证书签名版本中预置新身份。
    static let requirement = #"identifier "com.macard.unified" and certificate leaf = H"28b16e279c1f97f716fdf749ac2971009feae001""#
    static let archive = "MacARD-macos-arm64.zip"

    enum Failure: String, Error, LocalizedError {
        case manifest = "更新清单的版本或下载地址无效"
        case checksum = "缺少有效的 SHA-256 摘要或下载包校验不符"
        case signature = "无法验证 MacARD 发行签名，已保留当前版本"
        case metadata = "安装包标识或版本与发布信息不符"
        case extract = "不能解压更新包"
        var errorDescription: String? { rawValue }
    }

    static func validAsset(_ asset: GitHubReleaseManifest.Asset, name: String, tag: String) -> Bool {
        asset.name == name && asset.size > 0 &&
            asset.browserDownloadUrl == ARDVersion.repoWebURL.absoluteString + "/releases/download/" + tag + "/" + name
    }

    static func validate(_ release: GitHubReleaseManifest, current: SemanticVersion) throws -> GitHubReleaseManifest.Asset {
        guard !release.draft, !release.prerelease, let version = release.semanticVersion,
              version > current, version.prerelease == nil, release.tagName == "v" + version.description,
              let asset = release.preferredMacZipAsset, validAsset(asset, name: archive, tag: release.tagName)
        else { throw Failure.manifest }
        return asset
    }

    static func checkArchive(_ data: Data, asset: GitHubReleaseManifest.Asset, publishedChecksum: String?) throws {
        guard data.count == asset.size else { throw Failure.checksum }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard asset.digest != nil || publishedChecksum != nil,
              asset.digest.map({ $0.lowercased() == "sha256:" + actual }) ?? true,
              publishedChecksum.map({ $0.lowercased() == actual }) ?? true else { throw Failure.checksum }
    }

    static func checkMetadata(_ info: [String: Any], version: String) throws {
        guard info["CFBundleIdentifier"] as? String == ARDVersion.bundleIdentifier,
              info["CFBundleExecutable"] as? String == "MacARD",
              info["CFBundleShortVersionString"] as? String == version,
              info["CFBundleVersion"] as? String == version else { throw Failure.metadata }
    }

    static func checkBundle(_ app: URL, version: String) throws {
        guard app.lastPathComponent == "MacARD.app",
              (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            throw Failure.signature
        }
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", "--deep", "-R=" + requirement, app.path]
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else { throw Failure.signature }
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw Failure.metadata }
        try checkMetadata(info, version: version)
    }
}
