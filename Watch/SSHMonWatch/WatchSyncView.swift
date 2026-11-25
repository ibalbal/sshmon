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
            return ("iPhone 已连接", WatchPalette.opsGreen)
        }
        if model.activeChannel == .cloudServer || (model.hasCloudCredential && !model.cloudEndpointHost.isEmpty) {
            return ("云端同步", WatchPalette.opsBlueText)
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
        case .iphoneBluetooth: return "\(timeText) · 蓝牙通道"
        case .cloudServer: return "\(timeText) · 云端通道"
        case .cached: return model.effectiveCacheUpdatedAt != nil ? "\(timeText) · 本地缓存" : "等待首次同步"
        }
    }

    var body: some View {
        let status = statusDescriptor
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(status.dotColor)
                                .frame(width: 7.5, height: 7.5)
                                .watchMotionAware(WatchMotion.content, value: status.dotColor)

                            Text(status.title)
                                .font(.headline)
                                .foregroundStyle(WatchPalette.text)
                                .contentTransition(.interpolate)
                        }

                        Text(channelSubtitle)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(WatchPalette.secondary)
                            .contentTransition(.interpolate)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(WatchPalette.card)
                    )

                    if !model.message.isEmpty && !model.isDemo {
                        Label(model.message, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(WatchPalette.warning)
                            .listRowBackground(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(WatchPalette.card)
                            )
                    }
                }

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
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(WatchPalette.opsBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSyncingManually)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                }

                Section {
                    NavigationLink {
                        WatchWidgetGallery(model: model)
                    } label: {
                        Text("表盘组件")
                            .font(.footnote.weight(.medium))
                            .frame(minHeight: 38)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(WatchPalette.card)
                    )

                    NavigationLink {
                        WatchAdvancedView(model: model, onDisconnected: { dismiss() })
                    } label: {
                        Text("诊断与断开")
                            .font(.footnote.weight(.medium))
                            .frame(minHeight: 38)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(WatchPalette.card)
                    )
                }
            }
            .containerBackground(for: .navigation) { Color.black }
            .navigationTitle("同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
            }
            .sensoryFeedback(.success, trigger: syncSuccessTrigger)
            .sensoryFeedback(.error, trigger: syncFailureTrigger)
            .onAppear { link.refreshDiagnostics() }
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
                await MainActor.run { showSuccessCheck = false }
            }
        }
    }
}

#if DEBUG
#Preview("Watch Sync · Server Ops") {
    WatchSyncView(
        model: .makePreview(hosts: [], configured: true, activeChannel: .iphoneBluetooth),
        previewLinkState: .reachable
    )
}
#endif
