import AppKit
import ARDCore
import Darwin
import Foundation

/// 极低开销的内核级 CPU/内存指标采集与异步 Shell 命令/系统管控服务
public final class SystemMetricsAndShellService {
    public static let shared = SystemMetricsAndShellService()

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
        activeControllers: Int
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
            displays: DisplayHiDPIManager.shared.listDisplays()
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
                var outData = Data()
                var errData = Data()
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

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let handle = outPipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        if outData.count < maxCaptureBytes {
                            outData.append(chunk.prefix(maxCaptureBytes - outData.count))
                        }
                    }
                    group.leave()
                }

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let handle = errPipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        if errData.count < maxCaptureBytes {
                            errData.append(chunk.prefix(maxCaptureBytes - errData.count))
                        }
                    }
                    group.leave()
                }

                let timeout = max(1.0, min(request.timeoutSeconds, 300.0))
                var timedOut = false
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    if process.isRunning {
                        timedOut = true
                        process.terminate()
                    }
                }
                timer.resume()

                process.waitUntilExit()
                timer.cancel()
                group.wait()

                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                let stdoutStr = String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
                var stderrStr = String(data: errData, encoding: .utf8) ?? String(decoding: errData, as: UTF8.self)
                if timedOut {
                    stderrStr += (stderrStr.isEmpty ? "" : "\n") + "[MacARD] 命令执行超时 (\(Int(timeout))s)，已自动终止。"
                }

                continuation.resume(returning: ShellCommandResponse(
                    requestId: request.requestId,
                    exitCode: timedOut ? 124 : process.terminationStatus,
                    stdout: stdoutStr,
                    stderr: stderrStr,
                    durationMs: elapsedMs
                ))
            }
        }
    }

    /// 执行 ARD 经典管控动作（唤醒/休眠屏幕、锁屏、管理员弹窗）
    public func performAdminAction(
        _ req: AdminActionRequest,
        curtainHandler: @escaping (Bool, String?) -> Void
    ) -> (Bool, String) {
        switch req.action {
        case .wakeDisplay:
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-u", "-t", "2"]
            try? p.run()
            // 若物理显示器电源已关或无物理显示器无法唤醒，自动创建虚拟显示屏兜底
            if VirtualDisplayAndPowerManager.shared.needsAutomaticVirtualDisplay() {
                let (ok, _, msg) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
                return (ok, msg)
            }
            return (true, "已唤醒远程显示管线")

        case .sleepDisplay:
            // 开启虚拟主显示屏接管桌面并遮蔽物理屏，避免 pmset displaysleepnow 挂起 GPU 导致远程黑屏无法打开页面
            let (ok, _, _) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
            curtainHandler(true, "远程省电黑屏维护中")
            return (ok, "已切换至虚拟显示屏并黑屏遮蔽远程物理屏幕（远程仍可正常高清操作）")

        case .enableVirtualDisplayMain:
            let (ok, _, msg) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
            return (ok, msg)

        case .enableVirtualDisplayExtended:
            let (ok, _, msg) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .extendedScreen)
            return (ok, msg)

        case .disableVirtualDisplay:
            VirtualDisplayAndPowerManager.shared.disableVirtualDisplay()
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(true)
            return (true, "已关闭虚拟显示屏并切回物理显示器")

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
            curtainHandler(true, req.message)
            return (true, "已开启 ARD 窗帘隐私遮罩")

        case .disableCurtain:
            curtainHandler(false, nil)
            return (true, "已解除 ARD 窗帘隐私遮罩")

        case .showMessage:
            let text = (req.message?.isEmpty == false) ? req.message! : "管理员发来一条远程通知。"
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "来自远程管理员的消息"
                alert.informativeText = text
                alert.alertStyle = .informational
                alert.addButton(withTitle: "收到")
                alert.runModal()
            }
            return (true, "管理员消息已在远程屏幕弹出")
        }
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
