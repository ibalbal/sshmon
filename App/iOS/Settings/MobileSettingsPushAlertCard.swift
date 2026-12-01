import SwiftUI
import UserNotifications
import SSHMonShared

struct MobileSettingsPushAlertCard: View {
    @Environment(AlertStore.self) private var alertStore
    private var push: PushNotificationCoordinator { .shared }

    let onTap: () -> Void

    private var pushSubtitle: String {
        let cpu = Int(alertStore.alertRules.cpuThreshold.rounded())
        return "\(pushStatusLabel) · ≥\(cpu)%"
    }

    private var pushStatusLabel: String {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? "已开启" : "已授权"
        case .denied: return "已关闭"
        default: return "待开启"
        }
    }

    var body: some View {
        Button {
            onTap()
        } label: {
            HStack(spacing: 12) {
                MobileSettingsMonochromeWell(systemName: "bell.badge")

                VStack(alignment: .leading, spacing: 3) {
                    Text("推送告警")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)

                    Text(pushSubtitle)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                Spacer(minLength: 8)

                Text("APNs")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }
}
