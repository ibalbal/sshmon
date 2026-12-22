import SSHMonCore
import SwiftUI

struct TerminalSessionStateStatusLabel: View {
    let text: String
    let symbol: String
    var showsProgress: Bool = false
    var warning: Bool = false
    var subtleBackground: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            if showsProgress, !reduceMotion {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: symbol)
                    .imageScale(.small)
                    .foregroundStyle(warning ? TerminalSessionStatePalette.warningIcon(colorScheme) : TerminalSessionStatePalette.subtleText(colorScheme))
                    .accessibilityHidden(true)
            }
            Text(verbatim: text)
                .airttyConnectionPromptFont(.caption, weight: .medium)
                .monospacedDigit()
                .foregroundStyle(warning ? TerminalSessionStatePalette.subtleText(colorScheme) : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, subtleBackground ? 8 : 2)
        .padding(.vertical, subtleBackground ? 4 : 2)
        .background {
            if subtleBackground {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.primary.opacity(0.05))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct TerminalSessionStateCheckpointButton: View {
    enum DisplayMode: Sendable {
        case full
        case iconOnly
    }

    let status: TerminalSessionStateCheckpointKind
    var displayMode: DisplayMode = .full
    let tapAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale
    @State private var isHovering = false

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        Button(action: tapAction) {
            content
                .padding(.horizontal, displayMode == .iconOnly ? 0 : 8)
                .padding(.vertical, displayMode == .iconOnly ? 0 : 4)
                .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target)
                .background(
                    isHovering ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .overlay {
                    if contrast == .increased {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.primary.opacity(0.45), lineWidth: 1)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityTitle))
        .accessibilityHint(Text(verbatim: copy.text("打开存档详情", "Opens archive details")))
    }

    @ViewBuilder
    private var content: some View {
        switch displayMode {
        case .iconOnly:
            Image(systemName: iconName)
                .imageScale(.medium)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
        case .full:
            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .imageScale(.small)
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
                Text(verbatim: fullLabel)
                    .airttyConnectionPromptFont(.caption, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var iconName: String {
        switch status {
        case .pending, .saved: "archivebox"
        case .failedIO, .failedCapacity: "exclamationmark.triangle"
        case .policySensitive: "lock.shield"
        case .policyGuest: "shield"
        }
    }

    private var iconColor: Color {
        status.hasWarning
            ? TerminalSessionStatePalette.warningIcon(colorScheme)
            : TerminalSessionStatePalette.subtleText(colorScheme)
    }

    private var fullLabel: String {
        switch status {
        case .pending:
            copy.checkpointPending
        case let .saved(lastSavedTime, _):
            copy.savedAt(lastSavedTime)
        case let .failedIO(lastSavedTime):
            copy.notSavedWithTime(lastSavedTime)
        case let .failedCapacity(lastSavedTime, _):
            copy.notSavedWithTime(lastSavedTime)
        case .policySensitive:
            copy.policySensitive
        case .policyGuest:
            copy.policyGuest
        }
    }

    private var accessibilityTitle: String {
        switch status {
        case .pending:
            copy.checkpointPending
        case let .saved(time, _):
            copy.text("本地存档已保存，最近保存时间 \(time)", "Local archive saved at \(time)")
        case let .failedIO(time):
            copy.notSavedWithTime(time)
        case let .failedCapacity(time, _):
            "\(copy.notSavedWithTime(time))，\(copy.text("容量已达上限", "Storage limit reached"))"
        case .policySensitive:
            copy.text("敏感会话不存档，安全策略生效", "Not archived by sensitive session policy")
        case let .policyGuest(owner):
            copy.text("访客会话不存档，共享自 \(owner)", "Not archived by guest policy from \(owner)")
        }
    }
}

struct TerminalSessionStateActionButton: View {
    let title: String
    var symbol: String? = nil
    var prominent: Bool = false
    var enabled: Bool = true
    var accessibilityTitle: String? = nil
    let action: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if !prominent {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(.primary.opacity(contrast == .increased ? 0.55 : 0.24), lineWidth: 1)
                }
            }
            .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityTitle ?? title))
    }

    private var fill: Color {
        if prominent {
            return Color.airttyConnectionActionFill.opacity(isHovering ? 0.90 : 1.0)
        }
        return Color.primary.opacity(isHovering ? 0.14 : 0.08)
    }
}

struct TerminalSessionStateControlStrip: View {
    let control: TerminalSessionStateControlKind
    let requestAction: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        Group {
            switch control {
            case .controller:
                EmptyView()
            case let .observerReadOnly(device):
                adaptiveRow {
                    TerminalSessionStateStatusLabel(text: copy.observerReadOnly, symbol: "eye")
                        .accessibilityLabel(Text(verbatim: copy.text(
                            "旁观只读，控制方为 \(device)",
                            "Observing read-only, controlled by \(device)"
                        )))
                    TerminalSessionStateActionButton(title: copy.requestControl, symbol: "hand.raised", action: requestAction)
                }
            case .observerSharedWritable:
                adaptiveRow {
                    TerminalSessionStateStatusLabel(text: copy.observerShared, symbol: "eye")
                    TerminalSessionStateActionButton(title: copy.requestControl, symbol: "hand.raised", action: requestAction)
                }
            case .requestingControl:
                TerminalSessionStateStatusLabel(
                    text: copy.requestingControl,
                    symbol: "hourglass",
                    showsProgress: true
                )
            case .controlGranted:
                TerminalSessionStateStatusLabel(text: copy.controlGranted, symbol: "checkmark.circle")
            case let .controlDenied(reason):
                adaptiveRow {
                    TerminalSessionStateStatusLabel(
                        text: copy.controlDenied(reason),
                        symbol: "exclamationmark.circle",
                        warning: true
                    )
                    TerminalSessionStateActionButton(title: copy.requestControlAgain, symbol: "hand.raised", action: requestAction)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: control)
    }

    private func adaptiveRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content() }
            VStack(alignment: .leading, spacing: 6) { content() }
        }
    }
}
