import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import ObjectiveC

/// 原生虚拟显示屏与物理显示器独占离线管理器：
/// 1. 防止被控 Mac 整机休眠断网（PreventUserIdleSystemSleep）
/// 2. 基于 CoreGraphics CGVirtualDisplay 挂载支持 2560x1440 (2K HiDPI) 的虚拟主显示器
/// 3. 启用虚拟显示器期间，通过 SkyLight `CGSConfigureDisplayEnabled` 在会话层将所有其余物理显示器彻底离线禁用：
///    - macOS「系统设置 → 显示器」中仅保留唯一的 `MacARD Virtual Display`，其余物理显示器完全隐藏不可见
///    - 所有外接/内置物理显示器彻底断开视频扫描信号进入硬件待机休眠，鼠标与窗口绝不会滑出到不可见的副屏
///    - 所有挂载与卸载操作均通过独立串行 `topologyQueue` 严格排队，并保存多物理屏原主屏与空间坐标排列，断开/退出/崩溃重启时像素级无损还原
public final class VirtualDisplayAndPowerManager {
    public static let shared = VirtualDisplayAndPowerManager()

    public enum VirtualDisplayRole: String, Codable, Sendable {
        case disabled
        case primaryTakeover
    }

    private static let virtualVendorID: UInt32 = 0x4152
    private static let disabledDisplaysDefaultsKey = "macard.disabledPhysicalDisplayIDs"

    private typealias CGSConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private static let cgsConfigureDisplayEnabled: CGSConfigureDisplayEnabledFn? = {
        let rtld = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let sym = dlsym(rtld, "CGSConfigureDisplayEnabled") ?? dlsym(rtld, "SLSConfigureDisplayEnabled") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFn.self)
    }()

    private static let topologyQueueKey = DispatchSpecificKey<UInt8>()
    /// 专用串行拓扑事务队列（严禁传给 CGVirtualDisplayDescriptor，彻底隔离内部回调避免死锁，同时根除挂载与卸载并发竞态）
    private let topologyQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.macard.virtualdisplay.topology", qos: .userInitiated)
        q.setSpecific(key: topologyQueueKey, value: 1)
        return q
    }()
    /// 仅供 CGVirtualDisplayDescriptor 内部事件使用的独立回调队列
    private let cgCallbackQueue = DispatchQueue(label: "com.macard.virtualdisplay.cgcallback")

    private let lock = NSLock()

    // CoreGraphics CGVirtualDisplay 实例强引用
    private var virtualDisplayObject: AnyObject?
    private var activeVirtualDisplayID: CGDirectDisplayID = 0
    // 物理屏尚未恢复时只保留引用。新会话必须经拓扑队列重新确认独占，不能直接使用这块屏幕。
    private var restorationFallback: (display: AnyObject, id: CGDirectDisplayID)?
    private var activeRole: VirtualDisplayRole = .disabled
    private var disabledPhysicalIDs: [CGDirectDisplayID] = []
    private var savedPhysicalOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var lastPhysicalReEnableUptime: TimeInterval = 0
    // 仅在 topologyQueue 变更。新挂载或显式恢复使上一轮的延迟重试失效。
    private var restorationGeneration: UInt64 = 0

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

    var isRestoringPhysicalDisplays: Bool {
        lock.withLock { restorationFallback != nil }
    }

    public var virtualDisplayID: CGDirectDisplayID? {
        lock.withLock {
            (virtualDisplayObject != nil && activeVirtualDisplayID != 0) ? activeVirtualDisplayID : nil
        }
    }

    public var currentRole: VirtualDisplayRole {
        lock.withLock { activeRole }
    }

    /// 启动时重试恢复上次异常退出或未能重新上线的物理屏。
    public func restoreDisconnectedPhysicalDisplaysIfNeeded() {
        runOnTopologyQueueSync {
            guard virtualDisplayID == nil else { return }
            disableVirtualDisplayOnTopologyQueue()
        }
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

    /// 唤醒并保持活跃物理显示器常亮（仅在用户主动切换回物理屏模式时启用）
    public func wakeAndHoldDisplayActive(_ holdActive: Bool) {
        if holdActive {
            var activityID = IOPMAssertionID(0)
            _ = IOPMAssertionDeclareUserActivity(
                "MacARD Remote Desktop Wake" as CFString,
                kIOPMUserActiveLocal,
                &activityID
            )
        }
        preventDisplayIdleSleep(holdActive)
    }

    /// 独占虚拟屏只维持显示管线，避免发送唤醒物理屏的用户活动事件。
    public func preventDisplayIdleSleep(_ holdActive: Bool) {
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

        // 刚重新上线外接 HDMI/DP 物理显示器时，预留 2.5 秒链路训练窗口，避免误判为无头机器再次离线物理屏
        let sinceReEnable = ProcessInfo.processInfo.systemUptime - lock.withLock { lastPhysicalReEnableUptime }
        if sinceReEnable >= 0 && sinceReEnable < 2.5 {
            return false
        }

        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return true
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count > 0 else {
            return true
        }

        let awakeDisplays = ids.prefix(Int(count)).filter { id in
            CGDisplayIsOnline(id) != 0 && CGDisplayIsAsleep(id) == 0
        }
        return awakeDisplays.isEmpty
    }

    // MARK: - Serialized Native CGVirtualDisplay Lifecycle

    /// 手动切屏也与自动挂载、断线恢复按提交顺序执行。
    func enqueueDisplayAction(_ action: @escaping @Sendable () -> Void) {
        topologyQueue.async(execute: action)
    }

    /// 在串行拓扑队列异步挂载独占 2K HiDPI 虚拟主屏，0ms 阻塞网络与输入控制队列
    public func enableVirtualDisplayAsync(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440,
        completion: @escaping (Bool, CGDirectDisplayID, String) -> Void
    ) {
        topologyQueue.async {
            let result = self.enableVirtualDisplayOnTopologyQueue(
                role: role,
                preferredLogicalWidth: preferredLogicalWidth,
                preferredLogicalHeight: preferredLogicalHeight
            )
            completion(result.0, result.1, result.2)
        }
    }

    /// 在串行拓扑队列异步恢复物理显示器并卸载虚拟屏，严格与挂载操作排队，0ms 阻塞调用方队列
    public func disableVirtualDisplayAsync(completion: (() -> Void)? = nil) {
        disableVirtualDisplayAsync(reporting: { _ in completion?() })
    }

    public func disableVirtualDisplayAsync(reporting completion: @escaping (Bool) -> Void) {
        topologyQueue.async {
            completion(self.disableVirtualDisplayOnTopologyQueue())
        }
    }

    /// 同步创建或切换独占原生 Retina HiDPI 虚拟主显示屏（内部自动转发至串行拓扑队列）
    @discardableResult
    public func enableVirtualDisplay(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440
    ) -> (Bool, CGDirectDisplayID, String) {
        runOnTopologyQueueSync {
            enableVirtualDisplayOnTopologyQueue(
                role: role,
                preferredLogicalWidth: preferredLogicalWidth,
                preferredLogicalHeight: preferredLogicalHeight
            )
        }
    }

    /// 同步恢复所有被离线隐藏的物理显示器并卸载虚拟屏（用于应用退出或后台管控动作）
    @discardableResult
    public func disableVirtualDisplay(requirePhysicalDisplay: Bool = false) -> Bool {
        runOnTopologyQueueSync {
            disableVirtualDisplayOnTopologyQueue(requirePhysicalDisplay: requirePhysicalDisplay)
        }
    }

    /// 返回当前仍在线的真实物理显示器 ID（已被离线禁用的物理显示器不会出现在此列表中）
    public func allPhysicalDisplayIDs() -> [CGDirectDisplayID] {
        currentOnlinePhysicalDisplayIDs(excludingVirtualID: virtualDisplayID) ?? []
    }

    // MARK: - Private Topology Queue Implementation

    private func runOnTopologyQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.topologyQueueKey) != nil {
            return body()
        }
        return topologyQueue.sync(execute: body)
    }

    private func enableVirtualDisplayOnTopologyQueue(
        role: VirtualDisplayRole,
        preferredLogicalWidth: Int,
        preferredLogicalHeight: Int
    ) -> (Bool, CGDirectDisplayID, String) {
        restorationGeneration &+= 1
        _ = CGMainDisplayID()
        if role == .disabled {
            let restored = disableVirtualDisplayOnTopologyQueue()
            return (restored, CGMainDisplayID(), restored ? "已关闭虚拟显示屏并恢复物理显示器" : "物理显示器尚未全部恢复")
        }

        let (existing, existingID) = lock.withLock {
            (virtualDisplayObject ?? restorationFallback?.display, restorationFallback?.id ?? activeVirtualDisplayID)
        }
        if let existing {
            return activateDisplay(existing, id: existingID, role: role,
                                   width: preferredLogicalWidth, height: preferredLogicalHeight)
        }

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
        desc.setValue(NSValue(size: NSSize(width: 597, height: 336)), forKey: "sizeInMillimeters")
        desc.setValue(Self.virtualVendorID, forKey: "vendorID")
        desc.setValue(0x4402, forKey: "productID")
        desc.setValue(0x0001, forKey: "serialNum")
        desc.setValue(NSValue(point: NSPoint(x: 0.680, y: 0.320)), forKey: "redPrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.265, y: 0.690)), forKey: "greenPrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.150, y: 0.060)), forKey: "bluePrimary")
        desc.setValue(NSValue(point: NSPoint(x: 0.3127, y: 0.3290)), forKey: "whitePoint")
        desc.setValue(cgCallbackQueue, forKey: "queue")

        let makeMode: (UInt32, UInt32, Double) -> AnyObject = { w, h, hz in
            typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer
            typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer
            let allocSel = NSSelectorFromString("alloc")
            let initSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
            let rawAlloc = unsafeBitCast(method_getImplementation(class_getClassMethod(modeCls, allocSel)!), to: AllocFn.self)(modeCls, allocSel)
            let rawInit = unsafeBitCast(class_getMethodImplementation(modeCls, initSel)!, to: InitModeFn.self)(rawAlloc, initSel, w, h, hz)
            return Unmanaged<AnyObject>.fromOpaque(rawInit).takeRetainedValue()
        }

        // 仅注册高清 Retina 2x 成对桌面分辨率，彻底剔除 1280x720 等会导致系统派生 640x360 / 800x450 模糊模式的低清档位
        let modes: [AnyObject] = [
            makeMode(5120, 2880, 60.0), makeMode(2560, 1440, 60.0), // 2560x1440 (2K 16:9 HiDPI)
            makeMode(5120, 3200, 60.0), makeMode(2560, 1600, 60.0), // 2560x1600 (2K 16:10 HiDPI)
            makeMode(3840, 2160, 60.0), makeMode(1920, 1080, 60.0), // 1920x1080 (1080p HiDPI) & 4K
            makeMode(3840, 2400, 60.0), makeMode(1920, 1200, 60.0), // 1920x1200 (16:10 HiDPI)
            makeMode(3456, 2234, 60.0), makeMode(1728, 1117, 60.0), // 16" MacBook Pro 原生比例 HiDPI
            makeMode(3024, 1964, 60.0), makeMode(1512, 982, 60.0)   // 14" MacBook Pro 原生比例 HiDPI
        ]

        let settings = setCls.init()
        settings.setValue(1, forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        typealias AllocDispFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer
        typealias InitDispFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        let allocDispSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithDescriptor:")
        let rawDispAlloc = unsafeBitCast(method_getImplementation(class_getClassMethod(dispCls, allocDispSel)!), to: AllocDispFn.self)(dispCls, allocDispSel)
        guard let rawDisp = unsafeBitCast(class_getMethodImplementation(dispCls, initSel)!, to: InitDispFn.self)(rawDispAlloc, initSel, desc) else {
            return (false, 0, "初始化 CGVirtualDisplay 实例失败")
        }
        let vDisp = Unmanaged<AnyObject>.fromOpaque(rawDisp).takeRetainedValue()

        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applySel = NSSelectorFromString("applySettings:")
        let applyImp = class_getMethodImplementation(dispCls, applySel)!
        let applied = unsafeBitCast(applyImp, to: ApplyFn.self)(vDisp, applySel, settings)

        let vID = (vDisp.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard applied, vID != 0 else {
            return (false, 0, "应用虚拟显示屏 HiDPI 模式失败")
        }

        return activateDisplay(vDisp, id: vID, role: role, width: preferredLogicalWidth, height: preferredLogicalHeight)
    }

    // WindowServer 可能先分配 ID，再发布活动模式。仅在拓扑队列等待，不阻塞控制信道。
    private func waitForDrawableDisplay(_ id: CGDirectDisplayID) -> Bool {
        let deadline = DispatchTime.now() + .seconds(2)
        var previousMode: Int32?
        repeat {
            if CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
               let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth > 0, mode.pixelHeight > 0 {
                // 模式切换可能短暂返回旧尺寸，连续两次一致才继续。
                if previousMode == mode.ioDisplayModeID { return true }
                previousMode = mode.ioDisplayModeID
            } else {
                previousMode = nil
            }
            Thread.sleep(forTimeInterval: 0.04)
        } while DispatchTime.now() < deadline
        return false
    }

    private func activateDisplay(_ display: AnyObject, id: CGDirectDisplayID, role: VirtualDisplayRole,
                                 width: Int, height: Int) -> (Bool, CGDirectDisplayID, String) {
        // 首次创建与复用同样检查。失败时在释放候选屏之前还原可能已离线的物理屏。
        var committed = false
        defer {
            if !committed { disableVirtualDisplayOnTopologyQueue(fallback: (display, id)) }
            withExtendedLifetime(display) {}
        }

        guard id != 0, waitForDrawableDisplay(id) else {
            return (false, 0, "虚拟显示屏未能在 WindowServer 完成上线")
        }
        selectBestHiDPIMode(on: id, targetWidth: width, targetHeight: height)
        guard waitForDrawableDisplay(id) else {
            return (false, 0, "虚拟显示屏切换显示模式后不可用")
        }
        guard detachPhysicalDisplays(keepingVirtualID: id) else {
            return (false, 0, "物理显示器无法安全离线，已取消独占虚拟屏切换")
        }
        selectBestHiDPIMode(on: id, targetWidth: width, targetHeight: height)
        guard waitForDrawableDisplay(id), currentOnlinePhysicalDisplayIDs(excludingVirtualID: id)?.isEmpty == true else {
            return (false, 0, "切换后虚拟显示屏不可用，已取消独占模式")
        }

        lock.withLock {
            virtualDisplayObject = display
            activeVirtualDisplayID = id
            restorationFallback = nil
            activeRole = role
        }
        committed = true
        return (true, id, "已启用 MacARD 虚拟显示屏")
    }

    @discardableResult
    private func disableVirtualDisplayOnTopologyQueue(
        requirePhysicalDisplay: Bool = false, fallback: (AnyObject, CGDirectDisplayID)? = nil, retry: Int = 0
    ) -> Bool {
        restorationGeneration &+= 1
        _ = CGMainDisplayID()
        let (hadVirtual, toReEnable, originsSnapshot): (
            Bool, [CGDirectDisplayID], [CGDirectDisplayID: CGPoint]
        ) = lock.withLock {
            let active = virtualDisplayObject != nil || restorationFallback != nil
            var disabled = disabledPhysicalIDs
            let origins = savedPhysicalOrigins
            if let persisted = UserDefaults.standard.array(forKey: Self.disabledDisplaysDefaultsKey) as? [Int] {
                for raw in persisted where raw > 0 {
                    guard let id = CGDirectDisplayID(exactly: raw) else { continue }
                    if !disabled.contains(id) {
                        disabled.append(id)
                    }
                }
            }
            // 按原空间坐标排序：原 (0, 0) 主显示器排在首位，确保重新上线后原主显示器继续担任主屏
            disabled.sort { lhs, rhs in
                let lo = origins[lhs] ?? CGPoint(x: 99999, y: 99999)
                let ro = origins[rhs] ?? CGPoint(x: 99999, y: 99999)
                let lDist = hypot(lo.x, lo.y)
                let rDist = hypot(ro.x, ro.y)
                return lDist < rDist
            }
            if !disabled.isEmpty {
                lastPhysicalReEnableUptime = ProcessInfo.processInfo.systemUptime
            }
            return (active, disabled, origins)
        }

        guard hadVirtual || !toReEnable.isEmpty else {
            return !requirePhysicalDisplay || hasDrawablePhysicalDisplay()
        }

        // 1. 在虚拟屏尚未销毁前先把所有物理显示器重新启用上线，避免出现 0 屏幕空窗期
        let pending = restorePhysicalDisplays(toReEnable)
        persistDisabledDisplays(pending)

        if !pending.isEmpty, retry < 3 {
            let token = restorationGeneration
            let delays: [TimeInterval] = [0.6, 1.5, 3.0]
            topologyQueue.asyncAfter(deadline: .now() + delays[retry]) { [weak self] in
                guard let self, self.restorationGeneration == token else { return }
                self.disableVirtualDisplayOnTopologyQueue(requirePhysicalDisplay: requirePhysicalDisplay,
                                                          retry: retry + 1)
            }
        }

        // 原有物理屏都未恢复时保留唯一可用的显示通路。无头机器正常结束会话时仍可卸载。
        if (requirePhysicalDisplay || !pending.isEmpty), !hasDrawablePhysicalDisplay() {
            let candidate = fallback.flatMap { isDrawable($0.1) ? $0 : nil }
            lock.withLock {
                if let virtualDisplayObject {
                    restorationFallback = (virtualDisplayObject, activeVirtualDisplayID)
                } else if restorationFallback == nil {
                    restorationFallback = candidate
                }
                virtualDisplayObject = nil
                activeVirtualDisplayID = 0
                activeRole = .disabled
            }
            return false
        }

        // 2. 在锁外释放虚拟屏，避免 CoreGraphics 析构回调与状态读取互相等待。
        let oldDisplay = lock.withLock {
            let previous = virtualDisplayObject ?? restorationFallback?.display
            restorationFallback = nil
            disabledPhysicalIDs = pending
            savedPhysicalOrigins = originsSnapshot.filter { pending.contains($0.key) }
            virtualDisplayObject = nil
            activeVirtualDisplayID = 0
            activeRole = .disabled
            return previous
        }
        withExtendedLifetime(oldDisplay) {}

        // 3. 若原有多块物理显示器（如一横一竖双屏），校验并精准还原每块屏幕的原始相对坐标排列
        if toReEnable.count > 1 && !originsSnapshot.isEmpty {
            if !Thread.isMainThread {
                Thread.sleep(forTimeInterval: 0.08)
            }
            var originCfg: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&originCfg) == .success, let cfg = originCfg {
                var needsCommit = false
                for physID in toReEnable where CGDisplayIsOnline(physID) != 0 {
                    if let targetOrigin = originsSnapshot[physID] {
                        let curOrigin = CGDisplayBounds(physID).origin
                        if abs(curOrigin.x - targetOrigin.x) > 1 || abs(curOrigin.y - targetOrigin.y) > 1 {
                            if CGConfigureDisplayOrigin(cfg, physID, Int32(targetOrigin.x.rounded()), Int32(targetOrigin.y.rounded())) == .success {
                                needsCommit = true
                            }
                        }
                    }
                }
                if needsCommit {
                    _ = CGCompleteDisplayConfiguration(cfg, .forSession)
                } else {
                    CGCancelDisplayConfiguration(cfg)
                }
            }
        }
        return pending.isEmpty
    }

    private func isDrawable(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
              let mode = CGDisplayCopyDisplayMode(id) else { return false }
        return mode.pixelWidth > 0 && mode.pixelHeight > 0
    }

    private func hasDrawablePhysicalDisplay() -> Bool {
        allPhysicalDisplayIDs().contains(where: isDrawable)
    }

    private func persistDisabledDisplays(_ ids: [CGDirectDisplayID]) {
        if ids.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.disabledDisplaysDefaultsKey)
        } else {
            UserDefaults.standard.set(ids.map { Int($0) }, forKey: Self.disabledDisplaysDefaultsKey)
        }
    }

    /// 事务提交后仍可能需要链路训练。未能确认上线的屏幕保留恢复记录，供退出或下次启动重试。
    private func restorePhysicalDisplays(_ ids: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        var pending = ids.filter { !isDrawable($0) }
        guard !pending.isEmpty, let setEnabled = Self.cgsConfigureDisplayEnabled else { return pending }
        for attempt in 0..<3 {
            // 第一次尽量一起恢复；若某一块已经拔掉，不让它阻塞其他显示器。
            let batches = attempt == 0 ? [pending] : pending.map { [$0] }
            for batch in batches {
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { continue }
                var hasChanges = false
                for id in batch where setEnabled(cfg, id, true) == .success {
                    _ = CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
                    hasChanges = true
                }
                if hasChanges {
                    _ = CGCompleteDisplayConfiguration(cfg, .forSession)
                } else {
                    CGCancelDisplayConfiguration(cfg)
                }
            }
            Thread.sleep(forTimeInterval: 0.10)
            pending = ids.filter { !isDrawable($0) }
            if pending.isEmpty { break }
        }
        // 事务成功不代表 HDMI/DP 已完成链路训练。给尚无任何画面的物理屏留出上线时间。
        if !pending.isEmpty && !hasDrawablePhysicalDisplay() {
            let deadline = DispatchTime.now() + .seconds(2)
            repeat {
                Thread.sleep(forTimeInterval: 0.05)
                pending = ids.filter { !isDrawable($0) }
            } while pending.count == ids.count && DispatchTime.now() < deadline
        }
        return pending
    }

    private func currentOnlinePhysicalDisplayIDs(excludingVirtualID vID: CGDirectDisplayID?) -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count > 0 else { return nil }
        return ids.prefix(Int(count)).filter { id in
            id != vID && CGDisplayVendorNumber(id) != Self.virtualVendorID
        }
    }

    private func detachPhysicalDisplays(keepingVirtualID virtualID: CGDirectDisplayID) -> Bool {
        guard let onlinePhysical = currentOnlinePhysicalDisplayIDs(excludingVirtualID: virtualID) else { return false }
        guard !onlinePhysical.isEmpty else { return true }
        // 不把虚拟桌面镜像给物理屏，无法完成独占切换时由调用方回滚。
        guard let setEnabled = Self.cgsConfigureDisplayEnabled else { return false }

        var capturedOrigins: [CGDirectDisplayID: CGPoint] = [:]
        for physID in onlinePhysical {
            capturedOrigins[physID] = CGDisplayBounds(physID).origin
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { return false }
        guard CGConfigureDisplayOrigin(cfg, virtualID, 0, 0) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        for physID in onlinePhysical {
            _ = CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay)
            guard setEnabled(cfg, physID, false) == .success else {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
        }
        guard CGDisplayIsActive(virtualID) != 0 else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        // 先保存快照，再提交事务，确保提交后异常退出时仍可恢复。
        let persistedSnapshot = lock.withLock {
            for (id, pt) in capturedOrigins where savedPhysicalOrigins[id] == nil {
                savedPhysicalOrigins[id] = pt
            }
            for id in onlinePhysical where !disabledPhysicalIDs.contains(id) {
                disabledPhysicalIDs.append(id)
            }
            return disabledPhysicalIDs
        }
        persistDisabledDisplays(persistedSnapshot)
        // CGCompleteDisplayConfiguration 即使失败也会使 cfg 失效。
        guard CGCompleteDisplayConfiguration(cfg, .forSession) == .success else { return false }
        let deadline = DispatchTime.now() + .seconds(1)
        repeat {
            if currentOnlinePhysicalDisplayIDs(excludingVirtualID: virtualID)?.isEmpty == true,
               CGDisplayIsActive(virtualID) != 0 {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while DispatchTime.now() < deadline
        return false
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
        if let current = CGDisplayCopyDisplayMode(displayID),
           current.ioDisplayModeID == mode.ioDisplayModeID {
            return
        }

        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let cfg = config {
            if CGConfigureDisplayWithDisplayMode(cfg, displayID, mode, nil) == .success {
                CGCompleteDisplayConfiguration(cfg, .forSession)
            } else {
                CGCancelDisplayConfiguration(cfg)
            }
        }
    }
}
