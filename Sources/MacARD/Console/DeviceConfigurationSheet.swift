import AppKit
import ARDCore
import SwiftUI

/// 控制台与远控窗口使用同一个会话模型。连接信息单独暂存，避免编辑时改变正在使用的地址或配对码。
struct DeviceConfigurationSheet: View {
    private enum Tab: String, CaseIterable {
        case video = "画面"
        case displays = "显示器"
        case connection = "连接"
    }

    private struct ConnectionDraft: Equatable {
        var alias: String
        var host: String
        var port: String
        var passcode: String

        init(_ session: RemotePeerSession) {
            alias = session.connectionAlias
            host = session.manualHostPort?.0 ?? ""
            port = String(session.manualHostPort?.1 ?? ARDConstants.defaultPort)
            passcode = session.passcodeInput
        }
    }

    @ObservedObject var session: RemotePeerSession
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .video
    @State private var original: ConnectionDraft
    @State private var draft: ConnectionDraft
    @State private var validationError: String?
    @State private var offerVirtualDisplay = false

    init(session: RemotePeerSession) {
        self.session = session
        let initial = ConnectionDraft(session)
        _original = State(initialValue: initial)
        _draft = State(initialValue: initial)
    }

    private var connectionEdited: Bool { draft != original }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text("设备配置")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                MinimalPillBadge(connectionStatus, dotColor: session.state.isConnected
                    ? MinimalTheme.onlineGreen : Color.secondary, monospaced: false)
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)

            Picker("配置类别", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 286)
            .padding(.vertical, 12)

            Divider()
            Form {
                switch tab {
                case .video: videoSections
                case .displays: displaySections
                case .connection: connectionSections
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .id(tab)

            Divider()
            HStack(spacing: 10) {
                if let message = session.statusBannerMessage, tab == .displays {
                    Text(message).font(.callout).lineLimit(2)
                } else {
                    Text(footerText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 6)
                if connectionEdited {
                    Button("放弃连接修改") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Button(connectionEdited ? "保存并完成" : "完成", action: finish)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
        .frame(width: 536, height: 546)
        .interactiveDismissDisabled(connectionEdited)
        .onChange(of: draft) { validationError = nil }
        .alert("远程屏幕没有匹配的比例", isPresented: $offerVirtualDisplay) {
            Button("取消", role: .cancel) {}
            Button("启用虚拟主屏") { session.sendAdminAction(.enableVirtualDisplayMain) }
        } message: {
            Text("启用虚拟主屏会改变远程桌面的显示布局。")
        }
    }

    private var connectionStatus: String {
        switch session.state {
        case .connected: return "已连接"
        case .connecting, .authenticating: return "正在连接"
        case .failed: return "连接失败"
        case .disconnected: return "未连接"
        }
    }

    private var footerText: String {
        if connectionEdited { return "连接信息待保存，其他设置已自动保存。" }
        if tab == .connection { return "修改连接信息不会中断当前会话。" }
        if tab == .displays { return "切换当前分辨率不会更改默认值。" }
        return "仅对此设备生效，修改后自动保存。"
    }

    @ViewBuilder
    private var videoSections: some View {
        Section {
            Picker("画质档位", selection: $session.devicePreferences.qualityTier) {
                Text("跟随全局（\(settings.defaultQualityTier.displayName)）").tag(nil as StreamQualityTier?)
                ForEach(StreamQualityTier.remoteSelectableTiers) { tier in
                    Text(tier.displayName).tag(tier as StreamQualityTier?)
                }
            }
            Toggle("优先使用 HEVC", isOn: Binding(
                get: { session.videoSettings.preferHEVC },
                set: { session.devicePreferences.preferHEVC = $0 }
            ))
            Toggle("弱网时按窗口大小降低分辨率", isOn: Binding(
                get: { session.videoSettings.adaptiveResolution },
                set: { session.devicePreferences.adaptiveResolution = $0 }
            ))
            .disabled(session.videoSettings.tier == .lanReference)
        } header: {
            HStack {
                Text("视频传输")
                Spacer()
                Button("恢复默认画面设置") {
                    var prefs = DevicePreferences()
                    prefs.clipboardSync = session.devicePreferences.clipboardSync
                    session.devicePreferences = prefs
                }
                .buttonStyle(.link)
                .disabled(session.devicePreferences.qualityTier == nil && session.devicePreferences.scalingMode == nil
                          && session.devicePreferences.preferHEVC == nil && session.devicePreferences.adaptiveResolution == nil)
            }
        } footer: {
            if session.videoSettings.tier == .lanReference {
                Text("原画优先保留源像素，最长边 5120 像素，不随窗口缩小。")
            }
        }
        Section {
            Picker("画面缩放", selection: $session.devicePreferences.scalingMode) {
                Text("自动").tag(nil as CanvasScalingMode?)
                Text("等比适应").tag(CanvasScalingMode.aspectFit as CanvasScalingMode?)
                Text("铺满窗口").tag(CanvasScalingMode.fillScreen as CanvasScalingMode?)
            }
            .pickerStyle(.segmented)
        } footer: {
            Text("自动模式下，窗口等比显示，全屏时铺满屏幕。")
        }
    }

    @ViewBuilder
    private var displaySections: some View {
        Section("连接偏好") {
            Picker("默认分辨率", selection: $session.preferredResolution) {
                let fallback = settings.globalDefaultResolution?.displayName ?? "保持当前分辨率"
                Text("跟随全局（\(fallback)）").tag(nil as PreferredResolutionSpec?)
                if let custom = session.preferredResolution, !PreferredResolutionSpec.commonPresets.contains(custom) {
                    Text(custom.displayName).tag(custom as PreferredResolutionSpec?)
                }
                ForEach(PreferredResolutionSpec.commonPresets) { preset in
                    Text(preset.displayName).tag(preset as PreferredResolutionSpec?)
                }
            }
        }
        if session.state.isConnected, let info = session.telemetry {
            if let display = session.currentDisplay {
                Section("当前会话") {
                    Picker("远程显示器", selection: Binding(
                        get: { session.selectedDisplayID },
                        set: { session.selectDisplay($0) }
                    )) {
                        Text("自动（\(session.automaticDisplay?.name ?? "主屏")）")
                            .tag(nil as UInt32?)
                        ForEach(info.displays) { screen in
                            Text("\(screen.name) · \(screen.currentWidth)×\(screen.currentHeight)")
                                .tag(screen.displayID as UInt32?)
                        }
                    }
                    if !display.availableModes.isEmpty {
                        HStack {
                            modePicker(for: display)
                            Button("设为默认") {
                                session.preferredResolution = PreferredResolutionSpec(
                                    width: display.currentWidth, height: display.currentHeight, isHiDPI: display.isHiDPI
                                )
                            }
                            .help("将当前分辨率设为连接默认值")
                        }
                        HStack(spacing: 12) {
                            Button("切换到 2K HiDPI") { session.switchToRecommended2KHiDPI(displayID: display.displayID) }
                            Button("匹配本机屏幕比例") { matchLocalScreen(display) }
                        }
                    }
                }
            }
            Section("虚拟显示器") {
                HStack(spacing: 12) {
                    Button("设为主屏") { session.sendAdminAction(.enableVirtualDisplayMain) }
                    Button("设为扩展屏") { session.sendAdminAction(.enableVirtualDisplayExtended) }
                    if info.virtualDisplayActive {
                        Spacer()
                        Button("关闭虚拟屏") { session.sendAdminAction(.disableVirtualDisplay) }
                    }
                }
            }
        } else {
            Text("连接后可切换显示器、调整当前分辨率或启用虚拟屏。")
                .foregroundStyle(.secondary)
        }
    }

    private func modePicker(for display: RemoteDisplayDescriptor) -> some View {
        let current = display.availableModes.first(where: \.isCurrent)?.modeID
        return Picker("当前分辨率", selection: Binding<Int32?>(
            get: { current },
            set: { mode in
                if let mode, mode != current {
                    session.switchDisplayHiDPIMode(displayID: display.displayID, modeID: mode)
                }
            }
        )) {
            if current == nil {
                Text("\(display.currentWidth) × \(display.currentHeight)").tag(nil as Int32?)
            }
            ForEach(display.availableModes) { mode in
                Text(mode.label).tag(mode.modeID as Int32?)
            }
        }
    }

    private func matchLocalScreen(_ display: RemoteDisplayDescriptor) {
        guard let size = (NSApp.keyWindow?.screen ?? NSScreen.main)?.frame.size else { return }
        let aspect = size.width / max(1, size.height)
        func distance(_ mode: DisplayModeOption) -> CGFloat {
            abs(CGFloat(mode.width) / CGFloat(max(1, mode.height)) - aspect) + (mode.isHiDPI ? 0 : 0.015)
        }
        let modes = display.availableModes.filter { $0.width >= 1440 }
        if let best = modes.min(by: { distance($0) < distance($1) }),
           distance(best) <= 0.05 || session.telemetry?.virtualDisplayActive == true {
            session.switchDisplayHiDPIMode(displayID: display.displayID, modeID: best.modeID)
        } else {
            offerVirtualDisplay = true
        }
    }

    @ViewBuilder
    private var connectionSections: some View {
        Section {
            TextField("设备备注", text: $draft.alias, prompt: Text("使用设备名称"))
            if session.manualHostPort != nil {
                TextField("地址", text: $draft.host, prompt: Text("IP 地址或主机名"))
                TextField("端口", text: $draft.port)
            } else {
                LabeledContent("地址", value: "局域网自动发现")
            }
            SecureField("配对码", text: $draft.passcode, prompt: Text("访问配对码"))
            if let validationError {
                Text(validationError).foregroundStyle(.red).font(.callout)
            }
        } header: {
            Text("连接信息")
        } footer: {
            Text(session.manualHostPort == nil ? "配对码在下次连接时生效。" : "地址、端口和配对码在下次连接时生效。")
        }
        Section {
            Toggle("双向剪贴板同步", isOn: Binding(
                get: { session.isClipboardSyncEnabled },
                set: { session.devicePreferences.clipboardSync = $0 ? nil : false }
            ))
            .disabled(!settings.clipboardSyncEnabled)
        } footer: {
            Text(settings.clipboardSyncEnabled ? "仅在打开远控窗口时同步。" : "请先在全局设置中开启剪贴板同步。")
        }
    }

    private func finish() {
        if connectionEdited {
            do {
                guard let port = UInt16(draft.port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw ConnectionEditError.invalidPort
                }
                try FleetStore.shared.updateConnection(for: session, alias: draft.alias, host: draft.host,
                                                       port: port, passcode: draft.passcode)
            } catch {
                tab = .connection
                validationError = error.localizedDescription
                return
            }
        }
        dismiss()
    }
}
