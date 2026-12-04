import SafariServices
import SSHMonCore
import SwiftUI
import UIKit

/// Native iOS Port-Forwarding & 1-Tap Localhost Web Preview Sheet:
/// - Supports both SSH `-L` / `-R` / `-D` port forwarding (`syncSSHPortForwards`) AND zero-SSHD Mesh `STREAM_LOCAL_PORT` (`startMeshLocalForward`)
/// - 1-tap dev port presets (`:3000`, `:5173`, `:8000`, `:8080`) + terminal auto-detected port prefill
/// - Embedded `SFSafariViewController` 1-tap Web Preview for `http://127.0.0.1:<localPort>`
struct MobilePortForwardSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let transport: MobileChannelTransport
    let sshConfig: MobileBridgeSSHConfig
    let peerNodeID: String?
    var suggestedRemotePort: Int?

    @State var sshRules: [SSHPortForwardRule] = []
    @State var sshStatuses: [SSHPortForwardStatus] = []
    @State var meshForwards: [MobileMeshLocalForwardItem] = []

    @State var newKind: SSHPortForwardKind = .local
    @State var remotePortInput: String = "5173"
    @State var localPortInput: String = "5173"
    @State var remoteHostInput: String = "127.0.0.1"

    @State var isSyncing: Bool = false
    @State var errorMessage: String = ""
    @State var previewWebURL: IdentifiableWebURL?

    var isZeroSSHDMesh: Bool {
        transport == .meshPeer
    }

    var meshDemandKey: String {
        "portforward:\(peerNodeID ?? sshConfig.identifier)"
    }

    var rulesPersistenceKey: String {
        "ios.portforwards.\(sshConfig.identifier).v1"
    }

    var body: some View {
        NavigationStack {
            List {
                if !errorMessage.isEmpty {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(MobilePalette.coral)
                            Text(errorMessage)
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.text)
                        }
                    }
                }

                Section("1-Tap 开发端口快速转发预览") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(quickPresetPorts, id: \.port) { preset in
                                Button {
                                    Task { await quickForwardAndPreview(remotePort: preset.port) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "globe")
                                            .font(.system(size: 12, weight: .semibold))
                                        Text("\(preset.label) :\(preset.port)")
                                            .font(MobileType.monoCaptionStrong)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(MobilePalette.wellBackground, in: Capsule())
                                    .foregroundStyle(MobilePalette.accentText)
                                }
                                .buttonStyle(.plain)
                                .disabled(isSyncing)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                if isZeroSSHDMesh {
                    meshActiveForwardsSection
                } else {
                    sshActiveForwardsSection
                }

                customRuleCreatorSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("端口转发 · \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isSyncing {
                        ProgressView()
                    } else {
                        Button {
                            Task { await refreshStatuses() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新端口转发状态")
                    }
                }
            }
            .sheet(item: $previewWebURL) { item in
                InAppSafariPreview(url: item.url)
                    .ignoresSafeArea()
            }
            .task {
                if let suggested = suggestedRemotePort, (1...65535).contains(suggested) {
                    remotePortInput = "\(suggested)"
                    localPortInput = "\(suggested)"
                }
                loadSavedSSHRules()
                await refreshStatuses()
            }
        }
    }

    private var quickPresetPorts: [(label: String, port: Int)] {
        var presets: [(String, Int)] = [
            ("Vite", 5173),
            ("Next/Web", 3000),
            ("API", 8000),
            ("HTTP", 8080),
        ]
        if let suggested = suggestedRemotePort,
           !presets.contains(where: { $0.1 == suggested }) {
            presets.insert(("终端检测", suggested), at: 0)
        }
        return presets
    }

    // MARK: - Active Sections

    private var meshActiveForwardsSection: some View {
        Section("活跃组网本地转发 (\(meshForwards.count))") {
            if meshForwards.isEmpty {
                Text("暂无活跃转发。点击上方预设端口或下方添加即可将远端 127.0.0.1 映射至本机。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                ForEach(meshForwards) { item in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(MobilePalette.pulse)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("127.0.0.1:\(item.localPort) → 远端 :\(item.remotePort)")
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.text)
                            Text("活跃连接 \(item.activeConnections) · \(item.localUrl)")
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.secondary)
                        }
                        Spacer()
                        Button {
                            if let url = URL(string: item.localUrl) {
                                previewWebURL = IdentifiableWebURL(url: url)
                            }
                        } label: {
                            Label("预览", systemImage: "safari")
                                .font(MobileType.captionStrong)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await stopMeshForward(item) }
                        } label: {
                            Label("停止", systemImage: "stop.circle")
                        }
                    }
                }
            }
        }
    }

    private var sshActiveForwardsSection: some View {
        Section("SSH 转发规则 (\(sshRules.count))") {
            if sshRules.isEmpty {
                Text("暂无转发规则。支持本地转发 (-L)、远端暴露 (-R) 与动态 SOCKS5 (-D)。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                ForEach(sshRules) { rule in
                    let status = sshStatuses.first(where: { $0.ruleId == rule.id.uuidString })
                    HStack(spacing: 10) {
                        Circle()
                            .fill(statusColor(for: status, enabled: rule.enabled))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.cliSummary)
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.text)
                            if let err = status?.error, !err.isEmpty {
                                Text(err)
                                    .font(MobileType.caption)
                                    .foregroundStyle(MobilePalette.coral)
                            } else {
                                Text(status?.state == .active ? "已就绪 · 活跃连接 \(status?.activeConnections ?? 0)" : "未激活")
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }
                        Spacer()
                        if rule.kind == .local, rule.enabled {
                            Button {
                                let port = resolvedBoundPort(status: status, fallback: rule.bindPort)
                                if let url = URL(string: "http://127.0.0.1:\(port)") {
                                    previewWebURL = IdentifiableWebURL(url: url)
                                }
                            } label: {
                                Label("预览", systemImage: "safari")
                                    .font(MobileType.captionStrong)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await removeSSHRule(id: rule.id) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private var customRuleCreatorSection: some View {
        Section("自定义端口映射") {
            if !isZeroSSHDMesh {
                Picker("转发模式", selection: $newKind) {
                    ForEach(SSHPortForwardKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
            }

            HStack {
                Text("本机监听端口")
                Spacer()
                TextField("如 5173", text: $localPortInput)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .font(MobileType.monoCaptionStrong)
            }

            if isZeroSSHDMesh || newKind != .dynamicSOCKS5 {
                if !isZeroSSHDMesh {
                    HStack {
                        Text("远端目标地址")
                        Spacer()
                        TextField("127.0.0.1", text: $remoteHostInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(MobileType.monoCaption)
                    }
                }
                HStack {
                    Text("远端目标端口")
                    Spacer()
                    TextField("如 5173", text: $remotePortInput)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(MobileType.monoCaptionStrong)
                }
            }

            Button {
                Task { await addCustomForward() }
            } label: {
                HStack {
                    Spacer()
                    Text(isZeroSSHDMesh ? "启动组网端口转发" : "添加并同步 SSH 转发")
                        .font(MobileType.subheadlineStrong)
                    Spacer()
                }
            }
            .disabled(isSyncing)
        }
    }
}

struct IdentifiableWebURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct InAppSafariPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        let vc = SFSafariViewController(url: url, configuration: cfg)
        vc.dismissButtonStyle = .done
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
