import SwiftUI

struct SettingsField<Content: View>: View {
    private let titleText: Text
    private let hintText: Text?
    @ViewBuilder var content: Content

    init(title: LocalizedStringKey, hint: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = Text(title)
        self.hintText = hint.map { Text($0) }
        self.content = content()
    }

    @_disfavoredOverload
    init(title: String, hint: String? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = Text(LocalizedStringKey(title))
        self.hintText = (hint?.isEmpty == false) ? hint.map { Text(LocalizedStringKey($0)) } : nil
        self.content = content()
    }

    init(verbatim title: String, hint: String? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = Text(verbatim: title)
        self.hintText = (hint?.isEmpty == false) ? hint.map { Text(verbatim: $0) } : nil
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                titleText
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                if let hintText {
                    hintText
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
