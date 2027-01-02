import Foundation

/// 全局版本与 GitHub 仓库元数据（单一配置入口）
public enum ARDVersion {
    public static let fallback = "0.0.17"
    public static let bundleIdentifier = "com.macard.unified"
    public static let githubOwner = "arnolixi"
    public static let githubRepo = "mac-ard"

    public static let repoWebURL = URL(string: "https://github.com/\(githubOwner)/\(githubRepo)")!
    public static let releasesWebURL = URL(string: "https://github.com/\(githubOwner)/\(githubRepo)/releases")!
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(githubOwner)/\(githubRepo)/releases/latest")!

    /// 当前运行版本号（仅在 MacARD 正式 .app Bundle 内读取 Info.plist，测试宿主或命令行回退 fallback）
    public static var current: String {
        if Bundle.main.bundleIdentifier == bundleIdentifier,
           let bundleVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = bundleVer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallback
    }

    public static var currentSemantic: SemanticVersion {
        SemanticVersion(current) ?? SemanticVersion(major: 0, minor: 0, patch: 1)
    }
}

/// 语义化版本号解析与比较器（支持 "0.0.1", "v0.0.2", "v1.0.0-beta.1"）
public struct SemanticVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = (prerelease?.isEmpty == false) ? prerelease : nil
    }

    public init?(_ rawString: String) {
        var cleaned = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        // 剥离构建元数据 (+build)
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }

        var prePart: String?
        if let dashIdx = cleaned.firstIndex(of: "-") {
            prePart = String(cleaned[cleaned.index(after: dashIdx)...])
            cleaned = String(cleaned[..<dashIdx])
        }

        let parts = cleaned.split(separator: ".")
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        guard let maj = Int(parts[0]), maj >= 0 else { return nil }
        let min = parts.count >= 2 ? Int(parts[1]) : 0
        let pat = parts.count >= 3 ? Int(parts[2]) : 0
        guard let validMin = min, validMin >= 0, let validPat = pat, validPat >= 0 else {
            return nil
        }

        self.major = maj
        self.minor = validMin
        self.patch = validPat
        self.prerelease = (prePart?.isEmpty == false) ? prePart : nil
    }

    public var description: String {
        let core = "\(major).\(minor).\(patch)"
        if let prerelease {
            return "\(core)-\(prerelease)"
        }
        return core
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (.some, nil):
            // 预发布版本低于同号正式版 (0.0.1-beta < 0.0.1)
            return true
        case (nil, .some):
            return false
        case let (.some(lp), .some(rp)):
            return lp.localizedStandardCompare(rp) == .orderedAscending
        }
    }
}

/// GitHub Releases API 响应清单
public struct GitHubReleaseManifest: Codable, Equatable, Sendable {
    public struct Asset: Codable, Equatable, Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let browserDownloadUrl: String
        public let size: Int64
        public let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadUrl = "browser_download_url"
            case size
            case digest
        }

        public init(name: String, browserDownloadUrl: String, size: Int64, digest: String? = nil) {
            self.name = name
            self.browserDownloadUrl = browserDownloadUrl
            self.size = size
            self.digest = digest
        }
    }

    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlUrl: String
    public let publishedAt: String?
    public let prerelease: Bool
    public let draft: Bool
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case prerelease
        case draft
        case assets
    }

    public init(
        tagName: String,
        name: String?,
        body: String?,
        htmlUrl: String,
        publishedAt: String?,
        prerelease: Bool,
        draft: Bool,
        assets: [Asset]
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlUrl = htmlUrl
        self.publishedAt = publishedAt
        self.prerelease = prerelease
        self.draft = draft
        self.assets = assets
    }

    public var semanticVersion: SemanticVersion? {
        SemanticVersion(tagName)
    }

    public var cleanVersionString: String {
        semanticVersion?.description ?? tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
    }

    /// 优先选取 MacARD macOS arm64 .zip 安装包资产
    public var preferredMacZipAsset: Asset? {
        let zipAssets = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        return zipAssets.first(where: { $0.name.lowercased().contains("macard") }) ?? zipAssets.first
    }

    /// 匹配对应的 .sha256 校验资产
    public var sha256Asset: Asset? {
        assets.first(where: { $0.name.lowercased().hasSuffix(".sha256") })
    }

    /// 从 .sha256 文件内容中提取首个合法的 64 位十六进制 SHA-256 哈希
    public static func parseSHA256Hex(from text: String) -> String? {
        let tokens = text
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return tokens.first { token in
            token.count == 64 && token.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
        }
    }
}
