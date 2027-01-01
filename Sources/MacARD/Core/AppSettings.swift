import ARDCore
import Foundation

/// 网络队列只读取加锁后的值副本，不触碰 SwiftUI 的 @Published 存储。
struct AgentConfiguration: Sendable {
    var accessPasscode = ""
    var defaultPrivacyVirtualDisplay = true
    var clipboardSyncEnabled = true
}

final class AgentConfigurationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AgentConfiguration()

    var snapshot: AgentConfiguration { lock.withLock { value } }
    func update(_ change: (inout AgentConfiguration) -> Void) {
        lock.withLock { change(&value) }
    }
}

/// 全局轻量持久化配置（同时服务于本机被控守护端与主控端）
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let deviceId = "macard.deviceId"
        static let accessPasscode = "macard.accessPasscode"
        static let agentEnabled = "macard.agentEnabled"
        static let listenPort = "macard.listenPort"
        static let defaultPrivacyVirtualDisplay = "macard.defaultPrivacyVirtualDisplay"
        static let clipboardSyncEnabled = "macard.clipboardSyncEnabled"
        static let defaultQualityTier = "macard.defaultQualityTier"
        static let adaptiveResolutionEnabled = "macard.weakNetViewportDownscale"
        static let preferHEVC = "macard.preferHEVC"
        static let globalDefaultResolution = "macard.globalDefaultResolution"
        static let perHostResolutionPrefix = "macard.hostDefaultRes."
        static let devicePreferencesPrefix = "macard.devicePreferences."
    }

    public let deviceId: String
    private let configuration = AgentConfigurationStore()
    var agentConfiguration: AgentConfiguration { configuration.snapshot }

    @Published public var accessPasscode: String {
        didSet {
            let newValue = accessPasscode
            configuration.update { $0.accessPasscode = newValue }
            defaults.set(newValue, forKey: Keys.accessPasscode)
        }
    }

    @Published public var agentEnabled: Bool {
        didSet { defaults.set(agentEnabled, forKey: Keys.agentEnabled) }
    }

    @Published public var listenPort: UInt16 {
        didSet { defaults.set(Int(listenPort), forKey: Keys.listenPort) }
    }

    /// 被控时默认启用虚拟显示屏并纯黑遮蔽物理显示器，防止远程操作时点亮物理屏暴露隐私数据
    @Published public var defaultPrivacyVirtualDisplay: Bool {
        didSet {
            let newValue = defaultPrivacyVirtualDisplay
            configuration.update { $0.defaultPrivacyVirtualDisplay = newValue }
            defaults.set(newValue, forKey: Keys.defaultPrivacyVirtualDisplay)
        }
    }

    @Published public var clipboardSyncEnabled: Bool {
        didSet {
            let newValue = clipboardSyncEnabled
            configuration.update { $0.clipboardSyncEnabled = newValue }
            defaults.set(newValue, forKey: Keys.clipboardSyncEnabled)
        }
    }

    @Published public var defaultQualityTier: StreamQualityTier {
        didSet { defaults.set(defaultQualityTier.rawValue, forKey: Keys.defaultQualityTier) }
    }

    @Published public var adaptiveResolutionEnabled: Bool {
        didSet { defaults.set(adaptiveResolutionEnabled, forKey: Keys.adaptiveResolutionEnabled) }
    }

    @Published public var preferHEVC: Bool {
        didSet { defaults.set(preferHEVC, forKey: Keys.preferHEVC) }
    }

    /// 连接远程桌面时的全局默认分辨率（nil 表示保持远程当前分辨率不自动修改）
    @Published public var globalDefaultResolution: PreferredResolutionSpec? {
        didSet {
            if let spec = globalDefaultResolution, let data = try? JSONEncoder().encode(spec) {
                defaults.set(data, forKey: Keys.globalDefaultResolution)
            } else {
                defaults.removeObject(forKey: Keys.globalDefaultResolution)
            }
        }
    }

    private init() {
        if let savedId = defaults.string(forKey: Keys.deviceId), !savedId.isEmpty {
            self.deviceId = savedId
        } else {
            let newId = UUID().uuidString.lowercased()
            defaults.set(newId, forKey: Keys.deviceId)
            self.deviceId = newId
        }

        if let savedPass = defaults.string(forKey: Keys.accessPasscode), !savedPass.isEmpty {
            self.accessPasscode = savedPass
        } else {
            let randomPin = String(format: "%06d", Int.random(in: 100_000...999_999))
            defaults.set(randomPin, forKey: Keys.accessPasscode)
            self.accessPasscode = randomPin
        }

        if defaults.object(forKey: Keys.agentEnabled) == nil {
            defaults.set(true, forKey: Keys.agentEnabled)
        }
        self.agentEnabled = defaults.bool(forKey: Keys.agentEnabled)

        let savedPort = defaults.integer(forKey: Keys.listenPort)
        self.listenPort = savedPort > 1024 && savedPort <= 65535 ? UInt16(savedPort) : ARDConstants.defaultPort

        if defaults.object(forKey: Keys.defaultPrivacyVirtualDisplay) == nil {
            defaults.set(true, forKey: Keys.defaultPrivacyVirtualDisplay)
        }
        self.defaultPrivacyVirtualDisplay = defaults.bool(forKey: Keys.defaultPrivacyVirtualDisplay)

        if defaults.object(forKey: Keys.clipboardSyncEnabled) == nil {
            defaults.set(true, forKey: Keys.clipboardSyncEnabled)
        }
        self.clipboardSyncEnabled = defaults.bool(forKey: Keys.clipboardSyncEnabled)

        if let rawTier = defaults.string(forKey: Keys.defaultQualityTier),
           let tier = StreamQualityTier(rawValue: rawTier) {
            self.defaultQualityTier = tier
        } else {
            self.defaultQualityTier = .balanced5M
        }

        // 默认关闭非整数窗口下采样，确保 Retina 文字点对点锐利渲染（弱网时用户可手动开启）
        if defaults.object(forKey: Keys.adaptiveResolutionEnabled) == nil {
            defaults.set(false, forKey: Keys.adaptiveResolutionEnabled)
        }
        self.adaptiveResolutionEnabled = defaults.bool(forKey: Keys.adaptiveResolutionEnabled)

        if defaults.object(forKey: Keys.preferHEVC) == nil {
            defaults.set(true, forKey: Keys.preferHEVC)
        }
        self.preferHEVC = defaults.bool(forKey: Keys.preferHEVC)

        if let resData = defaults.data(forKey: Keys.globalDefaultResolution),
           let spec = try? JSONDecoder().decode(PreferredResolutionSpec.self, from: resData) {
            self.globalDefaultResolution = spec
        } else {
            self.globalDefaultResolution = nil
        }
        let initial = AgentConfiguration(accessPasscode: accessPasscode,
                                         defaultPrivacyVirtualDisplay: defaultPrivacyVirtualDisplay,
                                         clipboardSyncEnabled: clipboardSyncEnabled)
        configuration.update { $0 = initial }
    }

    public func regeneratePasscode() {
        accessPasscode = String(format: "%06d", Int.random(in: 100_000...999_999))
    }

    public func devicePreferences(for id: String) -> DevicePreferences {
        guard let data = defaults.data(forKey: Keys.devicePreferencesPrefix + id),
              let prefs = try? JSONDecoder().decode(DevicePreferences.self, from: data) else {
            return DevicePreferences()
        }
        return prefs
    }

    public func setDevicePreferences(_ prefs: DevicePreferences, for id: String) {
        let key = Keys.devicePreferencesPrefix + id
        if prefs == DevicePreferences() {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: key)
        }
    }

    func videoSettings(for prefs: DevicePreferences) -> DevicePreferences.VideoSettings {
        prefs.videoSettings(defaultTier: defaultQualityTier, preferHEVC: preferHEVC,
                            adaptiveResolution: adaptiveResolutionEnabled)
    }

    /// 读取单台远程主机绑定的专属默认连接分辨率
    public func preferredResolution(for peerId: String) -> PreferredResolutionSpec? {
        guard let data = defaults.data(forKey: Keys.perHostResolutionPrefix + peerId) else {
            return nil
        }
        return try? JSONDecoder().decode(PreferredResolutionSpec.self, from: data)
    }

    /// 保存或清除单台远程主机绑定的专属默认连接分辨率
    public func setPreferredResolution(_ spec: PreferredResolutionSpec?, for peerId: String) {
        let key = Keys.perHostResolutionPrefix + peerId
        if let spec, let data = try? JSONEncoder().encode(spec) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
