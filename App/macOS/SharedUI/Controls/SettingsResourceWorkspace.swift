import SwiftUI

struct SettingsResourceHeader<Actions: View>: View {
    let title: LocalizedStringKey
    let count: Int
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 23, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(count, format: .number)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(SettingsPalette.subtleFill, in: Capsule())
            Spacer(minLength: 8)
            actions
        }
        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }
}

struct SettingsResourceBrowser<Index: View, Detail: View>: View {
    @Binding var showingDetail: Bool
    let hasSelection: Bool
    @ViewBuilder var index: Index
    @ViewBuilder var detail: Detail

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 640 {
                HStack(spacing: 0) {
                    index.frame(width: 216)
                    Divider()
                    detail
                }
            } else if showingDetail && hasSelection {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        showingDetail = false
                    } label: {
                        Label("返回列表", systemImage: "chevron.backward")
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .keyboardShortcut("[", modifiers: .command)
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.vertical, 8)
                    Divider()
                    detail
                }
            } else {
                index
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }
}

struct SettingsResourceAddButton: View {
    let title: LocalizedStringKey
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Label(title, systemImage: "plus") }
            .buttonStyle(SettingsPrimaryButtonStyle())
            .keyboardShortcut("n", modifiers: .command)
            .disabled(busy)
            .fixedSize()
    }
}

struct SettingsResourceNoticeBar: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.mint)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("关闭提示"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(MonitorColor.mint.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}
