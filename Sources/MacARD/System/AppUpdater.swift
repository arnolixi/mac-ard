import AppKit
import ARDCore
import CryptoKit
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
            if !manifest.draft,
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
        guard let asset = manifest.preferredMacZipAsset,
              let assetURL = URL(string: asset.browserDownloadUrl) else {
            if let pageURL = URL(string: manifest.htmlUrl) {
                NSWorkspace.shared.open(pageURL)
            }
            return
        }

        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            phase = .error("当前非 .app 应用包运行模式，正在打开 GitHub 下载页…")
            if let pageURL = URL(string: manifest.htmlUrl) {
                NSWorkspace.shared.open(pageURL)
            }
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
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.downloadSession = session

        var req = URLRequest(url: assetURL)
        req.setValue("MacARD/\(ARDVersion.current)", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        self.activeDownloadTask = task
        task.resume()
    }

    public func cancelDownload() {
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

            // 1. 优先直接从内存中的 Release Notes 表格提取 SHA-256（0 网络请求，彻底避免国内网络同步拉取 .sha256 重定向卡死）
            let expectedSHA256 = Self.extractSHA256FromReleaseBody(manifest.body)
                ?? Self.fetchSHA256WithShortTimeout(from: manifest.sha256Asset?.browserDownloadUrl, timeout: 3.5)

            if let expectedHex = expectedSHA256 {
                guard let zipBytes = try? Data(contentsOf: zipDest) else {
                    self.failInstall(workDir: workDir, message: "无法读取下载的更新包")
                    return
                }
                let actualHex = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
                if actualHex.lowercased() != expectedHex.lowercased() {
                    self.failInstall(workDir: workDir, message: "SHA-256 完整性校验未通过，已中止安装")
                    return
                }
            }

            // 2. 使用 macOS 原生 ditto 解压保留签名与资源分支
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zipDest.path, extractDir.path]
            try? ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                self.failInstall(workDir: workDir, message: "解压更新包失败 (ditto exit \(ditto.terminationStatus))")
                return
            }

            guard let newAppURL = Self.findAppBundle(in: extractDir) else {
                self.failInstall(workDir: workDir, message: "更新包中未找到有效的 MacARD.app")
                return
            }

            // 3. 移除隔离属性并验证代码签名结构完整
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-cr", newAppURL.path]
            try? xattr.run()
            xattr.waitUntilExit()

            let verify = Process()
            verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            verify.arguments = ["--verify", "--deep", newAppURL.path]
            try? verify.run()
            verify.waitUntilExit()
            guard verify.terminationStatus == 0 else {
                self.failInstall(workDir: workDir, message: "新版本签名校验失败，已安全中止替换")
                return
            }

            // 4. 启动完全脱离父进程组的后台原子替换脚本，并调用 Darwin.exit(0) 确保进程不被 SwiftUI 模态 Sheet 阻塞挂起
            let targetAppPath = Self.resolveInstallTargetAppURL().path
            let currentPID = ProcessInfo.processInfo.processIdentifier
            let scriptURL = workDir.appendingPathComponent("relaunch.sh")
            let script = """
            #!/usr/bin/env bash
            PID=\(currentPID)
            TARGET="\(targetAppPath)"
            NEW_APP="\(newAppURL.path)"
            WORK_DIR="\(workDir.path)"

            for _ in $(seq 1 15); do
                if ! kill -0 "$PID" 2>/dev/null; then
                    break
                fi
                sleep 0.2
            done

            if kill -0 "$PID" 2>/dev/null; then
                kill -TERM "$PID" 2>/dev/null || true
                sleep 0.3
                kill -9 "$PID" 2>/dev/null || true
            fi

            BACKUP="${TARGET}.updating.bak"
            rm -rf "$BACKUP"
            if [[ -e "$TARGET" ]]; then
                if mv "$TARGET" "$BACKUP"; then
                    if mv "$NEW_APP" "$TARGET"; then
                        rm -rf "$BACKUP"
                    else
                        mv "$BACKUP" "$TARGET"
                    fi
                fi
            else
                mv "$NEW_APP" "$TARGET"
            fi

            /usr/bin/xattr -cr "$TARGET" 2>/dev/null || true
            /usr/bin/open -n "$TARGET"
            rm -rf "$WORK_DIR"
            """

            do {
                try script.write(to: scriptURL, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

                let runner = Process()
                runner.executableURL = URL(fileURLWithPath: "/bin/bash")
                runner.arguments = ["-c", "/usr/bin/nohup /bin/bash \"\(scriptURL.path)\" >/dev/null 2>&1 &"]
                runner.standardInput = FileHandle.nullDevice
                runner.standardOutput = FileHandle.nullDevice
                runner.standardError = FileHandle.nullDevice
                try runner.run()

                DispatchQueue.main.async {
                    self.isShowingUpdateSheet = false
                    // 自更新直接调用 Darwin.exit(0) 不会经过 applicationWillTerminate，须在此同步恢复物理显示器与关闭监听端口
                    AgentHostServer.shared.stopSynchronously()
                    DisplayHiDPIManager.shared.restoreInitialModesIfNeeded()
                    FleetStore.shared.stopDiscovery()
                    FleetStore.shared.disconnectAllPeers()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        Darwin.exit(0)
                    }
                }
            } catch {
                self.failInstall(workDir: workDir, message: "启动自更新替换进程失败: \(error.localizedDescription)")
            }
        }
    }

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
        var parsed: String?
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("MacARD/\(ARDVersion.current)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data, let text = String(data: data, encoding: .utf8) else { return }
            parsed = GitHubReleaseManifest.parseSHA256Hex(from: text)
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 0.3) == .timedOut {
            task.cancel()
        }
        return parsed
    }

    private func failInstall(workDir: URL, message: String) {
        try? FileManager.default.removeItem(at: workDir)
        DispatchQueue.main.async {
            self.phase = .error(message)
        }
    }

    private static func findAppBundle(in directory: URL) -> URL? {
        let direct = directory.appendingPathComponent("MacARD.app")
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension == "app" {
            return url
        }
        return nil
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

        guard let manifest = downloadingManifest else { return }
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : (manifest.preferredMacZipAsset?.size ?? totalBytesWritten)
        let progress = expected > 0 ? min(0.99, Double(totalBytesWritten) / Double(expected)) : 0.5
        let dlMB = Double(totalBytesWritten) / (1024.0 * 1024.0)
        let totMB = max(dlMB, Double(expected) / (1024.0 * 1024.0))

        DispatchQueue.main.async {
            self.phase = .downloading(manifest: manifest, progress: progress, downloadedMB: dlMB, totalMB: totMB)
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let manifest = downloadingManifest else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DispatchQueue.main.async {
                self.phase = .error("下载更新包失败 (HTTP \(http.statusCode))")
            }
            return
        }
        installDownloadedZip(at: location, manifest: manifest)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.phase = .error("下载中断: \(error.localizedDescription)")
        }
    }
}
