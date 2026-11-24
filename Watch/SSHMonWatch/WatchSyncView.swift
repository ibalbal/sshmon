import SwiftUI
import SSHMonShared

struct WatchSyncView: View {
    @ObservedObject var model: WatchModel
    @ObservedObject private var link = WatchLink.shared
    @Environment(\.dismiss) private var dismiss

    var previewLinkState: WatchLinkState? = nil

    @State private var showSuccessCheck = false
    @State private var syncSuccessTrigger = 0
    @State private var syncFailureTrigger = 0

    private var effectiveLinkState: WatchLinkState {
        previewLinkState ?? link.state
    }

    private var statusDescriptor: (title: String, dotColor: Color) {
        if !model.configured && !model.isDemo {
            return ("未配对", WatchPalette.secondary)
        }
        if effectiveLinkState == .reachable {
            return ("iPhone 已连接", WatchPalette.accent)
        }
        if model.activeChannel == .cloudServer || (model.hasCloudCredential && !model.cloudEndpointHost.isEmpty) {
            return ("云端同步", WatchPalette.flow)
        }
        if effectiveLinkState == .backgroundOnly {
            return ("仅后台同步", WatchPalette.warning)
        }
        return ("未配对", WatchPalette.secondary)
    }

    private var channelSubtitle: String {
        if !model.configured && !model.isDemo {
            return "请在 iPhone 上打开 SSH Mon 登录"
        }
        let timeText = WatchFormat.time(model.effectiveCacheUpdatedAt)
        switch model.activeChannel {
        case .iphoneBluetooth:
            return "上次同步 \(timeText) · iPhone 蓝牙"
        case .cloudServer:
            return "上次同步 \(timeText) · 云端"
        case .cached:
            return model.effectiveCacheUpdatedAt != nil ? "上次同步 \(timeText) · 缓存" : "等待首次同步"
        }
    }

    var body: some View {
        let status = statusDescriptor
        NavigationStack {
            List {
                // Status header
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(status.dotColor)
                                .frame(width: 8, height: 8)
                                .watchMotionAware(WatchMotion.content, value: status.dotColor)

                            Text(status.title)
                                .font(.headline)
                                .foregroundStyle(WatchPalette.text)
                                .contentTransition(.interpolate)
                        }

                        Text(channelSubtitle)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(WatchPalette.secondary)
                            .contentTransition(.interpolate)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 2, bottom: 4, trailing: 2))

                    if !model.message.isEmpty && !model.isDemo {
                        Label(model.message, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(WatchPalette.warning)
                            .listRowBackground(WatchPalette.warning.opacity(0.14))
                    }
                }

                // Primary CTA pill: 立即同步
                Section {
                    Button {
                        Task { await runManualSync() }
                    } label: {
                        HStack(spacing: 6) {
                            WatchSyncAnimatedIcon(
                                isSyncing: model.isSyncingManually,
                                showSuccessCheckmark: showSuccessCheck
                            )
                            Text(model.isSyncingManually ? "同步中…" : (showSuccessCheck ? "已同步" : "立即同步"))
                                .font(.headline)
                                .contentTransition(.interpolate)
                        }
                        .foregroundStyle(WatchPalette.accentInk)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(WatchPalette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSyncingManually)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                }

                // Secondary navigation links
                Section {
                    NavigationLink {
                        WatchWidgetGallery(model: model)
                    } label: {
                        Text("管理表盘组件")
                            .font(.footnote.weight(.medium))
                            .frame(minHeight: 40)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(WatchPalette.surface)
                    )

                    NavigationLink {
                        WatchAdvancedView(model: model, onDisconnected: { dismiss() })
                    } label: {
                        HStack {
                            Text("高级")
                                .font(.footnote.weight(.medium))
                            Spacer(minLength: 4)
                            Text("诊断 · 断开")
                                .font(.caption2)
                                .foregroundStyle(WatchPalette.secondary)
                        }
                        .frame(minHeight: 40)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(WatchPalette.surface)
                    )
                }
            }
            .navigationTitle("同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .sensoryFeedback(.success, trigger: syncSuccessTrigger)
            .sensoryFeedback(.error, trigger: syncFailureTrigger)
            .onAppear {
                link.refreshDiagnostics()
            }
        }
    }

    private func runManualSync() async {
        showSuccessCheck = false
        await model.syncNow()
        if model.refreshFailed || !model.message.isEmpty {
            syncFailureTrigger += 1
        } else {
            showSuccessCheck = true
            syncSuccessTrigger += 1
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                await MainActor.run {
                    showSuccessCheck = false
                }
            }
        }
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All 6 Watch Sync States)

#if DEBUG
#Preview("手表同步 · iPhone 已连接") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: true, activeChannel: .iphoneBluetooth),
        previewLinkState: .reachable
    )
}

#Preview("手表同步 · 仅后台") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: true, activeChannel: .cached, hasCloudCredential: false),
        previewLinkState: .backgroundOnly
    )
}

#Preview("手表同步 · 云端") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: true, activeChannel: .cloudServer, hasCloudCredential: true),
        previewLinkState: .backgroundOnly
    )
}

#Preview("手表同步 · 未配对") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: false),
        previewLinkState: .notPaired
    )
}

#Preview("手表同步 · 同步中") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: true, activeChannel: .iphoneBluetooth, isSyncingManually: true),
        previewLinkState: .reachable
    )
}

#Preview("手表同步 · 同步失败") {
    WatchSyncView(
        model: .makePreview(
            hosts: [],
            configured: true,
            activeChannel: .cached,
            refreshFailed: true,
            message: "iPhone 蓝牙暂不可达，请保持手机蓝牙开启并打开 SSH Mon。"
        ),
        previewLinkState: .backgroundOnly
    )
}
#endif
