import AppKit
import ARDCore
import CoreGraphics
import Foundation

/// 管理本机物理显示器枚举、逻辑坐标边界与 4K -> 2K HiDPI 缩放模式切换
public final class DisplayHiDPIManager {
    public static let shared = DisplayHiDPIManager()

    private let lock = NSLock()
    private let modeLock = NSLock()
    private let journal = DisplayRecoveryJournal.shared
    private var activeModeOverrides: Set<CGDirectDisplayID> = []
    /// 主线程缓存的屏幕本地化名称，避免后台遥测线程调用 DispatchQueue.main.sync 引发死锁
    private var cachedScreenNames: [CGDirectDisplayID: String] = [:]
    private var screenParametersObserver: NSObjectProtocol?

    private init() {
        if Thread.isMainThread {
            refreshScreenNamesOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshScreenNamesOnMain()
            }
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshScreenNamesOnMain()
        }
    }

    /// 获取所有活跃显示器及其支持的 HiDPI / 原生分辨率列表
    public func listDisplays() -> [RemoteDisplayDescriptor] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }

        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &activeIDs, &displayCount) == .success else {
            return []
        }

        let mainID = CGMainDisplayID()
        let screenNames = mapScreenNames()

        return activeIDs.prefix(Int(displayCount)).enumerated().map { index, displayID in
            let currentMode = CGDisplayCopyDisplayMode(displayID)
            let curW = currentMode?.width ?? CGDisplayPixelsWide(displayID)
            let curH = currentMode?.height ?? CGDisplayPixelsHigh(displayID)
            let curPW = currentMode?.pixelWidth ?? curW
            let curPH = currentMode?.pixelHeight ?? curH
            let curModeID = currentMode?.ioDisplayModeID ?? -1
            let curIsHiDPI = curPW > curW || curPH > curH

            let options = collectRecommendedModes(for: displayID, currentModeID: curModeID)
            let isVirtual = (displayID == VirtualDisplayAndPowerManager.shared.virtualDisplayID)
            let fallbackName = isVirtual ? "MacARD 虚拟显示屏" : (displayID == mainID ? "主显示器" : "外接显示器 \(index + 1)")
            let name = isVirtual ? "MacARD 虚拟显示屏" : (screenNames[displayID] ?? fallbackName)

            return RemoteDisplayDescriptor(
                displayID: displayID,
                name: name,
                isMain: displayID == mainID,
                currentWidth: curW,
                currentHeight: curH,
                currentPixelWidth: curPW,
                currentPixelHeight: curPH,
                isHiDPI: curIsHiDPI,
                availableModes: options
            )
        }
    }

    /// 切换指定显示器的分辨率 / HiDPI 缩放模式（例如在 4K 显示器上切为 2560x1440 2K HiDPI）
    public func applyDisplayMode(displayID: UInt32, modeID: Int32) -> (Bool, String) {
        modeLock.withLock {
            let physical = displayID != VirtualDisplayAndPowerManager.shared.virtualDisplayID
            if physical {
                guard let original = CGDisplayCopyDisplayMode(displayID)?.ioDisplayModeID else {
                    return (false, "无法读取物理屏原始分辨率")
                }
                if original != modeID, !journal.rememberMode(original, on: .current(displayID)) {
                    return (false, "无法保存原始分辨率，已取消切换")
                }
            }
            let result = configureMode(displayID: displayID, modeID: modeID)
            if result.0, physical { activeModeOverrides.insert(displayID) }
            return result
        }
    }

    private func configureMode(displayID: UInt32, modeID: Int32) -> (Bool, String) {
        let queryOpts: CFDictionary = [
            kCGDisplayShowDuplicateLowResolutionModes as String: kCFBooleanTrue!
        ] as CFDictionary

        guard let allModes = CGDisplayCopyAllDisplayModes(displayID, queryOpts) as? [CGDisplayMode] else {
            return (false, "无法读取显示器可用模式列表")
        }

        guard let targetMode = allModes.first(where: { $0.ioDisplayModeID == modeID }) else {
            return (false, "未找到目标显示模式 (modeID=\(modeID))")
        }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            return (false, "启动显示配置事务失败 (错误码: \(beginErr.rawValue))")
        }

        let cfgErr = CGConfigureDisplayWithDisplayMode(config, displayID, targetMode, nil)
        guard cfgErr == .success else {
            CGCancelDisplayConfiguration(config)
            return (false, "配置显示模式失败 (错误码: \(cfgErr.rawValue))")
        }

        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeErr == .success else {
            return (false, "提交显示配置失败 (错误码: \(completeErr.rawValue))")
        }

        let hiDPITag = (targetMode.pixelWidth > targetMode.width) ? "HiDPI" : "1x"
        return (true, "已切换至 \(targetMode.width)×\(targetMode.height) (\(hiDPITag))")
    }

    /// 恢复远程会话修改过的显示器初始分辨率
    public func restoreInitialModesIfNeeded(includeCurrentSession: Bool = true) {
        modeLock.withLock {
            if includeCurrentSession { activeModeOverrides.removeAll() }
            guard !journal.state.modes.isEmpty else { return }
            let online = VirtualDisplayAndPowerManager.shared.allPhysicalDisplayIDs().map(SavedDisplay.current)
            for entry in journal.state.modes {
                guard let id = entry.display.match(in: online), !activeModeOverrides.contains(id),
                      let current = CGDisplayCopyDisplayMode(id) else { continue }
                if current.ioDisplayModeID != entry.original {
                    guard configureMode(displayID: id, modeID: entry.original).0,
                          CGDisplayCopyDisplayMode(id)?.ioDisplayModeID == entry.original else { continue }
                }
                journal.update { $0.modes.removeAll { $0 == entry } }
            }
        }
    }

    /// 获取目标显示器的全局逻辑点坐标边界（供 CGEvent 键鼠注入使用，天然适配任意 HiDPI 缩放）
    public func logicalBounds(for displayID: UInt32?) -> CGRect {
        let target = displayID ?? CGMainDisplayID()
        let bounds = CGDisplayBounds(target)
        if bounds.width > 0 && bounds.height > 0 {
            return bounds
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    // MARK: - Private Helpers

    private func collectRecommendedModes(for displayID: CGDirectDisplayID, currentModeID: Int32) -> [DisplayModeOption] {
        let queryOpts: CFDictionary = [
            kCGDisplayShowDuplicateLowResolutionModes as String: kCFBooleanTrue!
        ] as CFDictionary

        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, queryOpts) as? [CGDisplayMode] else {
            return []
        }

        struct ModeKey: Hashable {
            let width: Int
            let height: Int
            let isHiDPI: Bool
        }

        var bestByKey: [ModeKey: CGDisplayMode] = [:]
        for mode in rawModes {
            guard mode.isUsableForDesktopGUI() else { continue }
            guard mode.width >= 1024 && mode.height >= 640 else { continue }

            let isHiDPI = mode.pixelWidth > mode.width || mode.pixelHeight > mode.height
            let key = ModeKey(width: mode.width, height: mode.height, isHiDPI: isHiDPI)

            if mode.ioDisplayModeID == currentModeID {
                bestByKey[key] = mode
                continue
            }

            if let existing = bestByKey[key] {
                if existing.ioDisplayModeID == currentModeID { continue }
                // 优先选择更高刷新率与更高底层渲染像素密度
                if mode.refreshRate > existing.refreshRate ||
                    (mode.refreshRate == existing.refreshRate && mode.pixelWidth > existing.pixelWidth) {
                    bestByKey[key] = mode
                }
            } else {
                bestByKey[key] = mode
            }
        }

        let options = bestByKey.values.map { mode in
            let isHiDPI = mode.pixelWidth > mode.width || mode.pixelHeight > mode.height
            return DisplayModeOption(
                modeID: mode.ioDisplayModeID,
                width: mode.width,
                height: mode.height,
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                refreshRate: Int(mode.refreshRate.rounded()),
                isHiDPI: isHiDPI,
                isCurrent: mode.ioDisplayModeID == currentModeID
            )
        }

        // 排序：HiDPI 模式优先（尤其是 2560x1440 / 1920x1080 等黄金 HiDPI 档位），再按宽度从大到小排序
        return options.sorted { lhs, rhs in
            if lhs.isHiDPI != rhs.isHiDPI {
                return lhs.isHiDPI && !rhs.isHiDPI
            }
            if lhs.width != rhs.width {
                return lhs.width > rhs.width
            }
            return lhs.height > rhs.height
        }
    }

    private func refreshScreenNamesOnMain() {
        var latest: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                latest[num.uint32Value] = screen.localizedName
            }
        }
        lock.withLock {
            cachedScreenNames = latest
        }
    }

    private func mapScreenNames() -> [CGDirectDisplayID: String] {
        if Thread.isMainThread {
            refreshScreenNamesOnMain()
        }
        return lock.withLock { cachedScreenNames }
    }
}
