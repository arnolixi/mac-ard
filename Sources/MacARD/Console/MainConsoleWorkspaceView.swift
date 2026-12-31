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
        .sheet(isPresented: $showingAddHostSheet) {
            AddManualServerSheet { alias, host, port, passcode, defaultRes, connectNow in
                let peer = fleet.addManualHost(
                    alias: alias,
                    host: host,
                    port: port,
                    passcode: passcode,
                    preferredResolution: defaultRes
                )
                if connectNow {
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
            Spacer()
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .contextMenu {
            Button("打开远程桌面") {
                openRemoteSessionWindow(for: peer)
            }
            Menu("连接默认分辨率") {
                Button {
                    peer.preferredResolution = nil
                } label: {
                    HStack {
                        Text(settings.globalDefaultResolution.map { "跟随全局 (\($0.displayName))" } ?? "保持远程当前分辨率")
                        if peer.preferredResolution == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Divider()
                ForEach(PreferredResolutionSpec.commonPresets) { preset in
                    Button {
                        peer.preferredResolution = preset
                    } label: {
                        HStack {
                            Text(preset.displayName)
                            if peer.preferredResolution == preset {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            if peer.state.isConnected {
                Button("切换 2K HiDPI") {
                    peer.switchToRecommended2KHiDPI(displayID: nil)
                }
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
                Button("移除节点", role: .destructive) {
                    fleet.removeManualHost(peer)
                }
            }
        }
    }

    private func openRemoteSessionWindow(for peer: RemotePeerSession) {
        if !peer.state.isConnected {
            peer.connect()
        }
        openWindow(id: "remote-session", value: peer.id)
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

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .controlSize(.small)
                Button("连接") {
                    let port = UInt16(portText) ?? ARDConstants.defaultPort
                    onAdd(alias, host, port, passcode, selectedDefaultRes, connectImmediately)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

// MARK: - Minimalist Preferences Pane

private struct PreferencesDetailPane: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var agentServer = AgentHostServer.shared
    @ObservedObject private var permissions = PermissionsManager.shared
    @ObservedObject private var updater = AppUpdater.shared

    @State private var portDraft: String = String(AppSettings.shared.listenPort)

    var body: some View {
        Form {
            Section("画面与 HEVC 4:4:4 带宽策略") {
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

                Toggle("HEVC 4:4:4 全色度硬件编码 + 静止无损精修", isOn: $settings.preferHEVC)
                Toggle("弱网按本地窗口缩小推流像素 (关闭以获得原生级锐利文字)", isOn: $settings.adaptiveResolutionEnabled)
                Toggle("双向自动同步复制粘贴剪贴板", isOn: $settings.clipboardSyncEnabled)
            }

            Section("本机被控守护") {
                Toggle("启用后台被控监听服务", isOn: Binding(
                    get: { settings.agentEnabled },
                    set: { val in
                        settings.agentEnabled = val
                        agentServer.syncWithSettings()
                    }
                ))

                HStack {
                    TextField("访问配对码", text: $settings.accessPasscode)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 210)
                    Button("随机生成") {
                        settings.regeneratePasscode()
                    }
                    .controlSize(.small)
                }

                HStack {
                    TextField("监听端口", text: $portDraft)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 160)
                    Button("应用") {
                        if let p = UInt16(portDraft), p > 1024 {
                            settings.listenPort = p
                            agentServer.start(port: p)
                        }
                    }
                    .controlSize(.small)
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
