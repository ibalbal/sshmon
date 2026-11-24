import SwiftUI
import UIKit

struct JumpChannelsSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingAddJump = false
    @State private var editingJump: SSHJumpChannel?
    @State private var pendingDeleteJump: SSHJumpChannel?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            if model.jumpChannels.isEmpty {
                ScrollView(showsIndicators: false) {
                    MobileGlassCard(cornerRadius: 20, padding: 24) {
                        VStack(spacing: 10) {
                            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                .font(MobileType.tileMetric)
                                .foregroundStyle(MobilePalette.secondary)
                            Text("暂无 SSH 跳板通道")
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                            Text("添加堡垒机或公网跳板后，内网目标主机可直接复用跳板隧道。")
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                showingAddJump = true
                            } label: {
                                Text("添加跳板通道")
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
                    .padding(16)
                }
            } else {
                List {
                    ForEach(model.jumpChannels) { jump in
                        MobileGlassCard(cornerRadius: 17, padding: 13) {
                            Button {
                                editingJump = jump
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(jump.displayName)
                                            .font(MobileType.cardTitle)
                                            .foregroundStyle(MobilePalette.text)
                                        Text("\(jump.username)@\(jump.host):\(jump.port)")
                                            .font(MobileType.monoCaption)
                                            .foregroundStyle(MobilePalette.secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(MobileType.micro)
                                        .foregroundStyle(MobilePalette.muted)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                pendingDeleteJump = jump
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                editingJump = jump
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("SSH 跳板通道")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAddJump = true } label: {
                    Image(systemName: "plus").fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showingAddJump) {
            JumpChannelEditorSheet(existing: nil).environmentObject(model)
        }
        .sheet(item: $editingJump) { jump in
            JumpChannelEditorSheet(existing: jump).environmentObject(model)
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
                model.deleteJumpChannel(id: jump.id)
                pendingDeleteJump = nil
            }
            Button("取消", role: .cancel) { pendingDeleteJump = nil }
        }
    }
}

struct JumpChannelEditorSheet: View {
    @EnvironmentObject private var model: MobileAppModel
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
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.fontWeight(.bold) }
            }
            .onAppear {
                if let j = existing {
                    name = j.name; host = j.host; port = String(j.port); username = j.username
                    auth = j.authentication == .privateKey ? .privateKey : .password
                    let sec = MobileKeychainStore.shared.readJumpSecrets(jumpID: j.id)
                    password = sec.password; privateKeyPEM = sec.privateKeyPEM; passphrase = sec.passphrase
                }
            }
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
            identityFile: auth == .privateKey ? "keychain://inline" : ""
        )
        do {
            try model.upsertJumpChannel(ch, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
