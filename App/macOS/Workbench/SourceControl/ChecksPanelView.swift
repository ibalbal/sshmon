import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

/// CI Checks panel: PR badge, pass / fail / pending / skipping rows, `https://`-only external
/// links, polling cadence indicator (`已暂停` while hidden), manual `[刷新]`, and 1-click
/// `[发回终端修复]` for failing checks.
struct ChecksPanelView: View {
    @Bindable var store: SourceControlPanelState
    var emptyHint: String = "当前节点没有可用的本地 Git 仓库。"

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsPalette.divider.frame(height: 0.75)
            if store.repoPath == nil {
                placeholder(icon: "checklist", title: "CI 检查", subtitle: emptyHint)
            } else if let hint = store.ghAvailability.hint {
                placeholder(icon: store.ghAvailability == .noPullRequest ? "arrow.triangle.pull" : "terminal", title: "CI 检查", subtitle: hint)
            } else if store.checks.isEmpty {
                if store.isRefreshingChecks {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    placeholder(icon: "checklist", title: "暂无检查", subtitle: "该 PR 还没有 CI 检查结果。")
                }
            } else {
                checksList
            }
        }
        .onAppear { store.setChecksPanelVisible(true) }
        .onDisappear { store.setChecksPanelVisible(false) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let pr = store.prSummary {
                    Text(verbatim: "#\(pr.number)")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(pr.isDraft ? MonitorColor.text : SettingsPalette.onAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(pr.isDraft ? SettingsPalette.subtleFill : MonitorColor.mint, in: Capsule())
                    Text(verbatim: pr.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    if let url = ChecksLinkValidator.safeExternalURL(pr.url) {
                        Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "arrow.up.right.square") }
                            .buttonStyle(MonitorControlStyle(icon: true))
                            .help(Text(verbatim: "在浏览器中打开 PR"))
                            .accessibilityLabel(Text(verbatim: "在浏览器中打开 PR #\(pr.number)"))
                    }
                } else {
                    Text(verbatim: "Pull Request").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                }
                Spacer(minLength: 4)
                Button { Task { @MainActor in await store.refreshChecksNow() } } label: {
                    if store.isRefreshingChecks { ProgressView().controlSize(.mini) } else { Text(verbatim: "刷新") }
                }
                .controlSize(.small)
                .disabled(store.repoPath == nil || store.isRefreshingChecks)
            }
            HStack(spacing: 8) {
                cadenceIndicator
                Spacer()
                if !store.failingChecks.isEmpty {
                    Button(action: sendFailingChecksFromButton) {
                        HStack(spacing: 4) {
                            Image(systemName: "wrench.and.screwdriver.fill")
                            Text(verbatim: "发回终端修复 (\(store.failingChecks.count))")
                                .monospacedDigit()
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsPalette.onCoral)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.coral)
                    .controlSize(.small)
                    .disabled(!canSendFailingChecks)
                }
            }
            if let error = store.lastError, !error.isEmpty {
                Text(verbatim: error).font(.system(size: 10.5)).foregroundStyle(MonitorColor.coral).lineLimit(2)
            } else if let notice = store.statusNotice, !notice.isEmpty {
                Text(verbatim: notice).font(.system(size: 10.5)).foregroundStyle(MonitorColor.mint).lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.toolbar)
    }

    var canSendFailingChecks: Bool {
        !store.failingChecks.isEmpty && !store.isSendingChecksPrompt && store.hasTerminalDeliveryWiring
    }

    func sendFailingChecksFromButton() {
        guard canSendFailingChecks else { return }
        guard let boundTarget = store.captureActiveWriteTarget?() else {
            store.lastError = "没有可投递的终端。"
            return
        }
        Task { @MainActor in
            await store.sendFailingChecksToTerminal(boundTarget: boundTarget)
        }
    }

    private var cadenceIndicator: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(store.isChecksPanelVisible ? MonitorColor.mint : SettingsPalette.tertiaryText)
                .frame(width: 6, height: 6)
            Text(verbatim: cadenceText)
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MonitorColor.secondary)
        }
    }

    private var cadenceText: String {
        guard store.isChecksPanelVisible, let interval = store.currentPollInterval else { return "已暂停" }
        let base = "每 \(Int(interval))s 轮询"
        guard let last = store.lastChecksRefreshAt else { return base }
        return "\(base) · \(Self.timeFormatter.string(from: last))"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var checksList: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(store.checks) { check in
                    checkRow(check)
                    SettingsPalette.divider.frame(height: 0.5)
                }
            }
        }
    }

    private func checkRow(_ check: PRCheckItem) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: Self.symbol(for: check.bucket))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Self.tint(for: check.bucket))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: check.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                if !check.workflow.isEmpty || !check.summary.isEmpty {
                    Text(verbatim: [check.workflow, check.summary].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if let url = ChecksLinkValidator.safeExternalURL(check.link) {
                Button { NSWorkspace.shared.open(url) } label: {
                    Image(systemName: "arrow.up.right.square").font(.system(size: 11))
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .foregroundStyle(MonitorColor.blue)
                .help(Text(verbatim: "打开检查详情"))
                .accessibilityLabel(Text(verbatim: "打开 \(check.name) 详情"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    static func symbol(for bucket: PRCheckBucket) -> String {
        switch bucket {
        case .pass: return "checkmark.circle.fill"
        case .fail: return "xmark.octagon.fill"
        case .pending: return "clock.fill"
        case .skipping: return "forward.circle"
        case .cancel: return "minus.circle"
        }
    }

    static func tint(for bucket: PRCheckBucket) -> Color {
        switch bucket {
        case .pass: return MonitorColor.mint
        case .fail: return MonitorColor.coral
        case .pending: return MonitorColor.copper
        case .skipping, .cancel: return MonitorColor.secondary
        }
    }

    private func placeholder(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 24, weight: .light)).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: title).font(.system(size: 13, weight: .semibold)).foregroundStyle(MonitorColor.text)
            Text(verbatim: subtitle).font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
