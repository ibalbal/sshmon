import SSHMonCore
import SwiftUI

// MARK: - History Read-Only Bottom Action Bar (§13.9.2)

struct TerminalHistoryReadOnlyBar: View {
    let canReconnectAsNew: Bool
    let onToggleSearch: () -> Void
    let onCopySelection: () -> Void
    let onReconnectAsNew: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(canReconnectAsNew
                 ? "只读历史画面 · 支持滚动、搜索与复制；重新连接将开启新会话"
                 : "只读历史画面 · 节点当前离线，支持滚动、搜索与复制")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if dynamicTypeSize >= .accessibility3 {
                VStack(alignment: .leading, spacing: 8) {
                    searchButton(fullWidth: true)
                    copySelectionButton(fullWidth: true)
                    if canReconnectAsNew { reconnectButton(fullWidth: true) }
                }
            } else if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        searchButton(fullWidth: true)
                        copySelectionButton(fullWidth: true)
                    }
                    if canReconnectAsNew { reconnectButton(fullWidth: true) }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        searchButton(fullWidth: false).fixedSize(horizontal: true, vertical: false)
                        copySelectionButton(fullWidth: false).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        if canReconnectAsNew {
                            reconnectButton(fullWidth: false).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            searchButton(fullWidth: true)
                            copySelectionButton(fullWidth: true)
                        }
                        if canReconnectAsNew { reconnectButton(fullWidth: true) }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobilePalette.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
    }

    private func searchButton(fullWidth: Bool) -> some View {
        Button(action: onToggleSearch) {
            Label("搜索", systemImage: "magnifyingglass")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.elevated, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        contrast == .increased ? MobilePalette.strongLine : MobilePalette.line,
                        lineWidth: contrast == .increased ? 1.2 : 0.75
                    )
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }

    private func copySelectionButton(fullWidth: Bool) -> some View {
        Button(action: onCopySelection) {
            Label("复制选区", systemImage: "doc.on.doc")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.elevated, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        contrast == .increased ? MobilePalette.strongLine : MobilePalette.line,
                        lineWidth: contrast == .increased ? 1.2 : 0.75
                    )
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }

    private func reconnectButton(fullWidth: Bool) -> some View {
        Button(action: onReconnectAsNew) {
            Label("重新连接", systemImage: "arrow.clockwise")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.ctaForeground)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.ctaFill, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }
}

// MARK: - Checkpoint Detail & Replay Gap Sheets

struct TerminalCheckpointDetailSheet: View {
    let sessionTitle: String
    let status: TerminalCheckpointStatus
    let policy: TerminalCheckpointContext.Policy?
    let onSaveNow: () async -> Void
    let onDismiss: () -> Void

    @State private var isSaving = false

    private var archive: TerminalSessionArchivePresentation {
        TerminalSessionHeaderPresentation.makeArchive(status: status, policy: policy)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("存档状态") {
                    LabeledContent("会话", value: sessionTitle)
                    HStack(spacing: 8) {
                        Image(systemName: archive.symbol)
                            .foregroundStyle(archive.hasWarning ? MobilePalette.amber : MobilePalette.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: archive.fullLabel)
                            .font(MobileType.subheadlineStrong)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: explanationText)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let savedAt = status.lastSavedAt {
                        LabeledContent("最近成功保存", value: savedAt.formatted(date: .abbreviated, time: .shortened))
                            .monospacedDigit()
                    }
                }

                if archive.showsRetryAction {
                    Section {
                        Button {
                            guard !isSaving else { return }
                            isSaving = true
                            Task {
                                await onSaveNow()
                                isSaving = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if isSaving {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                                Text(archive.hasWarning ? "重试保存本地存档" : "立即保存本地存档")
                                    .font(MobileType.subheadlineStrong)
                            }
                            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        }
                        .disabled(isSaving)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("本地存档详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var explanationText: String {
        if let policy, case .doNotPersist(let reason) = policy {
            switch reason {
            case .sensitive:
                return "策略生效（非异常）：此会话标记为敏感会话，按隐私策略不会将终端画面写入本机磁盘。"
            case .guestOfShare:
                return "策略生效（非异常）：此会话为共享访客视角，访客侧不保留本地终端存档。"
            case .unverifiedAccount:
                return "未登录或账号身份未校验：仅登录后启用加密本地存档，不影响当前直连会话。"
            }
        }
        if status.eligibility == .enabled, let failure = status.failure {
            switch failure {
            case .capacityExceeded:
                return "本地存档容量已达上限，最新画面暂未写入。忘记不再需要的历史会话后可释放空间并重试；下次保存成功后提示自动清除。"
            case .encoding:
                return "本次存档序列化失败，当前终端仍正常运行。提示会持续保留，直到下次保存成功。"
            case .io:
                return "本地磁盘写入失败，当前终端仍正常运行。请检查设备可用空间后重试，下次保存成功后提示自动清除。"
            }
        }
        switch status.eligibility {
        case .pending:
            return "正在确认当前会话的归属与存档资格，确认后自动保存本地画面。"
        case .enabled:
            return "本地存档工作正常。应用重启后会静默恢复最近保存的画面，前台标签再自动续接原会话。"
        case .disabled:
            return "当前会话未启用本地存档。"
        }
    }
}

struct TerminalRestoreGapDetailSheet: View {
    let sessionTitle: String
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("部分历史输出未能恢复") {
                    LabeledContent("会话", value: sessionTitle)
                    Text("断线期间远端输出量超出了服务端重放窗口，中间一段输出无法补发。已恢复的本地存档画面和当前最新输出均已完整保留。")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("回放缺口说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

struct TerminalLocalhostPortBanner: View {
    let port: Int
    let onPreview: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .accessibilityHidden(true)
            Text("检测到本地服务 :\(port)")
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: onPreview) {
                Text("转发预览")
                    .font(MobileType.captionStrong)
                    .padding(.horizontal, 12)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .foregroundStyle(MobilePalette.ctaForeground)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭端口转发提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.line).frame(height: 0.5) }
    }
}

struct TerminalFontSizeHUD: View {
    let effectiveFontSize: CGFloat
    let temporaryFontSizeOffset: CGFloat

    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(Self.formattedFontSize(effectiveFontSize)) pt")
                .font(MobileType.tileMetric)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
            if abs(temporaryFontSizeOffset) >= 0.25 {
                let sign = temporaryFontSizeOffset > 0 ? "+" : "-"
                Text(verbatim: "临时缩放 \(sign)\(Self.formattedFontSize(abs(temporaryFontSizeOffset))) pt")
                    .font(MobileType.captionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(MobilePalette.surface.opacity(0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MobilePalette.strongLine, lineWidth: 0.75))
        .accessibilityElement(children: .combine)
    }

    private static func formattedFontSize(_ size: CGFloat) -> String {
        let rounded = (size * 2).rounded() / 2
        if abs(rounded.rounded() - rounded) < 0.05 { return String(Int(rounded.rounded())) }
        return String(format: "%.1f", rounded)
    }
}
