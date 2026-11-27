import SwiftUI

struct SettingsSliderRow: View {
    private let titleText: Text
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let displayValue: String

    init(
        title: LocalizedStringKey,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        displayValue: String
    ) {
        self.titleText = Text(title)
        self._value = value
        self.range = range
        self.step = step
        self.displayValue = displayValue
    }

    @_disfavoredOverload
    init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        displayValue: String
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self._value = value
        self.range = range
        self.step = step
        self.displayValue = displayValue
    }

    init(
        verbatim title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        displayValue: String
    ) {
        self.titleText = Text(verbatim: title)
        self._value = value
        self.range = range
        self.step = step
        self.displayValue = displayValue
    }

    private var smoothSteppedValue: Binding<Double> {
        Binding(
            get: { value },
            set: { raw in
                let snapped = step > 0 ? (raw / step).rounded() * step : raw
                value = min(range.upperBound, max(range.lowerBound, snapped))
            }
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            titleText
                .font(.system(size: 12.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 84, alignment: .leading)
            Slider(value: smoothSteppedValue, in: range)
                .labelsHidden()
                .accessibilityLabel(titleText)
            Text(verbatim: displayValue)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .contentTransition(.identity)
                .foregroundStyle(MonitorColor.text)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .frame(minWidth: 58, alignment: .trailing)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .fixedSize()
        }
        .frame(minHeight: 32)
    }
}
