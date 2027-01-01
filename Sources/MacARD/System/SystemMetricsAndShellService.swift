import AppKit
import ARDCore
import Darwin
import Foundation

/// 极低开销的内核级 CPU/内存指标采集与异步 Shell 命令/系统管控服务
public final class SystemMetricsAndShellService {
    public static let shared = SystemMetricsAndShellService()

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> OSStatus
    private static let coreDockNotify: CoreDockSendNotificationFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDockSendNotification") else {
            return nil
        }
        return unsafeBitCast(sym, to: CoreDockSendNotificationFn.self)
    }()

    private let cpuLock = NSLock()
    private var prevUserTicks: UInt64 = 0
    private var prevSysTicks: UInt64 = 0
    private var prevIdleTicks: UInt64 = 0
    private var prevNiceTicks: UInt64 = 0

    public let cachedChipModel: String
    public let cachedOSVersion: String

    private init() {
        self.cachedChipModel = Self.queryChipBrand()
        let v = ProcessInfo.processInfo.operatingSystemVersion
        self.cachedOSVersion = "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        _ = sampleCPUUsagePercent()
    }

    /// 采集完整遥测快照（耗时 < 1ms，零外部子进程开销）
    public func collectTelemetry(
        curtainActive: Bool,
        activeControllers: Int,
        videoStartupStatus: VideoStartupStatus? = nil
    ) -> SystemTelemetry {
        let (usedGB, totalGB) = sampleMemoryGB()
        let cpu = sampleCPUUsagePercent()
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        return SystemTelemetry(
            deviceId: AppSettings.shared.deviceId,
            hostName: hostName,
            userName: NSUserName(),
            osVersion: cachedOSVersion,
            chipModel: cachedChipModel,
            cpuUsagePercent: cpu,
            memoryUsedGB: usedGB,
            memoryTotalGB: totalGB,
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            accessibilityGranted: AXIsProcessTrusted(),
            curtainModeActive: curtainActive,
            virtualDisplayActive: VirtualDisplayAndPowerManager.shared.isVirtualDisplayActive,
            virtualDisplayID: VirtualDisplayAndPowerManager.shared.virtualDisplayID,
            activeControllerCount: activeControllers,
            displays: DisplayHiDPIManager.shared.listDisplays(),
            videoStartupStatus: videoStartupStatus
        )
    }

    /// 异步执行远程 UNIX / Shell 命令，支持超时与防管道死锁
    public func executeShell(_ request: ShellCommandRequest) async -> ShellCommandResponse {
        let start = DispatchTime.now()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-c", request.command]

                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                env["LANG"] = "en_US.UTF-8"
                process.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                let maxCaptureBytes = 512 * 1024
                let stateLock = NSLock()
                var outData = Data()
                var errData = Data()
                var timedOut = false
                let group = DispatchGroup()

                do {
                    try process.run()
                } catch {
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                    continuation.resume(returning: ShellCommandResponse(
                        requestId: request.requestId,
                        exitCode: -1,
                        stdout: "",
                        stderr: "启动 Shell 失败: \(error.localizedDescription)",
                        durationMs: ms
                    ))
                    return
                }

                let outReadHandle = outPipe.fileHandleForReading
                let errReadHandle = errPipe.fileHandleForReading

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    var localOut = Data()
                    do {
                        while let chunk = try outReadHandle.read(upToCount: 32 * 1024), !chunk.isEmpty {
                            if localOut.count < maxCaptureBytes {
                                localOut.append(chunk.prefix(maxCaptureBytes - localOut.count))
                            }
                        }
                    } catch {}
                    stateLock.withLock { outData = localOut }
                    group.leave()
                }

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    var localErr = Data()
                    do {
                        while let chunk = try errReadHandle.read(upToCount: 32 * 1024), !chunk.isEmpty {
                            if localErr.count < maxCaptureBytes {
                                localErr.append(chunk.prefix(maxCaptureBytes - localErr.count))
                            }
                        }
                    } catch {}
                    stateLock.withLock { errData = localErr }
                    group.leave()
                }

                let timeout = max(1.0, min(request.timeoutSeconds, 300.0))
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    stateLock.withLock { timedOut = true }
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                            if process.isRunning, pid > 0 {
                                _ = kill(pid, SIGKILL)
                            }
                            try? outReadHandle.close()
                            try? errReadHandle.close()
                        }
                    } else {
                        try? outReadHandle.close()
                        try? errReadHandle.close()
                    }
                }
                timer.resume()

                process.waitUntilExit()
                timer.cancel()
                group.wait()

                let (finalOut, finalErr, didTimeout) = stateLock.withLock { (outData, errData, timedOut) }
                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                let stdoutStr = String(data: finalOut, encoding: .utf8) ?? String(decoding: finalOut, as: UTF8.self)
                var stderrStr = String(data: finalErr, encoding: .utf8) ?? String(decoding: finalErr, as: UTF8.self)
                if didTimeout {
                    stderrStr += (stderrStr.isEmpty ? "" : "\n") + "[MacARD] 命令执行超时 (\(Int(timeout))s)，已自动终止。"
                }

                continuation.resume(returning: ShellCommandResponse(
                    requestId: request.requestId,
                    exitCode: didTimeout ? 124 : process.terminationStatus,
                    stdout: stdoutStr,
                    stderr: stderrStr,
                    durationMs: elapsedMs
                ))
            }
        }
    }

    /// 执行 ARD 经典管控动作（隐私虚拟屏、唤醒物理屏、锁屏、管理员弹窗）
    public func performAdminAction(
        _ req: AdminActionRequest,
        curtainHandler: @escaping (_ enabled: Bool, _ message: String?, _ stealthPureBlack: Bool) -> Void
    ) -> (Bool, String) {
        switch req.action {
        case .wakeDisplay:
            // 用户显式要求切回并重新上线所有物理屏幕
            VirtualDisplayAndPowerManager.shared.disableVirtualDisplay()
            curtainHandler(false, nil, false)
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-u", "-t", "2"]
            try? p.run()
            // 若机器为无头 Mac mini 无任何可用物理屏，自动回退挂载虚拟屏保证不断流
            if VirtualDisplayAndPowerManager.shared.needsAutomaticVirtualDisplay() {
                let (ok, _, msg) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
                return (ok, msg)
            }
            return (true, "已恢复上线并点亮所有远程物理显示器")

        case .sleepDisplay, .enableVirtualDisplayMain, .enableVirtualDisplayExtended:
            // 先挂载独占虚拟主屏并将所有物理屏从系统离线隐藏，再激活外部物理键鼠禁控
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(false)
            let (ok, _, message) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
            guard ok else { return (false, message) }
            curtainHandler(true, nil, true)
            return (true, message)

        case .disableVirtualDisplay:
            VirtualDisplayAndPowerManager.shared.disableVirtualDisplay()
            curtainHandler(false, nil, false)
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(true)
            return (true, "已关闭虚拟显示屏并恢复上线所有远程物理显示器")

        case .missionControl:
            return Self.triggerDockExposeNotification("com.apple.expose.awake", fallbackArgs: [])

        case .openAppLauncher:
            return Self.openRemoteAppLauncher()

        case .showDesktop:
            return Self.triggerDockExposeNotification("com.apple.showdesktop.awake", fallbackArgs: ["1"])

        case .applicationWindows:
            return Self.triggerDockExposeNotification("com.apple.expose.front.awake", fallbackArgs: ["2"])

        case .lockScreen:
            // 发送系统锁屏组合键 Ctrl + Cmd + Q (keyCode 12 = Q)
            if let src = CGEventSource(stateID: .hidSystemState),
               let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false) {
                let flags: CGEventFlags = [.maskControl, .maskCommand]
                down.flags = flags
                up.flags = flags
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return (true, "已触发远程系统锁屏")
            }
            return (false, "无法创建系统锁屏事件（请检查辅助功能权限）")

        case .enableCurtain:
            let hasCustomText = (req.message?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            curtainHandler(true, req.message, !hasCustomText)
            return (true, hasCustomText ? "已开启隐私遮罩" : "已开启远程物理屏幕纯黑防窥保护")

        case .disableCurtain:
            curtainHandler(false, nil, false)
            return (true, "已解除远程物理屏幕隐私遮罩")

        case .showMessage:
            return (false, "弹窗通知功能已精简移除")
        }
    }

    // MARK: - Native macOS Dock / Mission Control / App Launcher Triggers

    private static func triggerDockExposeNotification(_ notificationName: String, fallbackArgs: [String]) -> (Bool, String) {
        if let notify = coreDockNotify, notify(notificationName as CFString, nil) == noErr {
            return (true, "")
        }
        let mcPath = "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control"
        if FileManager.default.isExecutableFile(atPath: mcPath) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: mcPath)
            p.arguments = fallbackArgs
            try? p.run()
            return (true, "")
        }
        return (false, "无法调用远程系统调度中心")
    }

    private static func openRemoteAppLauncher() -> (Bool, String) {
        let fm = FileManager.default
        // 兼容 macOS 26+ (Apps.app) 与 macOS 14/15 (Launchpad.app)
        for appPath in ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"] where fm.fileExists(atPath: appPath) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: config, completionHandler: nil)
            return (true, "")
        }
        if let notify = coreDockNotify, notify("com.apple.launchpad.toggle" as CFString, nil) == noErr {
            return (true, "")
        }
        return (false, "无法打开远程应用启动器")
    }

    // MARK: - Mach Kernel Metrics

    private func sampleCPUUsagePercent() -> Double {
        var cpuInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0.0 }

        let user = UInt64(cpuInfo.cpu_ticks.0)
        let sys = UInt64(cpuInfo.cpu_ticks.1)
        let idle = UInt64(cpuInfo.cpu_ticks.2)
        let nice = UInt64(cpuInfo.cpu_ticks.3)

        cpuLock.lock()
        let dUser = user &- prevUserTicks
        let dSys = sys &- prevSysTicks
        let dIdle = idle &- prevIdleTicks
        let dNice = nice &- prevNiceTicks
        prevUserTicks = user
        prevSysTicks = sys
        prevIdleTicks = idle
        prevNiceTicks = nice
        cpuLock.unlock()

        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return 0.0 }
        let busy = Double(dUser + dSys + dNice)
        return min(100.0, max(0.0, (busy / Double(total)) * 100.0))
    }

    private func sampleMemoryGB() -> (Double, Double) {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let totalGB = totalBytes / (1024 * 1024 * 1024)

        var vmStat = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &vmStat) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return (0.0, totalGB)
        }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let usedPages = UInt64(vmStat.active_count)
            + UInt64(vmStat.wire_count)
            + UInt64(vmStat.compressor_page_count)
        let usedGB = Double(usedPages * UInt64(pageSize)) / (1024 * 1024 * 1024)
        return (min(totalGB, usedGB), totalGB)
    }

    private static func queryChipBrand() -> String {
        var size: Int = 0
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 {
                let str = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
                if !str.isEmpty { return str }
            }
        }
        #if arch(arm64)
        return "Apple Silicon"
        #else
        return "Intel Mac"
        #endif
    }
}
