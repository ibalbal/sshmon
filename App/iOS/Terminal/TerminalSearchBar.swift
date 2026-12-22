import SSHMonCore
import SwiftTerm
import SwiftUI

/// Pure formatter turning `TerminalSearchSummary` (§13.3) into accessible status text.
enum TerminalSearchBarStatusFormatter {
    static func label(for summary: TerminalSearchSummary, queryEmpty: Bool) -> String {
        if queryEmpty { return "" }
        switch summary.status {
        case .ready:
            guard summary.matchCount > 0 else { return "无匹配" }
            let current = (summary.currentIndex ?? 0) + 1
            let total = formattedCount(summary.matchCount, truncated: summary.truncated)
            return "\(current) / \(total)"
        case .noMatches:
            return "无匹配"
        case .invalidRegex:
            return "正则无效"
        case .stale:
            return "结果已过期"
        case .cleared, .superseded:
            return ""
        }
    }

    static func formattedCount(_ count: Int, truncated: Bool) -> String {
        let formatted = count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
        return truncated ? "\(formatted)+" : formatted
    }
}

/// Inline iOS scrollback search bar (`⌘F`) backed directly by `TerminalSessionCore`'s
/// asynchronous `TerminalSearchSummary` (holds zero local search `generation`).
/// Every interactive control enforces >= 44×44 pt touch targets (`accessibility.md › Mobility`).
struct TerminalSearchBar: View {
    @Binding var query: String
    @Binding var caseSensitive: Bool
    @Binding var useRegex: Bool
    let summary: TerminalSearchSummary
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var searchFieldFocused: Bool

    private var statusText: String {
        TerminalSearchBarStatusFormatter.label(for: summary, queryEmpty: query.isEmpty)
    }

    private var canNavigateMatches: Bool {
        summary.status == .ready && summary.matchCount > 0
    }

    private var isErrorStatus: Bool {
        summary.status == .invalidRegex || summary.status == .noMatches || summary.status == .stale
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    inputField
                    HStack(spacing: 6) {
                        optionAndNavigationControls
                        Spacer(minLength: 4)
                        doneButton
                    }
                }
            } else {
                HStack(spacing: 6) {
                    inputField
                    optionAndNavigationControls
                    doneButton
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
        .onAppear {
            searchFieldFocused = true
        }
    }

    private var inputField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.secondary)
                .accessibilityHidden(true)

            TextField("搜索历史输出…", text: $query)
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFieldFocused)
                .onSubmit {
                    if canNavigateMatches { onNext() }
                }

            if !statusText.isEmpty {
                HStack(spacing: 3) {
                    if summary.status == .invalidRegex {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(MobileType.micro)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: statusText)
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                }
                .foregroundStyle(isErrorStatus ? MobilePalette.coral : MobilePalette.text)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(MobilePalette.surface, in: Capsule())
                .fixedSize()
                .accessibilityLabel(Text(verbatim: statusText))
            }

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.muted)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索词")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, query.isEmpty ? 10 : 2)
        .frame(minHeight: MobileMetrics.minTapSize)
        .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var optionAndNavigationControls: some View {
        HStack(spacing: 4) {
            toggleChip(title: "Aa", isOn: $caseSensitive, a11yLabel: "区分大小写")
            toggleChip(title: ".*", isOn: $useRegex, a11yLabel: "正则表达式")

            HStack(spacing: 0) {
                Button(action: onPrevious) {
                    Image(systemName: "chevron.up")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(canNavigateMatches ? MobilePalette.text : MobilePalette.muted)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canNavigateMatches)
                .accessibilityLabel("上一处匹配")

                Button(action: onNext) {
                    Image(systemName: "chevron.down")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(canNavigateMatches ? MobilePalette.text : MobilePalette.muted)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canNavigateMatches)
                .accessibilityLabel("下一处匹配")
            }
            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func toggleChip(title: String, isOn: Binding<Bool>, a11yLabel: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(verbatim: title)
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(isOn.wrappedValue ? MobilePalette.ctaForeground : MobilePalette.secondary)
                .frame(width: 34, height: 34)
                .background(
                    isOn.wrappedValue ? MobilePalette.ctaFill : MobilePalette.wellBackground,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a11yLabel)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private var doneButton: some View {
        Button(action: onClose) {
            Text("完成")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .padding(.horizontal, 6)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
