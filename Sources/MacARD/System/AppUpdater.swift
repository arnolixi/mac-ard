import AppKit
import ARDCore
import Foundation

/// 原生轻量 GitHub Releases 自更新引擎（支持静默检测、流式进度下载、SHA-256 完整性校验、原子替换与自动重启）
public final class AppUpdater: NSObject, ObservableObject, @unchecked Sendable {
    public enum Phase: Equatable {
        case idle
        case checking
        case upToDate(latest: GitHubReleaseManifest?)
        case updateAvailable(GitHubReleaseManifest)
        case downloading(manifest: GitHubReleaseManifest, progress: Double, downloadedMB: Double, totalMB: Double)
        case verifyingAndInstalling(manifest: GitHubReleaseManifest)
        case error(String)
    }

    public static let shared = AppUpdater()

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var latestAvailableRelease: GitHubReleaseManifest?
    @Published public var isShowingUpdateSheet: Bool = false

    private var activeDownloadTask: URLSessionDownloadTask?
    private var downloadSession: URLSession?
    private var downloadingManifest: GitHubReleaseManifest?
    private var lastProgressPublishTime: TimeInterval = 0

    private override init() {
        super.init()
    }

    public var hasUpdateAvailable: Bool {
        latestAvailableRelease != nil
    }

    /// 检查 GitHub 最新 Release 版本
    public func checkForUpdates(silent: Bool = false) {
        if case .downloading = phase { return }
        if case .verifyingAndInstalling = phase { return }

        if !silent {
            DispatchQueue.main.async {
                self.phase = .checking
            }
        }

        var request = URLRequest(
            url: ARDVersion.latestReleaseAPIURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 12
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MacARD/\(ARDVersion.current)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }

            if let error {
                if !silent {
                    DispatchQueue.main.async {
                        self.phase = .error("检查更新失败: \(error.localizedDescription)")
                    }
                }
                return
            }

            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 404 表示仓库刚初始化尚未发布首个 Release，视为当前已是最新
            if statusCode == 404 {
                DispatchQueue.main.async {
                    self.latestAvailableRelease = nil
                    if !silent {
                        self.phase = .upToDate(latest: nil)
                    }
                }
                return
            }

            guard (200...299).contains(statusCode), let data else {
                if !silent {
                    DispatchQueue.main.async {
                        self.phase = .error("GitHub 服务响应异常 (HTTP \(statusCode))")
                    }
                }
                return
            }

            guard let manifest = try? JSONDecoder().decode(GitHubReleaseManifest.self, from: data) else {
                if !silent {
                    DispatchQueue.main.async {
                        self.phase = .error("解析版本元数据失败")
                    }
                }
                return
            }

            let localVer = ARDVersion.currentSemantic
            if !manifest.draft, !manifest.prerelease,
               let remoteVer = manifest.semanticVersion,
               remoteVer > localVer {
                DispatchQueue.main.async {
                    self.latestAvailableRelease = manifest
                    self.phase = .updateAvailable(manifest)
                }
            } else {
                DispatchQueue.main.async {
                    self.latestAvailableRelease = nil
                    self.phase = .upToDate(latest: manifest)
                }
            }
        }.resume()
    }

    /// 从 GitHub 下载最新 .zip 包，校验签名/SHA256 后原地原子替换当前 .app 并重启
    public func downloadAndInstall(_ manifest: GitHubReleaseManifest) {
        if case .verifyingAndInstalling = phase { return }
        guard let asset = try? ReleaseValidation.validate(manifest, current: ARDVersion.currentSemantic),
              let assetURL = URL(string: asset.browserDownloadUrl) else {
            phase = .error(ReleaseValidation.Failure.manifest.localizedDescription)
            return
        }

        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            phase = .error("当前非 .app 应用包运行模式，正在打开 GitHub 下载页…")
            NSWorkspace.shared.open(ARDVersion.releasesWebURL)
            return
        }

        let targetAppURL = Self.resolveInstallTargetAppURL()
        let parentDir = targetAppURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            phase = .error("无权限写入目录 \(parentDir.path)，请将 MacARD.app 移至 /Applications 或可写目录。")
            return
        }

        activeDownloadTask?.cancel()
        downloadingManifest = manifest
        let totalMB = max(0.1, Double(asset.size) / (1024.0 * 1024.0))
        phase = .downloading(manifest: manifest, progress: 0.01, downloadedMB: 0.0, totalMB: totalMB)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.downloadSession = session

        var req = URLRequest(url: assetURL)
        req.setValue("MacARD/\(ARDVersion.current)", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        self.activeDownloadTask = task
        task.resume()
    }

    public func cancelDownload() {
        guard activeDownloadTask != nil else { return }
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        if let manifest = latestAvailableRelease {
            phase = .updateAvailable(manifest)
        } else {
            phase = .idle
        }
    }

    // MARK: - Extraction, Verification & Atomic Relaunch

    private func installDownloadedZip(at tempFileURL: URL, manifest: GitHubReleaseManifest) {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macard-update-\(UUID().uuidString)", isDirectory: true)
        let zipDest = workDir.appendingPathComponent("update.zip")
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: tempFileURL, to: zipDest)
        } catch {
            DispatchQueue.main.async {
                self.phase = .error("准备更新缓存失败: \(error.localizedDescription)")
            }
            return
        }

        DispatchQueue.main.async {
            self.phase = .verifyingAndInstalling(manifest: manifest)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            do {
                let asset = try ReleaseValidation.validate(manifest, current: ARDVersion.currentSemantic)
                var checksum = Self.extractSHA256FromReleaseBody(manifest.body)
                if checksum == nil, asset.digest == nil, let sidecar = manifest.sha256Asset,
                   ReleaseValidation.validAsset(sidecar, name: asset.name + ".sha256", tag: manifest.tagName) {
                    checksum = Self.fetchSHA256WithShortTimeout(from: sidecar.browserDownloadUrl, timeout: 3.5)
                }
                try ReleaseValidation.checkArchive(Data(contentsOf: zipDest, options: .mappedIfSafe),
                                                   asset: asset, publishedChecksum: checksum)
                let ditto = Process()
                ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                ditto.arguments = ["-x", "-k", zipDest.path, extractDir.path]
                try ditto.run()
                ditto.waitUntilExit()
                guard ditto.terminationStatus == 0 else { throw ReleaseValidation.Failure.extract }
                let newApp = extractDir.appendingPathComponent("MacARD.app")
                try ReleaseValidation.checkBundle(newApp, version: manifest.cleanVersionString)

                let script = workDir.appendingPathComponent("relaunch.sh")
                try Self.relaunchScript.write(to: script, atomically: true, encoding: .utf8)
                let runner = Process()
                runner.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
                runner.arguments = ["/bin/bash", script.path, String(ProcessInfo.processInfo.processIdentifier),
                                    Self.resolveInstallTargetAppURL().path, newApp.path, workDir.path, ReleaseValidation.requirement]
                runner.standardInput = FileHandle.nullDevice
                runner.standardOutput = FileHandle.nullDevice
                runner.standardError = FileHandle.nullDevice

                DispatchQueue.main.async {
                    guard AppShutdown.shared.prepareForExit() else {
                        AppShutdown.shared.cancelExit()
                        self.failInstall(workDir: workDir, message: "物理显示器尚未恢复，已暂停更新。请检查显示器后重试")
                        return
                    }
                    do {
                        try runner.run()
                        self.isShowingUpdateSheet = false
                        Darwin.exit(0)
                    } catch {
                        AppShutdown.shared.cancelExit()
                        self.failInstall(workDir: workDir, message: "无法启动更新，" + error.localizedDescription)
                    }
                }
            } catch {
                self.failInstall(workDir: workDir, message: error.localizedDescription)
            }
        }
    }

    /// 先确认旧进程已退出。所有路径均用独立参数传入，替换或启动失败时保留旧版。
    static let relaunchScript = """
    set -eu
    PID="$1"
    TARGET="$2"
    NEW_APP="$3"
    WORK_DIR="$4"
    REQUIREMENT="$5"
    for _ in {1..150}; do
        if ! kill -0 "$PID" 2>/dev/null; then break; fi
        sleep 0.2
    done
    if kill -0 "$PID" 2>/dev/null; then exit 1; fi
    if ! /usr/bin/codesign --verify --deep --strict "-R=$REQUIREMENT" "$NEW_APP"; then
        /usr/bin/open -n "$TARGET"
        exit 1
    fi
    BACKUP="$WORK_DIR/previous.app"
    if [[ -e "$TARGET" ]]; then
        /bin/mv "$TARGET" "$BACKUP" || { /usr/bin/open -n "$TARGET"; exit 1; }
    fi
    if /bin/mv "$NEW_APP" "$TARGET" && /usr/bin/open -n "$TARGET"; then
        /bin/rm -rf "$WORK_DIR"
    elif [[ -e "$BACKUP" ]]; then
        if [[ -e "$TARGET" ]]; then /bin/mv "$TARGET" "$WORK_DIR/failed.app"; fi
        /bin/mv "$BACKUP" "$TARGET"
        /usr/bin/open -n "$TARGET"
    fi
    """

    /// 若当前运行在 macOS Gatekeeper 的只读 AppTranslocation 沙箱路径中，自动迁入标准 /Applications/MacARD.app
    private static func resolveInstallTargetAppURL() -> URL {
        let current = Bundle.main.bundleURL
        if current.path.contains("/AppTranslocation/") {
            let sysApps = URL(fileURLWithPath: "/Applications/MacARD.app")
            if FileManager.default.isWritableFile(atPath: "/Applications") {
                return sysApps
            }
            let userApps = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/MacARD.app")
            return userApps
        }
        return current
    }

    private static func extractSHA256FromReleaseBody(_ body: String?) -> String? {
        guard let body else { return nil }
        let separators = CharacterSet.alphanumerics.inverted
        for token in body.lowercased().components(separatedBy: separators) where token.count == 64 {
            if token.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) {
                return token
            }
        }
        return nil
    }

    private static func fetchSHA256WithShortTimeout(from urlString: String?, timeout: TimeInterval) -> String? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        final class Digest: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            func set(_ text: String) { lock.withLock { value = GitHubReleaseManifest.parseSHA256Hex(from: text) } }
            var result: String? { lock.withLock { value } }
        }
        let digest = Digest()
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("MacARD/\(ARDVersion.current)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data, let text = String(data: data, encoding: .utf8) else { return }
            digest.set(text)
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 0.3) == .timedOut {
            task.cancel()
        }
        return digest.result
    }

    private func failInstall(workDir: URL, message: String) {
        try? FileManager.default.removeItem(at: workDir)
        DispatchQueue.main.async {
            self.phase = .error(message)
        }
    }


}

extension AppUpdater: URLSessionDownloadDelegate {
    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastProgressPublishTime >= 0.06 else { return }
        lastProgressPublishTime = now

        guard activeDownloadTask === downloadTask, let manifest = downloadingManifest else { return }
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : (manifest.preferredMacZipAsset?.size ?? totalBytesWritten)
        let progress = expected > 0 ? min(0.99, Double(totalBytesWritten) / Double(expected)) : 0.5
        let dlMB = Double(totalBytesWritten) / (1024.0 * 1024.0)
        let totMB = max(dlMB, Double(expected) / (1024.0 * 1024.0))

        DispatchQueue.main.async {
            guard self.activeDownloadTask === downloadTask else { return }
            self.phase = .downloading(manifest: manifest, progress: progress, downloadedMB: dlMB, totalMB: totMB)
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard activeDownloadTask === downloadTask, let manifest = downloadingManifest else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DispatchQueue.main.async {
                self.phase = .error("下载更新包失败 (HTTP \(http.statusCode))")
            }
            return
        }
        activeDownloadTask = nil
        downloadingManifest = nil
        session.finishTasksAndInvalidate()
        downloadSession = nil
        installDownloadedZip(at: location, manifest: manifest)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard activeDownloadTask === task, let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.phase = .error("下载中断: \(error.localizedDescription)")
        }
    }
}
