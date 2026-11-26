import SSHMonCore
import SwiftUI

struct LocalServersSubpage: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(FleetStore.self) private var fleetStore
    @State private var showingAddServer = false
    @State private var editingServer: ServerDefinition?
    @State private var pendingDeleteServer: ServerDefinition?

    var body: some View {
        Group {
            if fleetStore.localServers.isEmpty {
                ContentUnavailableView {
                    Label("暂无本地 SSH 主机", systemImage: "server.rack")
                } description: {
                    Text("密码与私钥加密保存在 iOS 钥匙串，支持直连、跳板与组网穿透。")
                } actions: {
                    Button("添加主机") {
                        showingAddServer = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MobilePalette.pulse)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            } else {
                List {
                    Section {
                        ForEach(fleetStore.localServers) { srv in
                            HStack(spacing: 12) {
                                Button {
                                    editingServer = srv
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(srv.displayName)
                                            .font(MobileType.bodyStrong)
                                            .foregroundStyle(MobilePalette.text)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(srv.isPeerSelfHost ? "免 sshd · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                            .font(MobileType.monoCaption)
                                            .foregroundStyle(MobilePalette.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    _ = model.openTerminalForHost(srv.id)
                                } label: {
                                    Image(systemName: "terminal")
                                        .font(MobileType.subheadlineStrong)
                                        .foregroundStyle(MobilePalette.pulse)
                                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("打开终端")
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDeleteServer = srv
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    editingServer = srv
                                } label: {
                                    Label("编辑", systemImage: "pencil")
                                }
                                .tint(MobilePalette.badgeBlue)
                            }
                        }
                    } footer: {
                        Text("左滑可编辑或删除主机，点按右侧终端图标直接发起会话。")
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            }
        }
        .navigationTitle("本地 SSH 主机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddServer = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加主机")
            }
        }
        .sheet(isPresented: $showingAddServer) {
            ServerEditorSheet(existing: nil)
        }
        .sheet(item: $editingServer) { srv in
            ServerEditorSheet(existing: srv)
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
