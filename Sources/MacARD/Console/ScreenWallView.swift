import ARDCore
import SwiftUI

/// 现代化工具极简风多机实时屏幕墙
public struct ScreenWallView: View {
    @ObservedObject public var fleet: FleetStore
    public let onOpenRemoteWindow: (RemotePeerSession) -> Void
    public let onConfigurePeer: (RemotePeerSession) -> Void
    public let onShowAddManualHost: () -> Void

    public init(
        fleet: FleetStore,
        onOpenRemoteWindow: @escaping (RemotePeerSession) -> Void,
        onConfigurePeer: @escaping (RemotePeerSession) -> Void,
        onShowAddManualHost: @escaping () -> Void
    ) {
        self.fleet = fleet
        self.onOpenRemoteWindow = onOpenRemoteWindow
        self.onConfigurePeer = onConfigurePeer
        self.onShowAddManualHost = onShowAddManualHost
    }

    public var body: some View {
        VStack(spacing: 0) {
            minimalSubheader
            Divider()
                .opacity(0.45)

            if fleet.peers.isEmpty {
                emptyDiscoveryState
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 320, maximum: 480), spacing: 14)],
                        spacing: 14
                    ) {
                        ForEach(displayedPeers) { peer in
                            MinimalScreenTileCard(
                                peer: peer,
                                onOpenRemote: { onOpenRemoteWindow(peer) },
                                onConfigure: { onConfigurePeer(peer) }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var displayedPeers: [RemotePeerSession] {
        if fleet.selectedPeerIDs.isEmpty {
            return fleet.peers
        }
        let filtered = fleet.peers.filter { fleet.selectedPeerIDs.contains($0.id) }
        return filtered.isEmpty ? fleet.peers : filtered
    }

    private var minimalSubheader: some View {
        HStack(spacing: 10) {
            Text("节点 · \(displayedPeers.count)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)

            Spacer()

            if displayedPeers.contains(where: { !$0.state.isConnected && !$0.passcodeInput.isEmpty }) {
                Button {
                    for peer in displayedPeers where !peer.state.isConnected && !peer.passcodeInput.isEmpty {
                        peer.connect()
                    }
                } label: {
                    Text("全部连接")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                onShowAddManualHost()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("添加节点")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var emptyDiscoveryState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 30, weight: .ultraLight))
                .foregroundStyle(.secondary)
            Text("正在扫描局域网节点")
                .font(.system(size: 14, weight: .medium))
            Text("通过 Bonjour 自动发现运行 MacARD 的设备，或直连远程 IP")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("添加远程 IP 节点") {
                onShowAddManualHost()
            }
            .controlStyleMinimalPrimary()
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MinimalScreenTileCard: View {
    @ObservedObject var peer: RemotePeerSession
    @ObservedObject private var liveMetrics: VideoLiveMetrics
    let onOpenRemote: () -> Void
    let onConfigure: () -> Void
    @State private var isHovered = false
    @State private var previewVisible = false
    @State private var isMounted = false

    init(peer: RemotePeerSession, onOpenRemote: @escaping () -> Void, onConfigure: @escaping () -> Void) {
        self.peer = peer
        self.liveMetrics = peer.liveMetrics
        self.onOpenRemote = onOpenRemote
        self.onConfigure = onConfigure
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                MinimalTheme.canvasDark

                if peer.state.isConnected {
                    if isMounted && previewVisible {
                        PassiveVideoPreviewRepresentable(streamFeed: peer.videoFeed)
                    }
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { onOpenRemote() }

                    if liveMetrics.videoFormat == nil, peer.telemetry?.screenRecordingGranted == false {
                        VStack(spacing: 6) {
                            Image(systemName: "video.slash.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(MinimalTheme.warningAmber)
                            Text("需在远程主机开启屏幕录制权限")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .allowsHitTesting(false)
                    }

                    VStack {
                        HStack(spacing: 6) {
                            if peer.telemetry?.screenRecordingGranted == false {
                                Text("待授权录屏")
                                    .font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(MinimalTheme.warningAmber.opacity(0.92), in: Capsule())
                                    .foregroundStyle(.black)
                            } else if peer.telemetry?.curtainModeActive == true {
                                Text(peer.telemetry?.virtualDisplayActive == true ? "隐私虚拟屏" : "防窥黑屏")
                                    .font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(MinimalTheme.onlineGreen.opacity(0.88), in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            Spacer()
                            Text(String(format: "%.2f Mbps · %.0f fps", liveMetrics.videoRates.mbps, liveMetrics.videoRates.fps))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                                .help("视频使用 \(liveMetrics.videoUsesUDP ? "UDP" : "TCP")，近期实收视频码率和接收帧率在桌面静止时可降至零")
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(.black.opacity(0.55), in: Capsule())
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        Spacer()
                    }
                    .padding(8)
                } else {
                    disconnectedMinimalOverlay
                }
            }
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .clipped()
            .background {
                WallPreviewVisibility { previewVisible = $0 }
                    .allowsHitTesting(false)
            }

            // 极简 36pt 底栏
            HStack(spacing: 7) {
                MinimalStatusDot(color: statusColor, size: 6)

                Text(peer.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)

                Spacer()

                if let t = peer.telemetry {
                    let res = liveMetrics.videoFormat.map { "\($0.encodedWidth)×\($0.encodedHeight)" } ?? ""
                    Text(String(format: "%.0f%% · %.1fG%@", t.cpuUsagePercent, t.memoryUsedGB, res.isEmpty ? "" : " · \(res)"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(liveMetrics.videoFormat.map { "视频编码 \(res) 像素，远程桌面 \($0.logicalWidth)×\($0.logicalHeight) 逻辑点" } ?? "")
                }

                DeviceConfigurationButton(action: onConfigure)
                    .background(Color.primary.opacity(isHovered ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                Button {
                    onOpenRemote()
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.8))
                        .frame(width: 24, height: 22)
                        .background(Color.primary.opacity(isHovered ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("打开独立高清远控窗口")
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(isHovered ? MinimalTheme.cardHoverFill : MinimalTheme.cardFill)
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(isHovered ? Color.primary.opacity(0.18) : MinimalTheme.hairline, lineWidth: 0.9)
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onAppear {
            isMounted = true
            peer.setWallPreviewSubscribed(true)
        }
        .onDisappear {
            isMounted = false
            peer.setWallPreviewSubscribed(false)
        }
    }

    private var statusColor: Color {
        switch peer.state {
        case .connected: return MinimalTheme.onlineGreen
        case .connecting, .authenticating: return MinimalTheme.warningAmber
        case .failed: return .red.opacity(0.85)
        case .disconnected: return .gray.opacity(0.45)
        }
    }

    private var disconnectedMinimalOverlay: some View {
        VStack(spacing: 8) {
            if peer.state == .connecting || peer.state == .authenticating {
                ProgressView()
                    .controlSize(.small)
            } else {
                if case let .failed(msg) = peer.state {
                    Text(msg)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MinimalTheme.warningAmber)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    SecureField("配对码", text: $peer.passcodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 96)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .foregroundStyle(.white)

                    Button {
                        peer.connect()
                    } label: {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 24)
                            .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private extension View {
    func controlStyleMinimalPrimary() -> some View {
        self.buttonStyle(.borderedProminent).controlSize(.small)
    }
}
