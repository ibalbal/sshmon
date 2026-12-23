import SSHMonShared
import SafariServices
import SSHMonCore
import SwiftUI
import UIKit

struct MobilePortForwardSheet: View {
    @Environment(\.dismiss) private var dismiss

    let defaults: AirTTYPreferences
    let title: String
    let target: AirTTYConnectionTarget
    var credentialSource: (any AirTTYCredentialSource)? = nil
    var suggestedRemotePort: Int?

    @State var promptOwner = UUID()
    @State var rules: [SSHPortForwardRule] = []
    @State var statuses: [AirTTYForwardStatus] = []

    @State var newKind: SSHPortForwardKind = .local
    @State var remotePortInput: String = "5173"
    @State var localPortInput: String = "5173"
    @State var remoteHostInput: String = "127.0.0.1"
    @State var bindSocketPath = ""
    @State var targetSocketPath = ""

    @State var isSyncing: Bool = false
    @State var errorMessage: String = ""
    @State var previewWebURL: IdentifiableWebURL?

    var rulesPersistenceKey: String { "ios.portforwards.\(target.serverID).v1" }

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

                Section("开发端口") {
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
                                    .frame(minHeight: 44)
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

                activeForwardsSection

                customRuleCreatorSection
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .top, spacing: 0) { AirTTYWaitingForAuthentication(owner: promptOwner) }
            .airttyConnectionPrompts(owner: promptOwner)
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
                            Task { await refreshForwards() }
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
                await refreshForwards()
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

    private var activeForwardsSection: some View {
        Section("转发规则") {
            if rules.isEmpty {
                Text("暂无转发规则").foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                let status = statuses.first { $0.ruleID == rule.id.uuidString }
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rule.cliSummary).font(MobileType.monoCaptionStrong)
                        Text(statusDescription(status)).font(MobileType.caption)
                            .foregroundStyle(statusColor(for: status, enabled: rule.enabled))
                    }
                    Spacer()
                    if rule.kind == .local, let url = previewURL(for: status) {
                        Button {
                            previewWebURL = IdentifiableWebURL(url: url)
                        } label: {
                            Label("预览", systemImage: "safari")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await removeRule(id: rule.id) }
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .disabled(isSyncing)
                }
            }
        }
    }

    private func statusDescription(_ status: AirTTYForwardStatus?) -> String {
        switch status?.state {
        case .active: return "已就绪 · 活跃连接 \(status?.activeConnections ?? 0)"
        case .reconnecting: return "正在重新连接…"
        case .authRequired: return "需要重新认证"
        case .error:
            if let status, !status.error.isEmpty { return status.error }
            return "端口转发失败"
        default: return "未激活"
        }
    }

    private var customRuleCreatorSection: some View {
        Section("自定义端口映射") {
            Picker("转发模式", selection: $newKind) {
                ForEach(target.peerService == .peer ? [.local] : SSHPortForwardKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            if newKind.usesBindSocket {
                TextField("监听套接字路径", text: $bindSocketPath)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } else {
                TextField("监听端口", text: $localPortInput).keyboardType(.numberPad)
            }
            if newKind.usesTargetSocket {
                TextField("目标套接字路径（可选）", text: $targetSocketPath)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if newKind != .dynamicSOCKS5 && (!newKind.usesTargetSocket || targetSocketPath.isEmpty) {
                if target.peerService != .peer {
                    TextField("目标地址", text: $remoteHostInput)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                TextField("目标端口", text: $remotePortInput).keyboardType(.numberPad)
            }
            Button("添加转发") { Task { await addCustomForward() } }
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
