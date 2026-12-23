import AppKit
import SSHMonCore
import SwiftUI

/// A native sidebar row: one title line and one secondary line. Click, double-click
/// and Return open the session; everything else lives in the context menu and the
/// hover "…" button, both built from the Directory's commands.
struct WorkbenchSessionLine: View {
    let content: WorkbenchSessionRowContent
    let selected: Bool
    let busy: Bool
    let commands: [MacSessionCommand]
    let close: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isFocused) private var keyboardFocused
    @State private var hovering = false

    /// Opening a row: reattach when possible, else show its tab, else its last screen.
    var primary: MacSessionCommand? {
        commands.first { [.attach, .focus, .viewHistory].contains($0.action) }
    }

    private var retry: MacSessionCommand? { commands.first { $0.action == .retryRemoval } }
    private var large: Bool { textSize.isAccessibilitySize }

    func activate() { primary?.perform() }

    var body: some View {
        HStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                WorkbenchSessionStatusMark(status: content.status, large: large)
                text
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.vertical, 4)
        .padding(.leading, 6)
        .padding(.trailing, 2)
        .frame(minHeight: 28)
        .background(background)
        .contentShape(Rectangle())
        // Both clicks of a double-click arrive here; the second must not repeat the action.
        .onTapGesture { if (NSApp.currentEvent?.clickCount ?? 1) <= 1 { activate() } }
        .onHover { hovering = $0 }
        .help(helpText)
        .contextMenu { WorkbenchSessionActions(commands: commands, close: close) }
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: content.title)
                .font(large ? .title3 : .body)
                .lineLimit(large ? 2 : 1)
                .truncationMode(.tail)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(verbatim: content.subtitle(now: context.date))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(large ? .body : .subheadline)
            .foregroundStyle(.secondary)
            if !content.notes.isEmpty {
                Text(verbatim: content.notes.joined(separator: " · "))
                    .font(large ? .body : .subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let problem = content.problem {
                Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.circle") }
                    .font(large ? .body : .subheadline)
                    .foregroundStyle(MonitorColor.coral)
                    .lineLimit(3)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: content.title))
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityHint(primary.map { Text(LocalizedStringKey($0.title)) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(primary == nil ? (selected ? .isSelected : []) : (selected ? [.isButton, .isSelected] : .isButton))
        .accessibilityAction { activate() }
        .accessibilityActions {
            ForEach(commands.filter { $0 !== primary }, id: \.action) { command in
                Button(LocalizedStringKey(command.title), action: command.perform)
            }
            if let close { Button("关闭标签页", action: close) }
        }
    }

    @ViewBuilder private var trailing: some View {
        if busy {
            ProgressView().controlSize(.small).frame(width: 28, height: 28)
                .accessibilityLabel("正在处理")
        } else {
            HStack(spacing: 0) {
                if let retry {
                    Button("重试", action: retry.perform).controlSize(.small)
                        .accessibilityLabel("重试删除 \(content.title)")
                }
                if !commands.isEmpty || close != nil {
                    Menu { WorkbenchSessionActions(commands: commands, close: close) } label: {
                        WorkbenchMenuSymbol(systemName: "ellipsis", label: "更多操作", pointSize: large ? 15 : 12)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 28)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .opacity(hovering || selected || keyboardFocused ? 1 : 0)
                    .allowsHitTesting(hovering || selected || keyboardFocused)
                    .help("更多操作")
                }
            }
        }
    }

    private var background: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(selected ? AirTTYPalette.Surface.selectedSidebar : (hovering ? AirTTYPalette.Surface.hover : Color.clear))
            .overlay {
                if keyboardFocused || contrast == .increased {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(keyboardFocused ? Color.accentColor : .primary, lineWidth: keyboardFocused ? 2 : 1)
                        .opacity(keyboardFocused || selected ? 1 : 0.4)
                }
            }
    }

    private var accessibilityValue: String {
        ([content.subtitle(now: .now)] + content.notes + [content.problem].compactMap { $0 }).joined(separator: "，")
    }

    private var helpText: String {
        ([content.title, content.subtitle(now: .now)] + content.notes).joined(separator: "\n")
    }
}

/// One status glyph per state. Text always says the same thing, so color is never the only carrier.
struct WorkbenchSessionStatusMark: View {
    let status: WorkbenchSessionRowContent.Status
    let large: Bool

    private var glyph: (symbol: String, tint: Color) {
        switch status {
        case .running, .background: ("circle.fill", MonitorColor.mint)
        case .disconnected: ("circle.dashed", MonitorColor.copper)
        case .offline: ("wifi.slash", MonitorColor.secondary)
        case .ended: ("circle", AirTTYPalette.Ink.tertiary)
        case .removalFailed: ("exclamationmark.triangle.fill", MonitorColor.copper)
        }
    }

    var body: some View {
        let dot = glyph.symbol.hasPrefix("circle")
        Image(systemName: glyph.symbol)
            .font(.system(size: dot ? (large ? 9 : 7) : (large ? 13 : 10), weight: .semibold))
            .foregroundStyle(glyph.tint)
            .frame(width: large ? 16 : 12)
            .accessibilityHidden(true)
    }
}

/// The row's context menu and "…" menu share one list, straight from the Directory commands.
struct WorkbenchSessionActions: View {
    let commands: [MacSessionCommand]
    let close: (() -> Void)?

    var body: some View {
        MacSessionMenu(commands: commands)
        if let close {
            Divider()
            Button("关闭标签页", action: close)
        }
    }
}
