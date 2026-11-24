import SwiftUI
import SSHMonShared

struct WatchAdvancedView: View {
    @ObservedObject var model: WatchModel
    @ObservedObject private var link = WatchLink.shared
    var onDisconnected: (() -> Void)? = nil

    @State private var confirmDisconnect = false
    @State private var errorMessage = ""

    var body: some View {
        let diag = link.diagnostics
        List {
            Section("云端回退") {
                diagRow("端点", model.cloudEndpointHost.isEmpty ? "未配置" : model.cloudEndpointHost)
                diagRow("只读令牌", model.hasCloudCredential ? "已配置" : "未配置")
            }

            Section("连接诊断") {
                diagRow("链路状态", link.state.rawValue)
                diagRow("激活状态", diag.activationState.shortLabel)
                diagRow("手机已装", diag.isCompanionAppInstalled.map { $0 ? "是" : "否" } ?? "—")
                diagRow("实时可达", diag.isReachable ? "是" : "否")
                diagRow("待发队列", "\(diag.outstandingUserInfoTransfers)")
                diagStack("本端包名", diag.bundleID.isEmpty ? "—" : diag.bundleID)
                diagStack("配对包名", (diag.companionBundleID?.isEmpty == false) ? diag.companionBundleID! : "—")
                diagRow("Context 收", WatchFormat.time(diag.lastContextReceivedAt))
                diagRow("UserInfo 收", WatchFormat.time(diag.lastUserInfoReceivedAt))
                diagRow("Msg 发/收", "\(WatchFormat.time(diag.lastMessageSentAt))/\(WatchFormat.time(diag.lastMessageReceivedAt))")
                diagStack("最近错误", diag.lastError?.summary ?? "无", warning: diag.lastError != nil)
            }

            Section {
                Button {
                    if model.isDemo { model.endDemo() } else { model.showDemo() }
                    onDisconnected?()
                } label: {
                    Label(model.isDemo ? "退出演示" : "体验演示", systemImage: model.isDemo ? "stop.circle" : "play")
                }

                if model.configured {
                    Button("断开并清除手表缓存", role: .destructive) {
                        confirmDisconnect = true
                    }
                }
            }

            if !errorMessage.isEmpty {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(WatchPalette.warning)
                }
            }
        }
        .navigationTitle("高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            link.refreshDiagnostics()
        }
        .confirmationDialog("断开并清除手表缓存？", isPresented: $confirmDisconnect) {
            Button("断开并清除手表缓存", role: .destructive) {
                do {
                    try model.disconnect()
                    onDisconnected?()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(WatchPalette.secondary)
            Spacer(minLength: 4)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(.footnote)
    }

    private func diagStack(_ label: String, _ value: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(WatchPalette.secondary)
            Text(value)
                .font(.caption2.monospaced())
                .foregroundStyle(warning ? WatchPalette.warning : WatchPalette.text)
        }
    }
}
