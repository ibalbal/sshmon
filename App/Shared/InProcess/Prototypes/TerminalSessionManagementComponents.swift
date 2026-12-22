import SSHMonCore
import SwiftUI

enum TerminalSessionManagementStyle {
    static var minTarget: CGFloat { AirTTYRouteBadgeMetrics.target }

    static var windowBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    static var surfaceBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    static var terminalCanvas: Color {
        Color(red: 0.07, green: 0.09, blue: 0.12)
    }

    static let actionFill = Color(red: 0.08, green: 0.31, blue: 0.64)

    static func actionForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.52, green: 0.78, blue: 1.00) : Color(red: 0.06, green: 0.28, blue: 0.58)
    }

    static func destructiveForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 1.00, green: 0.56, blue: 0.54) : Color(red: 0.72, green: 0.11, blue: 0.11)
    }

    static func liveForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.45, green: 0.89, blue: 0.62) : Color(red: 0.06, green: 0.45, blue: 0.22)
    }

    static func selectionFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? actionFill.opacity(0.28) : actionFill.opacity(0.11)
    }
}

struct TerminalSessionManagementListSurface<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.primary.opacity(contrast == .increased ? 0.34 : 0.12), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct TerminalSessionManagementToolbarPlusButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .airttyConnectionPromptFont(.body, weight: .medium)
                .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel("新建终端")
        #if os(macOS)
        .help("新建终端 (⌘T)")
        #endif
    }
}

struct TerminalSessionManagementTerminalPreview: View {
    let lines: [String]
    let statusTitle: String
    let activePrompt: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let activePrompt {
                HStack(spacing: 5) {
                    Text(verbatim: activePrompt)
                    Rectangle()
                        .fill(.white)
                        .frame(width: 7, height: 13)
                        .accessibilityHidden(true)
                }
                .padding(.top, 2)
            }
        }
        .airttyConnectionPromptFont(.callout, design: .monospaced)
        .foregroundStyle(Color(white: 0.93))
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TerminalSessionManagementStyle.terminalCanvas, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(statusTitle) 终端"))
    }
}

struct TerminalSessionManagementStatePlaceholder: View {
    enum Kind {
        case empty(title: String, detail: String)
        case loading(title: String)
        case offline(title: String, detail: String)
    }

    let kind: Kind
    var primaryLabel: String? = nil
    var primaryAction: (() -> Void)? = nil

    var body: some View {
        switch kind {
        case let .empty(title, detail):
            VStack(spacing: 10) {
                Image(systemName: "terminal")
                    .airttyConnectionPromptFont(.title2, weight: .medium)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.headline, weight: .semibold)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail)
                    .airttyConnectionPromptFont(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let primaryLabel, let primaryAction {
                    Button(action: primaryAction) {
                        Text(verbatim: primaryLabel)
                            .airttyConnectionPromptFont(.callout, weight: .semibold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TerminalSessionManagementStyle.actionFill)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)

        case let .loading(title):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.12), lineWidth: 1)
            }

        case let .offline(title, detail):
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    offlineContent(title: title, detail: detail)
                    Spacer(minLength: 8)
                    offlineRetryButton
                }
                VStack(alignment: .leading, spacing: 10) {
                    offlineContent(title: title, detail: detail)
                    offlineRetryButton
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.12), lineWidth: 1)
            }
        }
    }

    private func offlineContent(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.slash")
                .airttyConnectionPromptFont(.body, weight: .medium)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.callout, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail)
                    .airttyConnectionPromptFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var offlineRetryButton: some View {
        if let primaryLabel, let primaryAction {
            Button(action: primaryAction) {
                Text(verbatim: primaryLabel)
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .padding(.horizontal, 10)
                    .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)
        }
    }
}
