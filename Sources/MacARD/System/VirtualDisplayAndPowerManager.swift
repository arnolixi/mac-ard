import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import ObjectiveC

/// 原生虚拟显示屏与电源保活/唤醒管理器：
/// 1. 防止被控 Mac 整机休眠断网（PreventUserIdleSystemSleep），并在连接接入瞬间通过 IOKit 唤醒休眠的显示图形栈
/// 2. 基于 macOS CoreGraphics 原生 CGVirtualDisplay 动态挂载支持 2560x1440 (2K HiDPI) 的虚拟显示屏：
///    当远程物理显示器关闭电源、MacBook 合盖、Mac mini 无头未接屏幕，或用户主动开启「虚拟显示屏模式」时，
///    依然能像 macOS 原生屏幕共享一样拥有一块常亮、高帧率、支持任意 HiDPI 缩放的完整桌面。
public final class VirtualDisplayAndPowerManager {
    public static let shared = VirtualDisplayAndPowerManager()

    public enum VirtualDisplayRole: String, Codable, Sendable {
        case disabled
        case primaryTakeover // 接管主桌面（物理屏关屏/无头/合盖或默认隐私防窥时，所有窗口与页面均在虚拟屏正常渲染）
    }

    private let lock = NSLock()
    private let vDisplayQueue = DispatchQueue(label: "com.macard.virtualdisplay")

    // CoreGraphics CGVirtualDisplay 实例强引用（置 nil 即由系统自动热拔出销毁）
    private var virtualDisplayObject: AnyObject?
    private var activeVirtualDisplayID: CGDirectDisplayID = 0
    private var activeRole: VirtualDisplayRole = .disabled
    private var mirroredPhysicalIDs: [CGDirectDisplayID] = []

    // IOKit 电源断言句柄
    private var systemSleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var hasSystemSleepAssertion = false
    private var displaySleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var hasDisplaySleepAssertion = false

    private init() {}

    // MARK: - Public Status

    public var isVirtualDisplayActive: Bool {
        lock.withLock { virtualDisplayObject != nil && activeVirtualDisplayID != 0 }
    }

    public var virtualDisplayID: CGDirectDisplayID? {
        lock.withLock {
            (virtualDisplayObject != nil && activeVirtualDisplayID != 0) ? activeVirtualDisplayID : nil
        }
    }

    public var currentRole: VirtualDisplayRole {
        lock.withLock { activeRole }
    }

    // MARK: - Power Assertions & Instant Display Wake

    /// 当被控端后台服务开启时保持系统与网卡在线不休眠（允许平时物理屏幕自动息屏节能）
    public func setPreventSystemIdleSleep(_ enabled: Bool) {
        lock.withLock {
            if enabled && !hasSystemSleepAssertion {
                var id = IOPMAssertionID(0)
                let res = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "MacARD Agent Background Ready" as CFString,
                    &id
                )
                if res == kIOReturnSuccess {
                    systemSleepAssertionID = id
                    hasSystemSleepAssertion = true
                }
            } else if !enabled && hasSystemSleepAssertion {
                IOPMAssertionRelease(systemSleepAssertionID)
                systemSleepAssertionID = IOPMAssertionID(0)
                hasSystemSleepAssertion = false
            }
        }
    }

    /// 瞬间通过 IOKit 声明本地用户活动唤醒已息屏的图形渲染管线，并在活跃物理屏远控期间阻止中途黑屏
    public func wakeAndHoldDisplayActive(_ holdActive: Bool) {
        if holdActive {
            var activityID = IOPMAssertionID(0)
            _ = IOPMAssertionDeclareUserActivity(
                "MacARD Remote Desktop Wake" as CFString,
                kIOPMUserActiveLocal,
                &activityID
            )
        }

        lock.withLock {
            if holdActive && !hasDisplaySleepAssertion {
                var id = IOPMAssertionID(0)
                let res = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "MacARD Active Screen Stream" as CFString,
                    &id
                )
                if res == kIOReturnSuccess {
                    displaySleepAssertionID = id
                    hasDisplaySleepAssertion = true
                }
            } else if !holdActive && hasDisplaySleepAssertion {
                IOPMAssertionRelease(displaySleepAssertionID)
                displaySleepAssertionID = IOPMAssertionID(0)
                hasDisplaySleepAssertion = false
            }
        }
    }

    /// 检测当前机器是否处于无可用活跃物理屏状态（如无头未插显示器、合盖或物理显示器持续休眠离线）
    public func needsAutomaticVirtualDisplay() -> Bool {
        if isVirtualDisplayActive { return false }

        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return true
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count > 0 else {
            return true
        }

        // 检查是否存在至少一块未处于休眠态的在线显示器
        let awakeDisplays = ids.prefix(Int(count)).filter { id in
            CGDisplayIsOnline(id) != 0 && CGDisplayIsAsleep(id) == 0
        }
        return awakeDisplays.isEmpty
    }

    // MARK: - Native CGVirtualDisplay Lifecycle

    /// 在专用虚拟屏队列异步挂载 2K HiDPI 虚拟主屏，避免阻塞网络与输入控制队列
    public func enableVirtualDisplayAsync(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440,
        completion: @escaping (Bool, CGDirectDisplayID, String) -> Void
    ) {
        vDisplayQueue.async {
            let result = self.enableVirtualDisplay(
                role: role,
                preferredLogicalWidth: preferredLogicalWidth,
                preferredLogicalHeight: preferredLogicalHeight
            )
            completion(result.0, result.1, result.2)
        }
    }

    /// 创建或切换原生 5K Retina HiDPI 虚拟显示屏（默认激活 2560x1440 2K HiDPI）
    @discardableResult
    public func enableVirtualDisplay(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440
    ) -> (Bool, CGDirectDisplayID, String) {
        if role == .disabled {
            disableVirtualDisplay()
            return (true, CGMainDisplayID(), "已关闭虚拟显示屏并恢复物理显示器")
        }

        // 若已激活虚拟显示屏，仅按需调整主桌面镜像角色
        if let existingID = virtualDisplayID {
            configureMirrorTopology(virtualID: existingID, takeoverMain: role == .primaryTakeover)
            lock.withLock { activeRole = role }
            return (true, existingID, "已切换至 MacARD 虚拟显示屏")
        }

        // 记录挂载虚拟屏之前已有的物理显示器列表
        let existingPhysicalIDs = currentOnlineDisplayIDs()

        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let setCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return (false, 0, "当前 macOS 系统不支持原生 CGVirtualDisplay")
        }

        let desc = descCls.init()
        desc.setValue("MacARD Virtual Display", forKey: "name")
        desc.setValue(5120, forKey: "maxPixelsWide")
        desc.setValue(3200, forKey: "maxPixelsHigh")
        // 27 英寸 5K 标准物理尺寸，确保 macOS 计算出标准 Retina 2x DPI
        desc.setValue(NSValue(size: NSSize(width: 597, height: 336)), forKey: "sizeInMillimeters")
        desc.setValue(0x4152, forKey: "vendorID")
        desc.setValue(0x4402, forKey: "productID")
        desc.setValue(0x0001, forKey: "serialNum")
        desc.setValue(NSValue(point: NSPoint(x: 0.680, y: 0.320)), forKey: "redPrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.265, y: 0.690)), forKey: "greenPrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.150, y: 0.060)), forKey: "bluePrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.3127, y: 0.3290)), forKey: "whitePoint")
        desc.setValue(vDisplayQueue, forKey: "queue")

        let makeMode: (UInt32, UInt32, Double) -> AnyObject = { w, h, hz in
            let alloced = (modeCls as AnyObject).perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
            typealias InitModeFn = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject
            let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
            let imp = class_getMethodImplementation(modeCls, sel)!
            return unsafeBitCast(imp, to: InitModeFn.self)(alloced, sel, w, h, hz)
        }

        // 成对注册 2x 物理分辨率与 1x 逻辑分辨率，覆盖 16:9、16:10 及 MacBook Pro/Air 刘海全屏原生比例
        let modes: [AnyObject] = [
            makeMode(5120, 2880, 60.0), makeMode(2560, 1440, 60.0), // 2560x1440 (2K 16:9 HiDPI)
            makeMode(5120, 3200, 60.0), makeMode(2560, 1600, 60.0), // 2560x1600 (2K 16:10 HiDPI)
            makeMode(3840, 2160, 60.0), makeMode(1920, 1080, 60.0), // 1920x1080 (1080p HiDPI) & 4K
            makeMode(3840, 2400, 60.0), makeMode(1920, 1200, 60.0), // 1920x1200 (16:10 HiDPI)
            makeMode(3456, 2234, 60.0), makeMode(1728, 1117, 60.0), // 16" MacBook Pro 全屏原生比例 HiDPI
            makeMode(3024, 1964, 60.0), makeMode(1512, 982, 60.0),  // 14" MacBook Pro 全屏原生比例 HiDPI
            makeMode(2940, 1912, 60.0), makeMode(1470, 956, 60.0),  // MacBook Air 全屏原生比例 HiDPI
            makeMode(3360, 2100, 60.0), makeMode(1680, 1050, 60.0),
            makeMode(2880, 1800, 60.0), makeMode(1440, 900, 60.0)   // 1440x900 (MacBook HiDPI)
        ]

        let settings = setCls.init()
        settings.setValue(1, forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        let allocDisp = (dispCls as AnyObject).perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
        typealias InitDispFn = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        let initSel = NSSelectorFromString("initWithDescriptor:")
        let initImp = class_getMethodImplementation(dispCls, initSel)!
        guard let vDisp = unsafeBitCast(initImp, to: InitDispFn.self)(allocDisp, initSel, desc) else {
            return (false, 0, "初始化 CGVirtualDisplay 实例失败")
        }

        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applySel = NSSelectorFromString("applySettings:")
        let applyImp = class_getMethodImplementation(dispCls, applySel)!
        let applied = unsafeBitCast(applyImp, to: ApplyFn.self)(vDisp, applySel, settings)

        let vID = (vDisp.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard applied, vID != 0 else {
            return (false, 0, "应用虚拟显示屏 HiDPI 模式失败")
        }

        lock.withLock {
            self.virtualDisplayObject = vDisp
            self.activeVirtualDisplayID = vID
            self.activeRole = role
        }

        // 等待 WindowServer 完成虚拟显示器注册 (约 250ms)
        Thread.sleep(forTimeInterval: 0.26)

        // 若在等待注册期间已被外部调用 disableVirtualDisplay 取消，立即安全退出
        let stillActive = lock.withLock {
            self.virtualDisplayObject != nil && self.activeVirtualDisplayID == vID
        }
        guard stillActive else {
            return (false, 0, "虚拟显示屏挂载已取消")
        }

        // 默认将其切到首选的 2K HiDPI (2560x1440 HiDPI) 模式
        selectBestHiDPIMode(on: vID, targetWidth: preferredLogicalWidth, targetHeight: preferredLogicalHeight)

        // 若为「接管主桌面」模式且存在物理屏，将物理屏镜像到虚拟屏，使所有已打开的应用窗口与主桌面均由虚拟屏接管渲染
        if role == .primaryTakeover && !existingPhysicalIDs.isEmpty {
            configureMirrorTopology(virtualID: vID, physicalCandidates: existingPhysicalIDs, takeoverMain: true)
        }

        return (true, vID, "已启用虚拟显示屏 (\(preferredLogicalWidth)×\(preferredLogicalHeight) HiDPI)，关闭物理屏幕也可正常远控")
    }

    /// 卸载虚拟显示屏并无损恢复原有物理显示器排列
    public func disableVirtualDisplay() {
        let (hadVirtual, toUnmirror): (Bool, [CGDirectDisplayID]) = lock.withLock {
            let active = (virtualDisplayObject != nil)
            let mirrored = mirroredPhysicalIDs
            mirroredPhysicalIDs.removeAll()
            activeRole = .disabled
            return (active, mirrored)
        }

        guard hadVirtual else { return }

        if !toUnmirror.isEmpty {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let cfg = config {
                for physID in toUnmirror {
                    CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay)
                }
                CGCompleteDisplayConfiguration(cfg, .forSession)
            }
        }

        lock.withLock {
            virtualDisplayObject = nil
            activeVirtualDisplayID = 0
        }
    }

    // MARK: - Private Helpers

    private func currentOnlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let vID = virtualDisplayID
        return ids.prefix(Int(count)).filter { $0 != vID }
    }

    private func selectBestHiDPIMode(on displayID: CGDirectDisplayID, targetWidth: Int, targetHeight: Int) {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: kCFBooleanTrue!] as CFDictionary
        guard let allModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else { return }

        let target = allModes.first(where: {
            $0.width == targetWidth && $0.height == targetHeight && $0.pixelWidth > $0.width
        }) ?? allModes.first(where: {
            $0.width == 2560 && $0.height == 1440 && $0.pixelWidth > $0.width
        }) ?? allModes.first(where: {
            $0.pixelWidth > $0.width && $0.width >= 1920
        })

        guard let mode = target else { return }
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let cfg = config {
            if CGConfigureDisplayWithDisplayMode(cfg, displayID, mode, nil) == .success {
                CGCompleteDisplayConfiguration(cfg, .forSession)
            } else {
                CGCancelDisplayConfiguration(cfg)
            }
        }
    }

    private func configureMirrorTopology(
        virtualID: CGDirectDisplayID,
        physicalCandidates: [CGDirectDisplayID]? = nil,
        takeoverMain: Bool
    ) {
        let physList = physicalCandidates ?? currentOnlineDisplayIDs()
        guard !physList.isEmpty else { return }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { return }

        var newlyMirrored: [CGDirectDisplayID] = []
        if takeoverMain {
            for physID in physList where physID != virtualID {
                if CGConfigureDisplayMirrorOfDisplay(cfg, physID, virtualID) == .success {
                    newlyMirrored.append(physID)
                }
            }
        } else {
            for physID in physList where physID != virtualID {
                _ = CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay)
            }
        }

        if CGCompleteDisplayConfiguration(cfg, .forSession) == .success {
            lock.withLock {
                self.mirroredPhysicalIDs = newlyMirrored
            }
        }
    }
}
