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
        await CommandRunner.execute(request)
    }

    /// 执行 ARD 经典管控动作（隐私虚拟屏、唤醒物理屏、锁屏、管理员弹窗）
    public func performAdminAction(
        _ req: AdminActionRequest,
        curtainHandler: @escaping (_ enabled: Bool, _ message: String?, _ stealthPureBlack: Bool) -> Void
    ) -> (Bool, String) {
        switch req.action {
        case .wakeDisplay, .disableVirtualDisplay:
            let manager = VirtualDisplayAndPowerManager.shared
            manager.wakeAndHoldDisplayActive(true)
            let restored = manager.disableVirtualDisplay(requirePhysicalDisplay: true)
            curtainHandler(false, nil, false)
            guard restored else {
                manager.preventDisplayIdleSleep(false)
                return (false, "物理显示器尚未全部就绪，已解除本地输入锁定，请检查显示器连接后重试")
            }
            manager.wakeAndHoldDisplayActive(true)
            return (true, "已恢复上线远程物理显示器")

        case .sleepDisplay, .enableVirtualDisplayMain, .enableVirtualDisplayExtended:
            // 先挂载独占虚拟主屏并将所有物理屏从系统离线隐藏，再激活外部物理键鼠禁控
            VirtualDisplayAndPowerManager.shared.wakeAndHoldDisplayActive(false)
            let (ok, _, message) = VirtualDisplayAndPowerManager.shared.enableVirtualDisplay(role: .primaryTakeover)
            guard ok else { return (false, message) }
            curtainHandler(true, nil, true)
            return (true, message)

        case .missionControl:
            return Self.triggerDockExposeNotification("com.apple.expose.awake", fallbackArgs: [])

        case .openAppLauncher:
            return Self.openRemoteAppLauncher()

        case .showDesktop:
            return Self.triggerDockExposeNotification("com.apple.showdesktop.awake", fallbackArgs: ["1"])

        case .applicationWindows:
            return Self.triggerDockExposeNotification("com.apple.expose.front.awake", fallbackArgs: ["2"])

        case .lockScreen:
            guard AXIsProcessTrusted() else {
                return (false, "未发送锁屏请求，请先在远程 Mac 授予辅助功能权限")
            }
            if let src = CGEventSource(stateID: .privateState),
               let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false) {
                for event in [down, up] {
                    event.flags = [.maskControl, .maskCommand]
                    InputInjector.postTagged(event)
                }
                return (true, "已向远程系统发送锁屏请求，请确认锁屏画面")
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
