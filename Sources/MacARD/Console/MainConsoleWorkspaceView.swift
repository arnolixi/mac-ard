import AppKit
import ARDCore
import SwiftUI

/// MacARD 现代化工具极简风主控台
public struct MainConsoleWorkspaceView: View {
    public enum WorkspaceTab: String, CaseIterable, Identifiable {
        case screenWall   = "屏幕墙"
        case batchCommand = "命令台"
        case preferences  = "设置"

        public var id: String { rawValue }
        public var icon: String {
            switch self {
            case .screenWall:   return "square.grid.2x2"
            case .batchCommand: return "terminal"
            case .preferences:  return "slider.horizontal.3"
            }
        }
    }

    @ObservedObject private var fleet = FleetStore.shared
    @ObservedObject private var agentServer = AgentHostServer.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var permissions = PermissionsManager.shared
    @ObservedObject private var updater = AppUpdater.shared

    @Environment(\.openWindow) private var openWindow

    @State private var activeTab: WorkspaceTab = .screenWall
    @State private var showingAddHostSheet = false
    @State private var configuringPeer: RemotePeerSession?
    @State private var copiedPasscodeToast = false

    public init() {}

    public var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 228, ideal: 246, max: 290)
        } detail: {
            Group {
                switch activeTab {
                case .screenWall:
                    ScreenWallView(
                        fleet: fleet,
                        onOpenRemoteWindow: { peer in
                            openRemoteSessionWindow(for: peer)
                        },
                        onConfigurePeer: { configuringPeer = $0 },
                        onShowAddManualHost: {
                            showingAddHostSheet = true
                        }
                    )
                case .batchCommand:
                    BatchCommandAndDeployView(fleet: fleet)
                case .preferences:
                    PreferencesDetailPane()
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    MinimalSegmentedTabs(
                        tabs: WorkspaceTab.allCases,
                        selection: $activeTab,
                        title: \.rawValue,
                        icon: \.icon
                    )
                }

                ToolbarItem(placement: .primaryAction) {
                    updatePillButton
                }
            }
        }
        .sheet(item: $configuringPeer) { peer in
            DeviceConfigurationSheet(session: peer)
        }
        .sheet(isPresented: $showingAddHostSheet) {
            AddManualServerSheet { alias, host, port, passcode, defaultRes, connectNow in
                if let peer = fleet.addManualHost(
                    alias: alias,
                    host: host,
                    port: port,
                    passcode: passcode,
                    preferredResolution: defaultRes
                ), connectNow {
                    peer.connect()
                    openRemoteSessionWindow(for: peer)
                }
            }
        }
        .sheet(isPresented: $updater.isShowingUpdateSheet) {
            MinimalUpdateSheetView()
        }
        .onAppear {
            AppLifecycleCoordinator.shared.consoleWindowDidAppear()
            permissions.refresh()
        }
        .onDisappear {
            AppLifecycleCoordinator.shared.consoleWindowDidDisappear()
        }
    }

    // MARK: - Top-Right Version & Self-Update Pill

    private var updatePillButton: some View {
        Button {
            updater.isShowingUpdateSheet = true
            if !updater.hasUpdateAvailable {
                updater.checkForUpdates(silent: false)
            }
        } label: {
            HStack(spacing: 5) {
                if let release = updater.latestAvailableRelease {
                    MinimalStatusDot(color: MinimalTheme.accentBlue, size: 6)
                    Text("↑ v\(release.cleanVersionString)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MinimalTheme.accentBlue)
                } else {
                    Text("v\(ARDVersion.current)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(MinimalTheme.cardFill, in: Capsule())
            .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .help("检查 GitHub 最新版本更新")
    }

    // MARK: - Minimalist Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            localAgentMinimalCard
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 10)

            Divider()
                .opacity(0.45)

            List(selection: $fleet.selectedPeerIDs) {
                Section("局域网") {
                    let bonjourPeers = fleet.peers.filter(\.isBonjourDiscovered)
                    if bonjourPeers.isEmpty {
                        Text("正在扫描…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(bonjourPeers) { peer in
                            peerSidebarRow(peer)
                                .tag(peer.id)
                        }
                    }
                }

                let manualPeers = fleet.peers.filter { !$0.isBonjourDiscovered }
                if !manualPeers.isEmpty {
                    Section("直连节点") {
                        ForEach(manualPeers) { peer in
                            peerSidebarRow(peer)
                                .tag(peer.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
                .opacity(0.45)

            HStack {
                Button {
                    showingAddHostSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("添加节点")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if !fleet.selectedPeerIDs.isEmpty {
                    Button("全部") {
                        fleet.selectedPeerIDs.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(MinimalTheme.accentBlue)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    private var localAgentMinimalCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                MinimalStatusDot(color: agentServer.isListening ? MinimalTheme.onlineGreen : Color.gray.opacity(0.45))
                Text("本机被控")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                if agentServer.isListening {
                    Text(":\(agentServer.activePort)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { settings.agentEnabled },
                    set: { enabled in
                        settings.agentEnabled = enabled
                        agentServer.syncWithSettings()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(formattedPasscode(settings.accessPasscode))
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .kerning(0.6)

                Spacer()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(settings.accessPasscode, forType: .string)
                    copiedPasscodeToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copiedPasscodeToast = false
                    }
                } label: {
                    Image(systemName: copiedPasscodeToast ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(copiedPasscodeToast ? MinimalTheme.onlineGreen : .secondary)
                }
                .buttonStyle(.plain)
                .help("复制配对码")

                Button {
                    settings.regeneratePasscode()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("刷新配对码")
            }

            HStack(spacing: 6) {
                minimalPermissionChip(title: "录屏", granted: permissions.hasScreenRecording) {
                    permissions.promptScreenRecording()
                }
                minimalPermissionChip(title: "键鼠", granted: permissions.hasAccessibility) {
                    permissions.promptAccessibility()
                }
                if !permissions.hasScreenRecording || !permissions.hasAccessibility {
                    Button {
                        permissions.resetLocalTCCAndReauthorize()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MinimalTheme.warningAmber)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(MinimalTheme.warningAmber.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("若系统设置中已开启仍提示未授权（旧版签名缓存），点击一键清理旧缓存并重启重新授权")
                }
                Spacer()
                if !agentServer.connectedClientNames.isEmpty {
                    Button {
                        agentServer.disconnectAllClients()
                    } label: {
                        Text("\(agentServer.connectedClientNames.count) 连接 · 断开")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MinimalTheme.accentBlue)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(MinimalTheme.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(MinimalTheme.hairline, lineWidth: 0.8)
        )
    }

    private func formattedPasscode(_ raw: String) -> String {
        guard raw.count == 6 else { return raw }
        let idx = raw.index(raw.startIndex, offsetBy: 3)
        return "\(raw[..<idx]) \(raw[idx...])"
    }

    private func minimalPermissionChip(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                MinimalStatusDot(color: granted ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber, size: 5)
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(granted ? Color.secondary : Color.primary)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Color.primary.opacity(0.04), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(granted ? "\(title)权限已开启" : "点击前往系统设置开启\(title)权限")
    }

    private func peerSidebarRow(_ peer: RemotePeerSession) -> some View {
        PeerSidebarRow(
            peer: peer,
            onOpenRemote: { openRemoteSessionWindow(for: peer) },
            onConfigure: { configuringPeer = peer },
            onRemove: { fleet.removeManualHost(peer) }
        )
    }

    private func openRemoteSessionWindow(for peer: RemotePeerSession) {
        if !peer.state.isConnected {
            peer.connect()
        }
        openWindow(id: "remote-session", value: peer.id)
    }
}

struct DeviceConfigurationButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("设备配置", systemImage: "gearshape")
                .labelStyle(.iconOnly)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("设备配置…")
    }
}

private struct PeerSidebarRow: View {
    @ObservedObject var peer: RemotePeerSession
    let onOpenRemote: () -> Void
    let onConfigure: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            MinimalStatusDot(
                color: peer.state.isConnected ? MinimalTheme.onlineGreen : Color.primary.opacity(0.22),
                size: 6
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(peer.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                if let res = peer.preferredResolution {
                    Text("默认 \(res.width)×\(res.height)\(res.isHiDPI ? " HiDPI" : "")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                } else {
                    Text(peer.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            DeviceConfigurationButton(action: onConfigure)
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .contextMenu {
            Button("打开远程桌面", action: onOpenRemote)
            Button("设备配置…", action: onConfigure)
            if peer.state.isConnected {
                Button("断开连接") {
                    peer.disconnect()
                }
            } else {
                Button("连接节点") {
                    peer.connect()
                }
            }
            if !peer.isBonjourDiscovered {
                Divider()
                Button("移除节点", role: .destructive, action: onRemove)
            }
        }
    }
}

// MARK: - Minimalist Add Server Sheet

private struct AddManualServerSheet: View {
    let onAdd: (String, String, UInt16, String, PreferredResolutionSpec?, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var alias = ""
    @State private var host = ""
    @State private var portText = String(ARDConstants.defaultPort)
    @State private var passcode = ""
    @State private var selectedDefaultRes: PreferredResolutionSpec? = nil
    @State private var connectImmediately = true
    @State private var validationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加远程节点")
                .font(.system(size: 15, weight: .semibold))

            Form {
                TextField("地址", text: $host, prompt: Text("192.168.1.50 或域名"))
                TextField("端口", text: $portText)
                TextField("名称", text: $alias, prompt: Text("可选备注"))
                SecureField("配对码", text: $passcode, prompt: Text("6 位访问码"))
                Picker("默认分辨率", selection: $selectedDefaultRes) {
                    Text("跟随全局 / 保持不变").tag(nil as PreferredResolutionSpec?)
                    ForEach(PreferredResolutionSpec.commonPresets) { preset in
                        Text(preset.displayName).tag(Optional(preset))
                    }
                }
                Toggle("保存后立即打开远程窗口", isOn: $connectImmediately)
            }
            .onChange(of: host) { validationError = nil }
            .onChange(of: portText) { validationError = nil }

            if let validationError {
                Text(validationError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .controlSize(.small)
                Button(connectImmediately ? "连接" : "保存", action: submit)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func submit() {
        do {
            guard let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ConnectionEditError.invalidPort
            }
            let address = try ManualHostAddress(host: host, port: port)
            onAdd(alias, address.host, address.port, passcode, selectedDefaultRes, connectImmediately)
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }
}

// MARK: - Minimalist Preferences Pane

private struct PreferencesDetailPane: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var agentServer = AgentHostServer.shared
    @ObservedObject private var permissions = PermissionsManager.shared
    @ObservedObject private var updater = AppUpdater.shared

    @State private var passcodeDraft = AppSettings.shared.accessPasscode

    private var proposedPasscode: String {
        passcodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applyPasscode() {
        guard !proposedPasscode.isEmpty else { return }
        settings.accessPasscode = proposedPasscode
        passcodeDraft = settings.accessPasscode
    }

    @State private var portDraft: String = String(AppSettings.shared.listenPort)
    @State private var portValidationError: String?

    var body: some View {
        Form {
            Section {
                Picker("默认画质档位", selection: $settings.defaultQualityTier) {
                    ForEach(StreamQualityTier.remoteSelectableTiers) { tier in
                        Text(tier.displayName).tag(tier)
                    }
                }

                Picker("默认远程分辨率", selection: $settings.globalDefaultResolution) {
                    Text("保持远程当前分辨率").tag(nil as PreferredResolutionSpec?)
                    ForEach(PreferredResolutionSpec.commonPresets) { preset in
                        Text(preset.displayName).tag(Optional(preset))
                    }
                }

                Toggle("优先使用 HEVC（高速超清和原画档尝试 4:4:4）", isOn: $settings.preferHEVC)
                Toggle("弱网按本地窗口缩小推流像素（原画档除外）", isOn: $settings.adaptiveResolutionEnabled)
            } header: {
                Text("远程画面默认设置")
            } footer: {
                Text("未在「设备配置」中单独设置的选项会沿用这里的全局默认值。")
            }

            Section {
                Toggle("双向剪贴板同步（全局总开关）", isOn: $settings.clipboardSyncEnabled)
            } header: {
                Text("剪贴板")
            } footer: {
                Text("关闭后，所有设备都将停止同步。开启后，可在「设备配置」中单独关闭同步。")
            }

            Section("本机被控守护") {
                Toggle("启用后台被控监听服务", isOn: Binding(
                    get: { settings.agentEnabled },
                    set: { val in
                        settings.agentEnabled = val
                        agentServer.syncWithSettings()
                    }
                ))

                Toggle("远控接入时默认使用隐私虚拟屏（不点亮物理屏、纯黑防窥保护隐私）", isOn: $settings.defaultPrivacyVirtualDisplay)

                HStack {
                    TextField("访问配对码", text: $passcodeDraft)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 210)
                        .onSubmit { applyPasscode() }
                    Button("应用") { applyPasscode() }
                        .disabled(proposedPasscode.isEmpty || proposedPasscode == settings.accessPasscode)
                        .controlSize(.small)
                    Button("随机生成") {
                        settings.regeneratePasscode()
                        passcodeDraft = settings.accessPasscode
                    }
                    .controlSize(.small)
                }

                Text("改码只影响新连接。要立即停止现有会话，请在菜单栏选择“断开全部远程连接”。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("监听端口", text: $portDraft)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 160)
                            .onChange(of: portDraft) { portValidationError = nil }
                        Button("应用") {
                            let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let p = UInt16(trimmed), p > 1024 {
                                portValidationError = nil
                                settings.listenPort = p
                                agentServer.syncWithSettings()
                            } else {
                                portValidationError = "监听端口需为 1025 到 65535 之间的整数。"
                            }
                        }
                        .controlSize(.small)
                    }
                    if let portValidationError {
                        Text(portValidationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            Section("系统权限与版本更新") {
                HStack {
                    MinimalStatusDot(color: permissions.hasScreenRecording ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber)
                    Text("屏幕录制权限")
                    Spacer()
                    Button(permissions.hasScreenRecording ? "已开启" : "去开启…") {
                        permissions.promptScreenRecording()
                    }
                    .controlSize(.small)
                }

                HStack {
                    MinimalStatusDot(color: permissions.hasAccessibility ? MinimalTheme.onlineGreen : MinimalTheme.warningAmber)
                    Text("辅助功能 (键鼠) 权限")
                    Spacer()
                    Button(permissions.hasAccessibility ? "已开启" : "去开启…") {
                        permissions.promptAccessibility()
                    }
                    .controlSize(.small)
                }

                if !permissions.hasScreenRecording || !permissions.hasAccessibility {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("修复旧版升级后的权限缓存冲突")
                            Text("若系统设置中开关已开启却仍提示未授权，可一键清理旧签名缓存并重新唤起授权")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("重置权限缓存并重授权…") {
                            permissions.resetLocalTCCAndReauthorize()
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    Text("当前版本")
                    Text("v\(ARDVersion.current)")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(updater.hasUpdateAvailable ? "发现新版本，立即升级…" : "检查 GitHub 更新…") {
                        updater.isShowingUpdateSheet = true
                        updater.checkForUpdates(silent: false)
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }
}
