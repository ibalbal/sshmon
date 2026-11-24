import SwiftUI

struct CloudAccountSheet: View {
    private enum Field { case url, user, pass }

    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var serverURLInput = ""
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var isRegisterMode = false
    @State private var showingLogoutConfirm = false
    @FocusState private var focusedField: Field?

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView {
                    VStack(spacing: 14) {
                        if let bundle = model.authBundle {
                            MobileGlassCard(cornerRadius: 18, padding: 16) {
                                VStack(alignment: .leading, spacing: 11) {
                                    MobileBentoHeader(icon: "person.crop.circle.badge.checkmark", title: "当前组网账号")

                                    detailRow("用户名", "\(bundle.user.username) (\(bundle.user.role))")
                                    detailRow("服务端点", bundle.serverUrl)
                                    detailRow("连线状态", model.daemonStatus.signalConnected ? "在线连接" : "重连中")
                                    detailRow("互联节点", "\(model.daemonStatus.peers.count) 台")

                                    HStack(spacing: 10) {
                                        Button {
                                            Task {
                                                await model.refreshMeshPeers()
                                                await model.refreshSnapshotsOnce()
                                            }
                                        } label: {
                                            Label("刷新节点与快照", systemImage: "arrow.clockwise")
                                                .font(MobileType.footnoteStrong)
                                                .frame(maxWidth: .infinity, minHeight: 44)
                                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.text)
                                        }
                                        .buttonStyle(.plain)

                                        Button(role: .destructive) {
                                            showingLogoutConfirm = true
                                        } label: {
                                            Text("退出登录")
                                                .font(MobileType.footnoteStrong)
                                                .padding(.horizontal, 16)
                                                .frame(minHeight: 44)
                                                .background(MobilePalette.coral.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.coral)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.top, 4)
                                }
                            }
                        } else {
                            MobileGlassCard(cornerRadius: 18, padding: 16) {
                                VStack(alignment: .leading, spacing: 12) {
                                    Picker("模式", selection: $isRegisterMode) {
                                        Text("账号登录").tag(false)
                                        Text("注册新账号").tag(true)
                                    }
                                    .pickerStyle(.segmented)

                                    TextField("服务端地址 (https://mesh.example.com)", text: $serverURLInput)
                                        .focused($focusedField, equals: .url)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .keyboardType(.URL)
                                        .submitLabel(.next)
                                        .onSubmit { focusedField = .user }
                                        .font(MobileType.body)
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    TextField("用户名", text: $usernameInput)
                                        .focused($focusedField, equals: .user)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .submitLabel(.next)
                                        .onSubmit { focusedField = .pass }
                                        .font(MobileType.body)
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    SecureField("密码", text: $passwordInput)
                                        .focused($focusedField, equals: .pass)
                                        .submitLabel(.go)
                                        .onSubmit { submitAuth() }
                                        .font(MobileType.body)
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    if !model.authErrorMessage.isEmpty {
                                        Text(model.authErrorMessage)
                                            .font(MobileType.footnote)
                                            .foregroundStyle(MobilePalette.coral)
                                    }

                                    Button(action: submitAuth) {
                                        HStack(spacing: 6) {
                                            if model.isAuthenticating {
                                                ProgressView().scaleEffect(0.85)
                                            }
                                            Text(isRegisterMode ? "注册并接入" : "登录并同步")
                                                .font(MobileType.subheadlineStrong)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: 46)
                                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isAuthenticating)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("组网与多端账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("确认退出当前账号？", isPresented: $showingLogoutConfirm, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task {
                        await model.logout()
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submitAuth() {
        focusedField = nil
        Task {
            await model.loginOrRegister(
                isRegister: isRegisterMode,
                serverURL: serverURLInput,
                username: usernameInput,
                password: passwordInput
            )
            if model.authBundle != nil {
                passwordInput = ""
                dismiss()
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(MobilePalette.secondary)
            Spacer()
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
        }
        .font(MobileType.footnote)
    }
}

struct ShareRedeemSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var feedback = ""
    @State private var isError = false

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                VStack(spacing: 14) {
                    MobileGlassCard(cornerRadius: 18, padding: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            MobileBentoHeader(icon: "qrcode", title: "输入节点共享码")
                            TextField("SM-XXXX-XXXX", text: $code)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(MobileType.monoSubheadline)
                                .padding(12)
                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                            if !feedback.isEmpty {
                                Text(feedback)
                                    .font(MobileType.footnote)
                                    .foregroundStyle(isError ? MobilePalette.coral : MobilePalette.mint)
                            }

                            Button {
                                Task { await redeem() }
                            } label: {
                                Text("兑换接入")
                                    .font(MobileType.subheadlineStrong)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                            .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("兑换共享节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func redeem() async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let grant = try await model.redeemShareCode(trimmed)
            isError = false
            feedback = "已接入共享节点：\(grant.nodeName)"
            code = ""
        } catch {
            isError = true
            feedback = "兑换失败：\(error.localizedDescription)"
        }
    }
}
