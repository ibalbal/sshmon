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
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MobilePalette.accentText)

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
                    .font(.system(size: 13, weight: .semibold))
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
                            .font(.system(size: 13, weight: .bold))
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

/// Shared row for cold-launch recoverable 12h persistent remote PTY records.
struct CockpitRecoverablePTYRow: View {
    let record: PersistentPTYSessionRecord
    let onReattach: () -> Void

    private var subtitleText: String {
        let bytesText = ByteCountFormatter.string(
            fromByteCount: Int64(min(record.receivedBytes, UInt64(Int64.max))),
            countStyle: .binary
        )
        let remainHours = max(1, Int(ceil(record.remainingTTL() / 3600)))
        return "12h PTY · 已收 \(bytesText) · 剩余约 \(remainHours)h"
    }

    var body: some View {
        Button(action: onReattach) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MobilePalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.title.isEmpty ? record.ptySessionID : record.title)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Text("续接")
                    .font(MobileType.captionBold)
                    .foregroundStyle(MobilePalette.accentText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(MobilePalette.accentSoft, in: Capsule())
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Quick-reattach 「最近活跃终端」 section rendered below inbox cards so empty inbox is never blank.
struct CockpitRecentTerminalsSection: View {
    let sessions: [MobileTerminalSessionController]
    let recoverableRecords: [PersistentPTYSessionRecord]
    let quickLaunchHosts: [HostSnapshot]
    let onShowAllTerminals: () -> Void
    let onSelectSession: (UUID) -> Void
    let onReattachRecord: (PersistentPTYSessionRecord) -> Void
    let onOpenHost: (UUID) -> Void
    let onNewSession: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近活跃终端")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .padding(.leading, 4)
                Spacer()
                Button("全部终端", action: onShowAllTerminals)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.accentText)
            }

            VStack(spacing: 0) {
                let topSessions = Array(sessions.prefix(4))
                let topRecords = Array(recoverableRecords.prefix(3))

                ForEach(topSessions) { sess in
                    TerminalActiveSessionRow(session: sess) { onSelectSession(sess.id) }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                    if sess.id != topSessions.last?.id || !topRecords.isEmpty {
                        Divider().overlay(MobilePalette.line).padding(.leading, 32)
                    }
                }

                ForEach(topRecords) { rec in
                    CockpitRecoverablePTYRow(record: rec) { onReattachRecord(rec) }
                        .padding(.horizontal, 14)
                    if rec.id != topRecords.last?.id {
                        Divider().overlay(MobilePalette.line).padding(.leading, 32)
                    }
                }

                if topSessions.isEmpty && topRecords.isEmpty {
                    ForEach(quickLaunchHosts) { host in
                        Button { onOpenHost(host.hostID) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(MobilePalette.accentText)
                                Text(host.name)
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Spacer()
                                Text("打开终端")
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

                if topSessions.isEmpty && topRecords.isEmpty && quickLaunchHosts.isEmpty {
                    Button(action: onNewSession) {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(MobilePalette.accentText)
                            Text("新建终端会话")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: MobileMetrics.minTapSize)
                    }
                    .buttonStyle(.plain)
                }
            }
            .serverCard()
        }
    }
}
