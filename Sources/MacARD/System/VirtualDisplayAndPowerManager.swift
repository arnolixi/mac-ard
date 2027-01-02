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
///    - 所有挂载与卸载操作均通过独立串行 `topologyQueue` 严格排队，并保存多物理屏原主屏与空间坐标排列，断开、退出或异常重启后按记录恢复
public final class VirtualDisplayAndPowerManager {
    public static let shared = VirtualDisplayAndPowerManager()

    public enum VirtualDisplayRole: String, Codable, Sendable {
        case disabled
        case primaryTakeover
    }

    private static let virtualVendorID: UInt32 = 0x4152
    private let journal = DisplayRecoveryJournal.shared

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
    private let isolationLock = NSLock()
    private var isolation = DisplayIsolationCheck()
    private var privacyObserver: (() -> Void)?
    private var observingDisplays = false

    var privacyIsolation: DisplayIsolationState { isolationLock.withLock { isolation.state } }
    var onPrivacyIsolationChanged: (() -> Void)? {
        get { isolationLock.withLock { privacyObserver } }
        set { isolationLock.withLock { privacyObserver = newValue } }
    }

    // CoreGraphics CGVirtualDisplay 实例强引用
    private var virtualDisplayObject: AnyObject?
    private var activeVirtualDisplayID: CGDirectDisplayID = 0
    // 物理屏尚未恢复时只保留引用。新会话必须经拓扑队列重新确认独占，不能直接使用这块屏幕。
    private var restorationFallback: (display: AnyObject, id: CGDirectDisplayID)?
    private var activeRole: VirtualDisplayRole = .disabled
    private var lastRecoveryScreens = Set<CGDirectDisplayID>()
    private var lastPhysicalReEnableUptime: TimeInterval = 0
    // 仅在 topologyQueue 变更。新挂载或显式恢复使上一轮的延迟重试失效。
    private var restorationGeneration: UInt64 = 0
    private var onPhysicalRecovery: (() -> Void)?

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

    // MARK: - Privacy isolation

    // CoreGraphics 可在提交事务的线程内回调。这里只关闭远程访问门控，绝不在回调里读/写显示配置。
    private static let displayChanged: CGDisplayReconfigurationCallBack = { _, flags, _ in
        VirtualDisplayAndPowerManager.shared.displayConfigurationChanged(configurationBegan: flags.contains(.beginConfigurationFlag))
    }

    func observeDisplayChanges() {
        guard !observingDisplays else { return }
        observingDisplays = CGDisplayRegisterReconfigurationCallback(Self.displayChanged, nil) == .success
    }

    func stopObservingDisplayChanges() {
        interruptPrivacyIsolation()
        guard observingDisplays else { return }
        CGDisplayRemoveReconfigurationCallback(Self.displayChanged, nil)
        observingDisplays = false
    }

    /// 仅由交互式隐私会话调用。屏幕墙独自使用无头虚拟屏时不主动断开新接入的显示器。
    func beginPrivacyIsolation() {
        guard let id = virtualDisplayID,
              let ticket = isolationLock.withLock({ isolation.begin(id) }) else { return }
        publishIsolationChange(ticket)
        scheduleIsolationCheck(ticket)
    }

    func displayConfigurationChanged(configurationBegan: Bool? = nil, audit: DisplayIsolationCheck.Ticket? = nil) {
        guard let ticket = isolationLock.withLock({ () -> DisplayIsolationCheck.Ticket? in
            if let audit, isolation.ticket != audit || isolation.state != .isolated { return nil }
            return isolation.changed(configurationBegan: configurationBegan)
        }) else { return }
        publishIsolationChange(ticket)
        scheduleIsolationCheck(ticket)
    }

    func interruptPrivacyIsolation() {
        isolationLock.withLock { isolation.interrupt() }
    }

    private func endPrivacyIsolation() {
        isolationLock.withLock { isolation.end() }
    }

    private func publishIsolationChange(_ ticket: DisplayIsolationCheck.Ticket) {
        let state = privacyIsolation
        if state.blocksRemoteAccess { onPrivacyIsolationChanged?() }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isolationLock.withLock({ self.isolation.ticket == ticket && self.isolation.state == state }) else { return }
            CurtainOverlayController.shared.refreshPrivacyProtection()
            if state == .isolated { self.onPrivacyIsolationChanged?() }
        }
    }

    private func scheduleIsolationCheck(_ ticket: DisplayIsolationCheck.Ticket) {
        topologyQueue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            guard let self, let revision = self.isolationLock.withLock({
                self.isolation.state == .checking && self.isolation.ticket == ticket ? self.isolation.revision : nil
            }) else { return }
            let reading = self.isolationReading(ticket.displayID)
            let action = self.isolationLock.withLock {
                self.isolation.observe(reading, for: ticket, revision: revision)
            }
            switch action {
            case .ignored:
                return
            case .checkAgain:
                self.scheduleIsolationCheck(ticket)
            case .detach(let ids):
                // 只对稳定出现的非镜像扩展屏尝试一次，保留原虚拟屏 ID、分辨率和恢复记录。
                guard self.isChecking(ticket) else { return }
                let ok = self.virtualDisplayID == ticket.displayID &&
                    self.detachPhysicalDisplays(keepingVirtualID: ticket.displayID,
                        originalLayout: ids.map(self.snapshotDisplay), verification: (ticket, ids, revision))
                if ok {
                    self.scheduleIsolationCheck(ticket)
                } else if self.isolationLock.withLock({ self.isolation.fail(ticket) }) == .completed {
                    self.publishIsolationChange(ticket)
                }
            case .completed:
                self.publishIsolationChange(ticket)
                if self.privacyIsolation == .isolated { self.scheduleIsolationAudit(ticket) }
            }
        }
    }

    private func isChecking(_ ticket: DisplayIsolationCheck.Ticket) -> Bool {
        isolationLock.withLock { isolation.ticket == ticket && isolation.state == .checking }
    }

    /// 弥补通知遗漏。稳定期间只读拓扑，不切换显示模式、不重建画面。
    private func scheduleIsolationAudit(_ ticket: DisplayIsolationCheck.Ticket) {
        topologyQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.isolationLock.withLock({
                self.isolation.ticket == ticket && self.isolation.state == .isolated
            }) else { return }
            if self.isolationReading(ticket.displayID) == .exclusive {
                self.scheduleIsolationAudit(ticket)
            } else {
                self.displayConfigurationChanged(audit: ticket)
            }
        }
    }

    private func isolationReading(_ id: UInt32) -> DisplayIsolationReading {
        // 必须检查 online 列表。镜像从屏可能不会出现在 NSScreen.screens 或 active 列表里。
        var ids = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { return .unknown }
        let online = Set(ids.prefix(Int(count)))
        guard online.count == count,
              !online.contains(where: { $0 != id && CGDisplayVendorNumber($0) == Self.virtualVendorID }) else { return .unknown }
        let mirrored = online.contains {
            CGDisplayIsInMirrorSet($0) != 0 || CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay
        }
        return DisplayIsolationReading(virtualID: id, online: online, drawable: isDrawable(id), mirrored: mirrored)
    }

    /// 启动时重试恢复上次异常退出或未能重新上线的物理屏。
    public func restoreDisconnectedPhysicalDisplaysIfNeeded() {
        runOnTopologyQueueSync {
            guard virtualDisplayID == nil else { return }
            disableVirtualDisplayOnTopologyQueue()
        }
    }

    /// 热插拔时允许此前断开的屏幕补做恢复。自身造成的重复通知不重置重试预算。
    func retryRecoveryAfterDisplayChange() {
        topologyQueue.async { [weak self] in
            guard let self, !self.isVirtualDisplayActive else { return }
            let ready = Set(self.allPhysicalDisplayIDs().filter(self.isDrawable))
            guard ready != self.lastRecoveryScreens else { return }
            self.lastRecoveryScreens = ready
            if !self.journal.state.layout.isEmpty { self.disableVirtualDisplayOnTopologyQueue() }
            DisplayHiDPIManager.shared.restoreInitialModesIfNeeded(includeCurrentSession: false)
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
        interruptPrivacyIsolation()
        topologyQueue.async(execute: action)
    }

    /// 在串行拓扑队列异步挂载独占 2K HiDPI 虚拟主屏，0ms 阻塞网络与输入控制队列
    public func enableVirtualDisplayAsync(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440,
        completion: @escaping (Bool, CGDirectDisplayID, String) -> Void
    ) {
        endPrivacyIsolation()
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

    public func disableVirtualDisplayAsync(reporting completion: @escaping (Bool) -> Void,
                                           whenRecovered: (() -> Void)? = nil) {
        endPrivacyIsolation()
        topologyQueue.async {
            self.onPhysicalRecovery = nil
            let restored = self.disableVirtualDisplayOnTopologyQueue()
            completion(restored)
            if !restored {
                // 之前会话的屏幕集合不能吞掉本次同一台显示器重新接入的通知。
                self.lastRecoveryScreens.removeAll()
                self.onPhysicalRecovery = whenRecovered
                self.notifyPhysicalRecoveryIfReady(restored: false)
            }
        }
    }

    /// 初次恢复可能还在等链路训练。只唤醒同一轮等待者一次，拔掉的副屏仍保留恢复记录。
    private func notifyPhysicalRecoveryIfReady(restored: Bool) {
        guard let ready = onPhysicalRecovery, restored || safeToExit(topologyRestored: false) else { return }
        onPhysicalRecovery = nil
        ready()
    }

    /// 同步创建或切换独占原生 Retina HiDPI 虚拟主显示屏（内部自动转发至串行拓扑队列）
    @discardableResult
    public func enableVirtualDisplay(
        role: VirtualDisplayRole = .primaryTakeover,
        preferredLogicalWidth: Int = 2560,
        preferredLogicalHeight: Int = 1440
    ) -> (Bool, CGDirectDisplayID, String) {
        endPrivacyIsolation()
        return runOnTopologyQueueSync {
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
        endPrivacyIsolation()
        return runOnTopologyQueueSync {
            onPhysicalRecovery = nil
            return disableVirtualDisplayOnTopologyQueue(requirePhysicalDisplay: requirePhysicalDisplay)
        }
    }

    func safeToExit(topologyRestored: Bool) -> Bool {
        runOnTopologyQueueSync {
            guard !isVirtualDisplayActive, !isRestoringPhysicalDisplays else { return false }
            let physical = allPhysicalDisplayIDs()
            return journal.safeToExit(topologyRestored: topologyRestored,
                                      online: physical.map(SavedDisplay.current),
                                      hasDrawablePhysicalDisplay: physical.contains(where: isDrawable),
                                      layoutMatches: matchesLayout)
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
        onPhysicalRecovery = nil
        restorationGeneration &+= 1
        _ = CGMainDisplayID()
        if role == .disabled {
            let restored = disableVirtualDisplayOnTopologyQueue()
            return (restored, CGMainDisplayID(), restored ? "已关闭虚拟显示屏并恢复物理显示器" : "物理显示器尚未全部恢复")
        }

        // 创建新虚拟屏时 WindowServer 可能先调整主屏或镜像关系，必须在创建前取原始排列。
        let originalLayout = allPhysicalDisplayIDs().map(snapshotDisplay)
        let (existing, existingID) = lock.withLock {
            (virtualDisplayObject ?? restorationFallback?.display, restorationFallback?.id ?? activeVirtualDisplayID)
        }
        if let existing {
            return activateDisplay(existing, id: existingID, role: role, originalLayout: originalLayout,
                                   width: preferredLogicalWidth, height: preferredLogicalHeight)
        }

        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let setCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return (false, 0, "当前 macOS 系统不支持原生 CGVirtualDisplay")
        }
        // 私有接口可能随系统版本改变。先核对实际 setter 和方法，缺少任一项就不改物理屏。
        let descriptorKeys = ["Name", "MaxPixelsWide", "MaxPixelsHigh", "SizeInMillimeters", "VendorID",
                              "ProductID", "SerialNum", "RedPrimary", "GreenPrimary", "BluePrimary", "WhitePoint", "Queue"]
        guard descriptorKeys.allSatisfy({ descCls.instancesRespond(to: NSSelectorFromString("set" + $0 + ":")) }),
              setCls.instancesRespond(to: NSSelectorFromString("setHiDPI:")),
              setCls.instancesRespond(to: NSSelectorFromString("setModes:")),
              dispCls.instancesRespond(to: NSSelectorFromString("displayID")),
              let modeAlloc = class_getClassMethod(modeCls, NSSelectorFromString("alloc")),
              let modeInit = class_getInstanceMethod(modeCls, NSSelectorFromString("initWithWidth:height:refreshRate:")),
              let displayAlloc = class_getClassMethod(dispCls, NSSelectorFromString("alloc")),
              let displayInit = class_getInstanceMethod(dispCls, NSSelectorFromString("initWithDescriptor:")),
              let apply = class_getInstanceMethod(dispCls, NSSelectorFromString("applySettings:")) else {
            return (false, 0, "当前 macOS 虚拟显示屏接口不兼容")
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

        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let makeMode: (UInt32, UInt32, Double) -> AnyObject? = { w, h, hz in
            typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
            guard let rawAlloc = unsafeBitCast(method_getImplementation(modeAlloc), to: AllocFn.self)(modeCls, method_getName(modeAlloc)),
                  let rawInit = unsafeBitCast(method_getImplementation(modeInit), to: InitModeFn.self)(rawAlloc, method_getName(modeInit), w, h, hz) else { return nil }
            return Unmanaged<AnyObject>.fromOpaque(rawInit).takeRetainedValue()
        }

        // 仅注册高清 Retina 2x 成对桌面分辨率，彻底剔除 1280x720 等会导致系统派生 640x360 / 800x450 模糊模式的低清档位
        let modes: [AnyObject?] = [
            makeMode(5120, 2880, 60.0), makeMode(2560, 1440, 60.0), // 2560x1440 (2K 16:9 HiDPI)
            makeMode(5120, 3200, 60.0), makeMode(2560, 1600, 60.0), // 2560x1600 (2K 16:10 HiDPI)
            makeMode(3840, 2160, 60.0), makeMode(1920, 1080, 60.0), // 1920x1080 (1080p HiDPI) & 4K
            makeMode(3840, 2400, 60.0), makeMode(1920, 1200, 60.0), // 1920x1200 (16:10 HiDPI)
            makeMode(3456, 2234, 60.0), makeMode(1728, 1117, 60.0), // 16" MacBook Pro 原生比例 HiDPI
            makeMode(3024, 1964, 60.0), makeMode(1512, 982, 60.0)   // 14" MacBook Pro 原生比例 HiDPI
        ]

        guard modes.allSatisfy({ $0 != nil }) else { return (false, 0, "虚拟显示屏不支持所需模式") }
        let settings = setCls.init()
        settings.setValue(1, forKey: "hiDPI")
        settings.setValue(modes.compactMap { $0 }, forKey: "modes")

        typealias InitDispFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        guard let rawDispAlloc = unsafeBitCast(method_getImplementation(displayAlloc), to: AllocFn.self)(dispCls, method_getName(displayAlloc)),
              let rawDisp = unsafeBitCast(method_getImplementation(displayInit), to: InitDispFn.self)(rawDispAlloc, method_getName(displayInit), desc) else {
            return (false, 0, "初始化 CGVirtualDisplay 实例失败")
        }
        let vDisp = Unmanaged<AnyObject>.fromOpaque(rawDisp).takeRetainedValue()

        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applied = unsafeBitCast(method_getImplementation(apply), to: ApplyFn.self)(vDisp, method_getName(apply), settings)

        let vID = (vDisp.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard applied, vID != 0 else {
            return (false, 0, "应用虚拟显示屏 HiDPI 模式失败")
        }

        return activateDisplay(vDisp, id: vID, role: role, originalLayout: originalLayout,
                               width: preferredLogicalWidth, height: preferredLogicalHeight)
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
                                 originalLayout: [DisplayRecoveryJournal.Layout],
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
        guard detachPhysicalDisplays(keepingVirtualID: id, originalLayout: originalLayout) else {
            return (false, 0, "物理显示器无法安全离线，已取消独占虚拟屏切换")
        }
        selectBestHiDPIMode(on: id, targetWidth: width, targetHeight: height)
        guard waitForDrawableDisplay(id), isolationReading(id) == .exclusive else {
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
        let hadVirtual = lock.withLock { virtualDisplayObject != nil || restorationFallback != nil }
        let layout = journal.state.layout
        guard hadVirtual || !layout.isEmpty else {
            return !requirePhysicalDisplay || hasDrawablePhysicalDisplay()
        }

        let online = allPhysicalDisplayIDs().map(SavedDisplay.current)
        let toReEnable = layout.sorted {
            ($0.origin == .zero && $0.mirrorSource == nil) && !($1.origin == .zero && $1.mirrorSource == nil)
        }.compactMap { $0.display.idForEnabling(in: online) }
        if !toReEnable.isEmpty {
            lock.withLock { lastPhysicalReEnableUptime = ProcessInfo.processInfo.systemUptime }
        }
        let pending = restorePhysicalDisplays(toReEnable)
        var complete = false
        defer {
            notifyPhysicalRecoveryIfReady(restored: complete)
            if !complete && !layout.isEmpty && retry < 3 {
                let token = restorationGeneration
                let delays: [TimeInterval] = [0.6, 1.5, 3.0]
                topologyQueue.asyncAfter(deadline: .now() + delays[retry]) { [weak self] in
                    guard let self, self.restorationGeneration == token else { return }
                    self.disableVirtualDisplayOnTopologyQueue(requirePhysicalDisplay: requirePhysicalDisplay,
                                                              retry: retry + 1)
                }
            }
        }

        // 原有物理屏都未恢复时保留唯一可用的显示通路。无头机器正常结束会话时仍可卸载。
        if (requirePhysicalDisplay || !layout.isEmpty), !hasDrawablePhysicalDisplay() {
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
            virtualDisplayObject = nil
            activeVirtualDisplayID = 0
            activeRole = .disabled
            return previous
        }
        withExtendedLifetime(oldDisplay) {}

        // 屏幕分批上线时先保留整组快照，以便恢复最后一块的坐标和原镜像关系。
        if !layout.isEmpty {
            DisplayHiDPIManager.shared.restoreInitialModesIfNeeded(includeCurrentSession: false)
            let partial = !pending.isEmpty || toReEnable.count != layout.count
            guard restoreLayout(layout, allowMissing: partial), !partial,
                  journal.update({ $0.layout.removeAll() }) else { return false }
        }
        complete = true
        return true
    }

    private func matchesLayout(_ position: DisplayLayoutPlan.Position) -> Bool {
        guard isDrawableOrMirrored(position.id) else { return false }
        guard let origin = position.origin else { return true } // 旧版只保留了屏幕编号
        guard CGDisplayMirrorsDisplay(position.id) == (position.mirror ?? kCGNullDirectDisplay) else { return false }
        return position.mirror != nil || CGDisplayBounds(position.id).origin == origin
    }

    private func restoreLayout(_ saved: [DisplayRecoveryJournal.Layout], allowMissing: Bool) -> Bool {
        let online = allPhysicalDisplayIDs().map(SavedDisplay.current)
        guard let plan = DisplayLayoutPlan(saved, online: online, allowMissing: allowMissing) else { return false }
        if plan.positions.allSatisfy(matchesLayout) { return true }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { return false }
        for position in plan.positions {
            guard let origin = position.origin else { continue }
            let mirror = position.mirror ?? kCGNullDirectDisplay
            if CGDisplayMirrorsDisplay(position.id) != mirror,
               CGConfigureDisplayMirrorOfDisplay(cfg, position.id, mirror) != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            if position.mirror == nil,
               CGConfigureDisplayOrigin(cfg, position.id, Int32(origin.x), Int32(origin.y)) != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
        }
        guard CGCompleteDisplayConfiguration(cfg, .forSession) == .success else { return false }
        return plan.positions.allSatisfy(matchesLayout)
    }

    private func isDrawableOrMirrored(_ id: CGDirectDisplayID) -> Bool {
        if isDrawable(id) { return true }
        let source = CGDisplayMirrorsDisplay(id)
        return CGDisplayIsOnline(id) != 0 && source != kCGNullDirectDisplay && isDrawable(source)
    }

    private func isDrawable(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
              let mode = CGDisplayCopyDisplayMode(id) else { return false }
        return mode.pixelWidth > 0 && mode.pixelHeight > 0
    }

    private func hasDrawablePhysicalDisplay() -> Bool {
        allPhysicalDisplayIDs().contains(where: isDrawable)
    }

    /// 事务提交后仍可能需要链路训练。未能确认上线的屏幕保留恢复记录，供退出或下次启动重试。
    private func restorePhysicalDisplays(_ ids: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        var pending = ids.filter { !isDrawableOrMirrored($0) }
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
            pending = ids.filter { !isDrawableOrMirrored($0) }
            if pending.isEmpty { break }
        }
        // 事务成功不代表 HDMI/DP 已完成链路训练。给尚无任何画面的物理屏留出上线时间。
        if !pending.isEmpty && !hasDrawablePhysicalDisplay() {
            let deadline = DispatchTime.now() + .seconds(2)
            repeat {
                Thread.sleep(forTimeInterval: 0.05)
                pending = ids.filter { !isDrawableOrMirrored($0) }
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

    private func snapshotDisplay(_ id: CGDirectDisplayID) -> DisplayRecoveryJournal.Layout {
        let mirror = CGDisplayMirrorsDisplay(id)
        return .init(display: .current(id), origin: CGDisplayBounds(id).origin,
                     mirrorSource: mirror == kCGNullDirectDisplay ? nil : .current(mirror))
    }

    private func detachPhysicalDisplays(keepingVirtualID virtualID: CGDirectDisplayID,
                                        originalLayout: [DisplayRecoveryJournal.Layout],
                                        verification: (ticket: DisplayIsolationCheck.Ticket, ids: Set<UInt32>, revision: UInt64)? = nil) -> Bool {
        guard let onlinePhysical = currentOnlinePhysicalDisplayIDs(excludingVirtualID: virtualID) else { return false }
        guard !onlinePhysical.isEmpty else { return true }
        func stillAuthorized() -> Bool {
            guard let verification else { return true }
            guard Set(onlinePhysical) == verification.ids,
                  isolationReading(virtualID) == .additional(verification.ids) else { return false }
            return isolationLock.withLock {
                isolation.state == .checking && isolation.ticket == verification.ticket &&
                    isolation.revision == verification.revision
            }
        }
        guard stillAuthorized() else { return false }
        // 不把虚拟桌面镜像给物理屏，无法完成独占切换时由调用方回滚。
        guard let setEnabled = Self.cgsConfigureDisplayEnabled else { return false }

        let snapshot = onlinePhysical.map { id in
            let current = SavedDisplay.current(id)
            return originalLayout.first { $0.display == current } ?? snapshotDisplay(id)
        }
        guard !snapshot.contains(where: { $0.mirrorSource?.id == virtualID }) else { return false }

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
        guard journal.rememberLayout(snapshot), stillAuthorized() else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        // CGCompleteDisplayConfiguration 即使失败也会使 cfg 失效。
        guard CGCompleteDisplayConfiguration(cfg, .forSession) == .success else { return false }
        let deadline = DispatchTime.now() + .seconds(1)
        repeat {
            if let verification, !isChecking(verification.ticket) { return false }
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
