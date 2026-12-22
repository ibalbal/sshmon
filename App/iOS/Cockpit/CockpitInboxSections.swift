import SSHMonShared
import SwiftUI

/// Inline one-sentence `AirTTY Autopilot` prompt input bar (text + iOS keyboard dictation ready).
struct CockpitAutopilotPromptBar: View {
    @Binding var text: String
    let isDispatching: Bool
    let targetNodeName: String
    let onSubmit: () -> Void

    @FocusState private var isFocused: Bool
    @State private var submitHaptic = 0

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isDispatching
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.accentText)
                .accessibilityHidden(true)

            TextField("一句话 Autopilot（@\(targetNodeName)）…", text: $text)
                .font(MobileType.subheadline)
                .textInputAutocapitalization(.never)
                .submitLabel(.send)
                .focused($isFocused)
                .onSubmit {
                    guard canSend else { return }
                    isFocused = false
                    submitHaptic += 1
                    onSubmit()
                }

            Button {
                isFocused = true
            } label: {
                Image(systemName: "mic.fill")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 32, height: 32)
                    .background(MobilePalette.elevated, in: Circle())
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("聚焦输入框以使用系统听写")

            Button {
                isFocused = false
                submitHaptic += 1
                onSubmit()
            } label: {
                Group {
                    if isDispatching {
                        ProgressView().controlSize(.mini).tint(MobilePalette.ctaForeground)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(MobileType.footnoteBold)
                    }
                }
                .frame(width: 32, height: 32)
                .background(canSend ? MobilePalette.ctaFill : MobilePalette.muted.opacity(0.28), in: Circle())
                .foregroundStyle(MobilePalette.ctaForeground)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!canSend)
            .accessibilityLabel("派发 Autopilot 目标")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .serverCard(cornerRadius: 18, border: isFocused ? MobilePalette.accent.opacity(0.50) : nil)
        .motionAware(MobileMotion.springSnappy, value: isFocused)
        .sensoryFeedback(.impact(weight: .medium), trigger: submitHaptic)
    }
}

/// Unified recent terminal recovery card rendered below inbox cards, consuming the exact same
/// deduplicated `MobileTerminalActiveEntry` (「正在进行」) & `MobileTerminalHistoryEntry` (「上次画面」)
/// models as `CockpitTerminalsView`.
struct CockpitRecentTerminalsSection: View {
    let activeEntries: [MobileTerminalActiveEntry]
    let historyEntries: [MobileTerminalHistoryEntry]
    let quickLaunchHosts: [HostSnapshot]
    let onShowAllTerminals: () -> Void
    let onAttachActiveEntry: (MobileTerminalActiveEntry) -> Void
    let onOpenHistoryEntry: (MobileTerminalHistoryEntry) -> Void
    let onOpenHost: (UUID) -> Void
    let onNewSession: () -> Void

    var body: some View {
        let topActive = Array(activeEntries.prefix(3))
        let topHistory = Array(historyEntries.prefix(2))

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("终端会话")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .padding(.leading, 4)
                Spacer()
                Button(action: onShowAllTerminals) {
                    Text("全部终端")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 0) {
                ForEach(topActive) { entry in
                    TerminalActiveRecoveryRow(entry: entry) {
                        onAttachActiveEntry(entry)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    if entry.id != topActive.last?.id || !topHistory.isEmpty {
                        Divider().overlay(MobilePalette.line).padding(.leading, 14)
                    }
                }

                ForEach(topHistory) { entry in
                    TerminalHistoryRecoveryRow(entry: entry) {
                        onOpenHistoryEntry(entry)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    if entry.id != topHistory.last?.id {
                        Divider().overlay(MobilePalette.line).padding(.leading, 14)
                    }
                }

                if topActive.isEmpty && topHistory.isEmpty {
                    ForEach(quickLaunchHosts) { host in
                        Button { onOpenHost(host.hostID) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "terminal")
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(MobilePalette.accentText)
                                    .accessibilityHidden(true)
                                Text(verbatim: host.name)
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Spacer()
                                Text("新建终端")
                                    .font(MobileType.captionStrong)
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if host.id != quickLaunchHosts.last?.id {
                            Divider().overlay(MobilePalette.line).padding(.leading, 36)
                        }
                    }
                }

                if topActive.isEmpty && topHistory.isEmpty && quickLaunchHosts.isEmpty {
                    Button(action: onNewSession) {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(MobilePalette.accentText)
                                .accessibilityHidden(true)
                            Text("新建终端")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .serverCard()
        }
    }
}
