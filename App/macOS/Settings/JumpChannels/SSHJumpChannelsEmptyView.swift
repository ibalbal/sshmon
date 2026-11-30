import SwiftUI

/// Full-canvas editorial empty state for「跳板通道」— zero outer card box,
/// soft circular emblem, sleek unboxed 3-node vector schematic, and single primary CTA.
struct SSHJumpChannelsEmptyView: View {
    let busy: Bool
    let onCreateChannel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Circle()
                .fill(MonitorColor.mint.opacity(0.12))
                .frame(width: 44, height: 44)
                .overlay {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(MonitorColor.mint)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                Text("经跳板安全直达内网集群")
                    .font(.system(size: 19, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(MonitorColor.text)

                Text("配置企业堡垒机或公网跳板，统一复用「身份凭证」并实时探测分阶段延迟，安全转发多台内网主机。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            unboxedVectorSchematic
                .padding(.vertical, 6)

            HStack(spacing: 12) {
                Button(action: onCreateChannel) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("创建第一条跳板通道")
                    }
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .fixedSize()
                .disabled(busy)

                Text("支持粘贴 user@host:port 自动解析")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }

    private var unboxedVectorSchematic: some View {
        VStack(spacing: 7) {
            HStack(spacing: 0) {
                schematicMedallion(
                    symbol: "laptopcomputer",
                    fill: MonitorColor.blue.opacity(0.11),
                    tint: MonitorColor.blue
                )
                .padding(.leading, 18)

                SSHJumpVectorConnector(
                    caption: "SSH",
                    captionColor: MonitorColor.mint,
                    lineColor: MonitorColor.mint.opacity(0.75),
                    monospacedCaption: true,
                    dashed: false,
                    failed: false
                )
                .padding(.horizontal, 8)

                schematicMedallion(
                    symbol: "shield.lefthalf.filled",
                    fill: MonitorColor.mint.opacity(0.12),
                    tint: MonitorColor.mint
                )

                SSHJumpVectorConnector(
                    caption: AppLanguageStore.shared.tr("转发"),
                    captionColor: SettingsPalette.tertiaryText,
                    lineColor: SettingsPalette.tertiaryText.opacity(0.5),
                    monospacedCaption: false,
                    dashed: true,
                    failed: false
                )
                .padding(.horizontal, 8)

                schematicMedallion(
                    symbol: "server.rack",
                    fill: SettingsPalette.subtleFill,
                    tint: MonitorColor.secondary
                )
                .padding(.trailing, 18)
            }

            HStack(alignment: .top, spacing: 0) {
                Text("本机 Mac")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 66)

                Spacer(minLength: 4)

                Text("堡垒机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .frame(width: 66)

                Spacer(minLength: 4)

                Text("内网主机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 66)
            }
            .multilineTextAlignment(.center)
        }
    }

    private func schematicMedallion(symbol: String, fill: Color, tint: Color) -> some View {
        Circle()
            .fill(fill)
            .frame(width: 30, height: 30)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
            }
            .padding(.top, 6)
            .frame(height: 36, alignment: .bottom)
    }
}
