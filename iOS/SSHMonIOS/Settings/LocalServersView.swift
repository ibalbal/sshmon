import SwiftUI

struct LocalServersSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingAddServer = false
    @State private var editingServer: ServerDefinition?
    @State private var pendingDeleteServer: ServerDefinition?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if model.localServers.isEmpty {
                        MobileGlassCard(cornerRadius: 20, padding: 24) {
                            VStack(spacing: 10) {
                                Image(systemName: "server.rack")
                                    .font(MobileType.tileMetric)
                                    .foregroundStyle(MobilePalette.secondary)
                                Text("暂无本地 SSH 主机")
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                Text("密码与私钥严格加密保存在 iOS 钥匙串，支持直连、跳板与组网穿透。")
                                    .font(MobileType.footnote)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .multilineTextAlignment(.center)
                                Button {
                                    showingAddServer = true
                                } label: {
                                    Text("添加主机")
                                        .font(MobileType.footnoteBold)
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 44)
                                        .background(MobilePalette.ctaFill, in: Capsule())
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        ForEach(model.localServers) { srv in
                            MobileGlassCard(cornerRadius: 17, padding: 13) {
                                HStack(spacing: 6) {
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(srv.displayName)
                                                .font(MobileType.cardTitle)
                                                .foregroundStyle(MobilePalette.text)
                                                .lineLimit(1)
                                            Text(srv.isPeerSelfHost ? "免 sshd · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                                .font(MobileType.monoCaption)
                                                .foregroundStyle(MobilePalette.secondary)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        _ = model.openTerminalForHost(srv.id)
                                    } label: {
                                        Image(systemName: "terminal.fill")
                                            .font(MobileType.captionStrong)
                                            .foregroundStyle(MobilePalette.pulse)
                                            .frame(width: 34, height: 34)
                                            .background(MobilePalette.elevated, in: Circle())
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("打开终端")

                                    Menu {
                                        Button {
                                            editingServer = srv
                                        } label: {
                                            Label("编辑主机配置", systemImage: "pencil")
                                        }
                                        Button {
                                            _ = model.openTerminalForHost(srv.id)
                                        } label: {
                                            Label("打开终端", systemImage: "terminal")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            pendingDeleteServer = srv
                                        } label: {
                                            Label("删除主机…", systemImage: "trash")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(MobileType.captionBold)
                                            .foregroundStyle(MobilePalette.secondary)
                                            .frame(width: 34, height: 34)
                                            .background(MobilePalette.elevated, in: Circle())
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("本地 SSH 主机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddServer = true
                } label: {
                    Image(systemName: "plus").fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showingAddServer) {
            ServerEditorSheet(existing: nil).environmentObject(model)
        }
        .sheet(item: $editingServer) { srv in
            ServerEditorSheet(existing: srv).environmentObject(model)
        }
        .confirmationDialog(
            "确认删除此主机？",
            isPresented: Binding(
                get: { pendingDeleteServer != nil },
                set: { if !$0 { pendingDeleteServer = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteServer
        ) { srv in
            Button("删除「\(srv.displayName)」及凭据", role: .destructive) {
                model.deleteServer(id: srv.id)
                pendingDeleteServer = nil
            }
            Button("取消", role: .cancel) { pendingDeleteServer = nil }
        }
    }
}
