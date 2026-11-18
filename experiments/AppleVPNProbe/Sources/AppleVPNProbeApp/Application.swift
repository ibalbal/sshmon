import SwiftUI
import AppKit

@main
struct AppleVPNProbeApplication: App {
    @StateObject private var model = ProbeModel()
    var body: some Scene {
        WindowGroup("SSHMon · Apple VPN 验证") {
            ProbeView(model: model)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.prepareToTerminate() }
        }
        .windowResizability(.contentSize)
    }
}

private struct ProbeView: View {
    @ObservedObject var model: ProbeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Apple NetworkExtension 验证").font(.title3.bold())
            Text("SwiftUI + NEVPNManager + 系统 IPsec；独立于正式 App。").font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 7) {
                row("开发者签名", model.signing.teamIdentifier == nil ? "未检测到" : "已检测到")
                row("Personal VPN 权限", model.signing.hasPersonalVPNEntitlement ? "已包含" : "未包含")
                row("系统 API", model.apiReady ? "可读取配置" : "尚未通过")
                row("测试来源", model.profile?.name ?? "Pi 未读取")
                row("网关", model.profile?.gateway ?? "—")
                row("本次连接端点", model.effectiveGateway)
                row("网络基线", model.baselineDescription)
            }.font(.callout)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                GridRow {
                    Text("VPN 账号")
                    TextField("从 Pi 自动填入，可修改", text: $model.username).disabled(model.busy)
                }
                GridRow {
                    Text("VPN 密码")
                    SecureField("登录 VPN 账号的密码", text: $model.password)
                        .disabled(!model.signing.readyForConnection || !model.apiReady || model.busy)
                }
                GridRow {
                    Text("IPsec 共享密钥")
                    SecureField("Pi 配置中的共享密钥", text: $model.sharedSecret)
                        .disabled(!model.signing.readyForConnection || !model.apiReady || model.busy)
                }
            }.textFieldStyle(.roundedBorder)
            Text("账号密码用于 VPN 登录；共享密钥与系统 Pi 配置中的“共享的密钥”一致。").font(.caption).foregroundStyle(.secondary)
            LabeledContent("真实网关 IPv4") {
                TextField("可选：用于排除 Fake-IP 解析", text: $model.gatewayIPv4Override)
                    .textFieldStyle(.roundedBorder).disabled(model.busy || model.canStop)
            }
            DisclosureGroup("SSH 连通性检查（可选）") {
                Form {
                    TextField("服务器 IPv4", text: $model.target, prompt: Text("最多两个内网 IPv4，用英文逗号分隔"))
                    TextField("SSH 端口", text: $model.port)
                }.disabled(model.busy)
            }.font(.callout)
            if !model.signing.readyForConnection {
                Text("当前为未获得 Personal VPN 权限的预检查版本，密码输入暂未开放。请在独立 Xcode 工程中选择开发团队并运行签名版本。").font(.caption).foregroundStyle(.orange)
            }
            Text("共存观察实验：路由和 DNS 变化仅记录；原有 VPN 断开时停止本通道。45 秒后自动结束。凭据只保存到测试钥匙串项。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("重新检查") { Task { await model.preflight() } }.disabled(model.busy || model.canStop)
                Button("连接并验证") { Task { await model.start() } }.disabled(!model.canStart || model.canStop)
                Button("重试上次连接") { Task { await model.retrySaved() } }.disabled(!model.canRetrySaved || model.busy || model.canStop)
                    .help("沿用上次已保存的测试配置，不读取当前输入框，也不重新输入密码。")
                Button("断开") { model.stop() }.disabled(!model.canStop)
                Button("清理测试配置") { Task { await model.cleanup() } }.disabled(!model.canClean || model.busy || model.canStop)
            }
            Text(model.state).font(.callout.bold())
            Text(model.diagnostic).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView {
                Text(model.log.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 105).padding(8).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        }.padding(22).frame(width: 590)
            .task { await model.preflight() }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow { Text(title).foregroundStyle(.secondary); Text(value).textSelection(.enabled) }
    }
}
