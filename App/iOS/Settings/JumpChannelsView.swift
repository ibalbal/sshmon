import SSHMonCore
import SwiftUI
import UIKit

struct JumpChannelsSubpage: View {
    @Environment(FleetStore.self) private var fleetStore
    @State private var showingAddJump = false
    @State private var editingJump: SSHJumpChannel?
    @State private var pendingDeleteJump: SSHJumpChannel?
    @State private var deleteError: String?

    var body: some View {
        Group {
            if fleetStore.jumpChannels.isEmpty {
                ContentUnavailableView {
                    Label("暂无 SSH 跳板通道", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                } description: {
                    Text("添加堡垒机或公网跳板后，内网目标主机可直接复用跳板隧道。")
                } actions: {
                    Button("添加跳板通道") {
                        showingAddJump = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MobilePalette.pulse)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            } else {
                List {
                    Section {
                        ForEach(fleetStore.jumpChannels) { jump in
                            Button {
                                editingJump = jump
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(jump.displayName)
                                            .font(MobileType.bodyStrong)
                                            .foregroundStyle(MobilePalette.text)
                                        Text("\(jump.username)@\(jump.host):\(jump.port)")
                                            .font(MobileType.monoCaption)
                                            .foregroundStyle(MobilePalette.secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(MobileType.captionStrong)
                                        .foregroundStyle(MobilePalette.muted)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    if let error = fleetStore.jumpChannelDeletionError(for: jump.id) {
                                        deleteError = error
                                    } else {
                                        pendingDeleteJump = jump
                                    }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    editingJump = jump
                                } label: {
                                    Label("编辑", systemImage: "pencil")
                                }
                                .tint(MobilePalette.badgePurple)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            }
        }
        .navigationTitle("SSH 跳板通道")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAddJump = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加跳板通道")
            }
        }
        .sheet(isPresented: $showingAddJump) {
            JumpChannelEditorSheet(existing: nil)
        }
        .sheet(item: $editingJump) { jump in
            JumpChannelEditorSheet(existing: jump)
        }
        .confirmationDialog(
            "确认删除此跳板通道？",
            isPresented: Binding(
                get: { pendingDeleteJump != nil },
                set: { if !$0 { pendingDeleteJump = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteJump
        ) { jump in
            Button("删除「\(jump.displayName)」", role: .destructive) {
                pendingDeleteJump = nil
                do {
                    try fleetStore.configuration.deleteJumpChannel(id: jump.id)
                } catch {
                    deleteError = error.localizedDescription
                }
            }
            Button("取消", role: .cancel) { pendingDeleteJump = nil }
        }
        .alert("无法删除跳板通道", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("好", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
    }
}

struct JumpChannelEditorSheet: View {
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss

    let existing: SSHJumpChannel?

    @State private var name: String = ""
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var auth: SSHAuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var errorText: String = ""
    /// What the form opened with (P1-7): saves are computed against it; `.unreadable` blocks saving.
    @State private var didPopulate = false
    @State private var credentialBasis = FleetCredentialEditor.unsaved

    var body: some View {
        NavigationStack {
            Form {
                Section("跳板机地址") {
                    TextField("名称（如 生产堡垒机）", text: $name)
                    TextField("IP 或域名", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("认证凭据（仅存钥匙串）") {
                    Picker("方式", selection: $auth) {
                        Text("密码").tag(SSHAuthenticationMethod.password)
                        Text("SSH 私钥").tag(SSHAuthenticationMethod.privateKey)
                    }
                    .pickerStyle(.segmented)

                    if auth == .password {
                        SecureField("跳板登录密码", text: $password)
                    } else {
                        HStack {
                            Text("PEM / OpenSSH 私钥")
                                .font(MobileType.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("从剪贴板粘贴") {
                                if let str = UIPasteboard.general.string, !str.isEmpty {
                                    privateKeyPEM = str
                                }
                            }
                            .font(MobileType.captionStrong)
                        }
                        TextEditor(text: $privateKeyPEM)
                            .font(MobileType.monoCaption)
                            .frame(minHeight: 100)
                        SecureField("私钥口令（选填）", text: $passphrase)
                    }
                }
                if !errorText.isEmpty {
                    Section { Text(errorText).foregroundStyle(MobilePalette.coral).font(MobileType.caption) }
                }
            }
            .navigationTitle(existing == nil ? "添加跳板通道" : "编辑跳板通道")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.fontWeight(.bold).disabled(credentialBasis.isUnreadable)
                }
            }
            .onAppear {
                guard !didPopulate else { return }
                didPopulate = true
                if let j = existing {
                    name = j.name; host = j.host; port = String(j.port); username = j.username
                    auth = j.authentication == .privateKey ? .privateKey : .password
                    // The committed material populates the form; a failed read blocks saving (P1-7).
                    credentialBasis = fleetStore.configuration.editor(for: j)
                    let sec = credentialBasis.material
                    password = sec.password; privateKeyPEM = sec.privateKeyPEM; passphrase = sec.passphrase
                    if credentialBasis.isUnreadable {
                        errorText = FleetCredentialVault.Refusal.editBasisUnreadable.localizedDescription
                    }
                }
            }
            .onChange(of: host) { clearPasswordForChangedAddress() }
            .onChange(of: port) { clearPasswordForChangedAddress() }
            .onChange(of: username) { clearPasswordForChangedAddress() }
            .onChange(of: auth) { clearPasswordForChangedAddress() }
        }
    }

    private func clearPasswordForChangedAddress() {
        guard let existing else { return }
        if host != existing.host || Int(port) != existing.port || username != existing.username
            || auth != (existing.authentication == .privateKey ? .privateKey : .password) {
            password = ""
        }
    }

    private func save() {
        let id = existing?.id ?? UUID()
        let portNum = Int(port) ?? 22
        guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
              !username.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorText = "请填写跳板主机地址与用户名。"
            return
        }
        let ch = SSHJumpChannel(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: auth,
            identityFile: auth == .privateKey ? "keychain://inline" : "",
            parentJumpChannelID: existing?.parentJumpChannelID
        )
        do {
            try fleetStore.configuration.upsertJumpChannel(
                ch, basis: credentialBasis, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase)
            )
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
