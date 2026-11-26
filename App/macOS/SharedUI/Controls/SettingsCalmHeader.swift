import SwiftUI

struct SettingsCalmHeader<Subtitle: View, Actions: View>: View {
    let title: String
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var actions: Actions

    init(
        title: String,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle()
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                subtitle
            }
            Spacer(minLength: 10)
            actions
        }
        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
        .padding(.top, 24)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
