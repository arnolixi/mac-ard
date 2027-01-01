import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Security

/// macOS 屏幕录制与辅助功能 (TCC) 权限状态管理、旧版签名缓存自动迁移与一键重置引导
public final class PermissionsManager: ObservableObject {
    public static let shared = PermissionsManager()

    private static let migratedDesignatedReqKey = "macard.tcc.migratedDesignatedReq"
    private static let promptOnNextLaunchKey = "macard.tcc.promptOnNextLaunch"

    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false

    private var didRequestScreenCaptureInThisProcess = false
    private var activeObserver: NSObjectProtocol?
    private var pendingGrantPollTimer: DispatchSourceTimer?

    private init() {
        refresh()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        pendingGrantPollTimer?.cancel()
    }

    /// 应用启动最早期调用（早于任何 TCC 弹窗请求）：
    /// 当从旧版（Ad-hoc 或其他本地证书）首次升级到当前固定发行证书时，若某项权限返回 false，
    /// 自动通过 `tccutil reset` 清理残留的旧 `csreq` 指纹记录，消除「系统设置开关显示已开启但内核仍拒绝 (-67050)」的假开启陷阱。
    public func migrateStaleTCCIfNeeded() {
        guard let bundleID = Bundle.main.bundleIdentifier,
              Bundle.main.bundleURL.pathExtension == "app" else {
            return
        }

        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        if let currentReq = Self.currentDesignatedRequirement(), !currentReq.isEmpty {
            let previousReq = UserDefaults.standard.string(forKey: Self.migratedDesignatedReqKey)
            if previousReq != currentReq {
                if !screenOK {
                    Self.runTCCUtilReset(services: ["ScreenCapture"], bundleID: bundleID)
                }
                if !axOK {
                    Self.runTCCUtilReset(services: ["Accessibility", "ListenEvent", "PostEvent"], bundleID: bundleID)
                }
                UserDefaults.standard.set(currentReq, forKey: Self.migratedDesignatedReqKey)
            }
        }

        if UserDefaults.standard.bool(forKey: Self.promptOnNextLaunchKey) {
            UserDefaults.standard.removeObject(forKey: Self.promptOnNextLaunchKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self else { return }
                self.refresh()
                if !CGPreflightScreenCaptureAccess() {
                    self.promptScreenRecording()
                }
                if !AXIsProcessTrusted() {
                    self.promptAccessibility()
                }
            }
        }
    }

    public func refresh() {
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()
        let applyState = { [weak self] in
            guard let self else { return }
            if self.hasScreenRecording != screenOK {
                self.hasScreenRecording = screenOK
            }
            if self.hasAccessibility != axOK {
                self.hasAccessibility = axOK
            }
            self.updatePendingGrantPollTimer(allGranted: screenOK && axOK)
        }
        if Thread.isMainThread {
            applyState()
        } else {
            DispatchQueue.main.async(execute: applyState)
        }
    }

    /// 同一进程生命周期内仅调用一次 `CGRequestScreenCaptureAccess()`，防止被控连接与手动按钮重复触发系统提示
    public func requestScreenCaptureAccessOncePerProcess() {
        let work = { [weak self] in
            guard let self else { return }
            guard !CGPreflightScreenCaptureAccess(), !self.didRequestScreenCaptureInThisProcess else { return }
            self.didRequestScreenCaptureInThisProcess = true
            _ = CGRequestScreenCaptureAccess()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.refresh()
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    public func promptScreenRecording() {
        requestScreenCaptureAccessOncePerProcess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refresh()
        }
    }

    public func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refresh()
        }
    }

    /// 一键清理当前未通过校验的旧版 TCC 签名缓存并以全新 PID 重启应用重新触发系统授权：
    /// 解决 macOS `CGRequestScreenCaptureAccess()` 单进程仅注册一次及系统设置旧条目开关不更新 `csreq` 的限制。
    @discardableResult
    public func resetLocalTCCAndReauthorize() -> (Bool, String) {
        precondition(Thread.isMainThread)
        guard !EmergencyPauseStore.shared.isPaused else { return (false, "本机处于紧急暂停状态") }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.macard.unified"
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        var servicesToReset: [String] = []
        if !screenOK {
            servicesToReset.append("ScreenCapture")
        }
        if !axOK {
            servicesToReset.append(contentsOf: ["Accessibility", "ListenEvent", "PostEvent"])
        }
        if servicesToReset.isEmpty {
            refresh()
            return (true, "已拥有所需权限，无需重启")
        }

        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            if !screenOK { promptScreenRecording() }
            if !axOK { promptAccessibility() }
            return (true, "已打开系统授权设置")
        }

        guard AppShutdown.shared.prepareForExit() else {
            AppShutdown.shared.cancelExit()
            return (false, "显示器尚未恢复，已取消权限重置")
        }
        guard Self.runTCCUtilReset(services: servicesToReset, bundleID: bundleID) else {
            AppShutdown.shared.cancelExit()
            return (false, "系统未能重置权限，请在本机检查隐私设置")
        }
        UserDefaults.standard.set(true, forKey: Self.promptOnNextLaunchKey)
        UserDefaults.standard.synchronize()

        // 参数独立传递。只有当前 PID 真正退出后才重启，超时不强杀、不再启动第二实例。
        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/bin/bash")
        runner.arguments = ["-c", Self.waitForExitScript, "MacARD-relaunch",
                            String(ProcessInfo.processInfo.processIdentifier), bundleURL.path]
        runner.standardInput = FileHandle.nullDevice
        runner.standardOutput = FileHandle.nullDevice
        runner.standardError = FileHandle.nullDevice
        do {
            try runner.run()
        } catch {
            AppShutdown.shared.cancelExit()
            return (false, "自动重启失败，请手动重启 MacARD")
        }
        NSApplication.shared.terminate(nil)
        return (true, "已请求重启并重新授权")
    }

    static let waitForExitScript = """
    trap '' HUP
    for ((n=0; n<150; n++)); do
        if ! kill -0 "$1" 2>/dev/null; then
            exec /usr/bin/open "$2"
        fi
        /bin/sleep 0.2
    done
    exit 1
    """

    // MARK: - Private Helpers

    /// 当仍有权限未开启时，以极低开销 (2s) 轮询一次预检，确保用户在系统设置勾选后无需切回窗口也能即时变绿
    private func updatePendingGrantPollTimer(allGranted: Bool) {
        if allGranted {
            pendingGrantPollTimer?.cancel()
            pendingGrantPollTimer = nil
            return
        }
        guard pendingGrantPollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(400))
        timer.setEventHandler { [weak self] in
            self?.refresh()
        }
        timer.resume()
        pendingGrantPollTimer = timer
    }

    private static func currentDesignatedRequirement() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req else { return nil }
        var reqStr: CFString?
        guard SecRequirementCopyString(req, [], &reqStr) == errSecSuccess, let reqStr else { return nil }
        return reqStr as String
    }

    @discardableResult
    private static func runTCCUtilReset(services: [String], bundleID: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/tccutil") else { return false }
        var succeeded = true
        for service in services {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", service, bundleID]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 && (service == "ScreenCapture" || service == "Accessibility") {
                    succeeded = false
                }
            } catch {
                return false
            }
        }
        return succeeded
    }
}
