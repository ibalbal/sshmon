import SwiftUI
import UIKit
import SSHMonShared

struct WatchDiagnosticsView: View {
    @ObservedObject private var watchSync = WatchLink.shared
    @State private var copiedDiagnostics = false
    @State private var copyFeedbackTrigger = 0

    var body: some View {
        let diag = watchSync.diagnostics
        List {
            Section("WatchConnectivity 状态") {
                row("activationState", diag.activationState.shortLabel)
                row("isPaired", (diag.isPaired == true) ? "是" : "否")
                row("isWatchAppInstalled", (diag.isWatchAppInstalled == true) ? "是" : "否")
                row("isReachable", diag.isReachable ? "是" : "否")
                row("isComplicationEnabled", (diag.isComplicationEnabled == true) ? "是" : "否")
                row("本端 Bundle ID", diag.bundleID.isEmpty ? "—" : diag.bundleID)
                row("待发队列 (UserInfo)", "\(diag.outstandingUserInfoTransfers)")
            }

            Section("通道时间戳") {
                row("Context 发送 / 接收", "\(MobileFormat.clockTime(diag.lastContextSentAt)) / \(MobileFormat.clockTime(diag.lastContextReceivedAt))")
                row("UserInfo 发送 / 接收", "\(MobileFormat.clockTime(diag.lastUserInfoSentAt)) / \(MobileFormat.clockTime(diag.lastUserInfoReceivedAt))")
                row("表盘直推发送", MobileFormat.clockTime(diag.lastComplicationSentAt))
                row("Message 发送 / 接收", "\(MobileFormat.clockTime(diag.lastMessageSentAt)) / \(MobileFormat.clockTime(diag.lastMessageReceivedAt))")
            }

            Section("最近错误") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("WCError")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                    Text(diag.lastError.map { "\($0.summary) (\(MobileFormat.clockTime($0.recordedAt)))" } ?? "无")
                        .font(MobileType.monoCaption)
                        .foregroundStyle(diag.lastError == nil ? MobilePalette.text : MobilePalette.coral)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }

            Section {
                Button {
                    watchSync.refreshDiagnostics()
                    UIPasteboard.general.string = watchSync.diagnostics.formattedReport()
                    copiedDiagnostics = true
                    copyFeedbackTrigger += 1
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: copiedDiagnostics ? "checkmark.circle.fill" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                        Text(copiedDiagnostics ? "已复制全部诊断文本" : "复制全部诊断文本")
                            .font(MobileType.bodyStrong)
                    }
                    .foregroundStyle(copiedDiagnostics ? MobilePalette.pulse : MobilePalette.text)
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
        .navigationTitle("连接诊断")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: copyFeedbackTrigger)
        .onAppear {
            watchSync.refreshDiagnostics()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(MobileType.footnote)
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
                .multilineTextAlignment(.trailing)
        }
    }
}
