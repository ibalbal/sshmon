import SwiftUI

public struct MobileBentoHeader: View {
    public let icon: String
    public let title: String
    public var trailing: String?

    public init(icon: String, title: String, trailing: String? = nil) {
        self.icon = icon
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(MobileType.micro)
            Text(title)
                .font(MobileType.captionStrong)
                .tracking(0.4)
            if let trailing {
                Spacer(minLength: 4)
                Text(trailing)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .foregroundStyle(MobilePalette.secondary)
    }
}
