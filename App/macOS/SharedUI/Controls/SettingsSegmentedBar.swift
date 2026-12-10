import SwiftUI

/// Precision recessed segmented bar with elevated thumb pill, keyboard focus, and Reduce Motion support.
struct SettingsSegmentedBar<Value: Hashable>: View {
    private struct SegmentItem: View {
        let labelText: Text
        let isSelected: Bool
        let reduceMotion: Bool
        let action: () -> Void
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        @FocusState private var focused: Bool

        var body: some View {
            Button(action: action) {
                labelText
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? MonitorColor.text : (hovered ? MonitorColor.text.opacity(0.88) : MonitorColor.secondary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(SettingsPalette.segmentThumb)
                                .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                                }
                        } else if hovered && enabled {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(SettingsPalette.hover)
                        }
                    }
                    .overlay {
                        if focused {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(MonitorColor.mint, lineWidth: 1.5)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .focused($focused)
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private let items: [(labelText: Text, value: Value)]
    private let disabledOptions: Set<Value>
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.settingsCreationLayout) private var layout

    init(
        options: [(label: LocalizedStringKey, value: Value)],
        selection: Binding<Value>,
        disabledOptions: Set<Value> = []
    ) {
        self.items = options.map { (labelText: Text($0.label), value: $0.value) }
        self._selection = selection
        self.disabledOptions = disabledOptions
    }

    @_disfavoredOverload
    init(options: [(label: String, value: Value)], selection: Binding<Value>) {
        self.items = options.map { (labelText: Text(LocalizedStringKey($0.label)), value: $0.value) }
        self._selection = selection
        self.disabledOptions = []
    }

    init(verbatim options: [(label: String, value: Value)], selection: Binding<Value>) {
        self.items = options.map { (labelText: Text(verbatim: $0.label), value: $0.value) }
        self._selection = selection
        self.disabledOptions = []
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.value) { _, item in
                SegmentItem(
                    labelText: item.labelText,
                    isSelected: selection == item.value,
                    reduceMotion: reduceMotion
                ) {
                    if reduceMotion {
                        selection = item.value
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            selection = item.value
                        }
                    }
                }
                .disabled(disabledOptions.contains(item.value))
            }
        }
        .padding(2.5)
        .frame(height: layout.isForm ? 31 : SettingsMetrics.fieldHeight)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }
}
