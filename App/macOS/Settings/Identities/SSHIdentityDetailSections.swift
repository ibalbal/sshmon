import SwiftUI
import SSHMonCore

struct SSHIdentityPublicKeySection: View {
    let publicKey: String
    let onExport: () -> Void

    @State private var exportHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("公钥 (.pub)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer(minLength: 8)
                Button(action: onExport) {
                    Text("导出")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(exportHovered ? MonitorColor.text : MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .onHover { exportHovered = $0 }
            }

            Text(verbatim: publicKey)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(SettingsPalette.divider, lineWidth: 0.5)
                }
        }
    }
}

struct SSHIdentityBoundAssetsSection: View {
    let boundServers: [ServerDefinition]
    let boundJumps: [SSHJumpChannel]
    let isServerMonitoring: (UUID) -> Bool
    let onSelectServer: (UUID) -> Void
    let onSelectJumpChannel: (UUID) -> Void

    @State private var hoveredAssetKey: String?

    private var totalRefs: Int { boundServers.count + boundJumps.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("关联资产")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Text(verbatim: "\(totalRefs)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }

            if totalRefs == 0 {
                Text("尚未关联任何服务器或跳板通道，可在新建服务器或跳板时选用。")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 2) {
                    ForEach(boundServers) { server in
                        assetRow(
                            key: "s:\(server.id.uuidString)",
                            statusDot: isServerMonitoring(server.id) ? MonitorColor.mint : SettingsPalette.tertiaryText.opacity(0.45),
                            symbol: "server.rack",
                            name: cleanLabel(server.displayName),
                            endpoint: "\(server.host):\(server.port)"
                        ) { onSelectServer(server.id) }
                    }
                    ForEach(boundJumps) { jump in
                        assetRow(
                            key: "j:\(jump.id.uuidString)",
                            statusDot: nil,
                            symbol: "point.3.connected.trianglepath.dotted",
                            name: cleanLabel(jump.displayName),
                            endpoint: "\(jump.host):\(jump.port)"
                        ) { onSelectJumpChannel(jump.id) }
                    }
                }
                .padding(.horizontal, -8)
            }
        }
    }

    private func assetRow(
        key: String,
        statusDot: Color?,
        symbol: String,
        name: String,
        endpoint: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredAssetKey == key
        return Button(action: action) {
            HStack(spacing: 8) {
                if let statusDot {
                    Circle().fill(statusDot).frame(width: 6.5, height: 6.5)
                }
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(width: 14)
                Text(verbatim: name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: endpoint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(hovered ? MonitorColor.secondary : SettingsPalette.tertiaryText.opacity(0.65))
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(
                hovered ? SettingsPalette.hover : .clear,
                in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveredAssetKey = $0 ? key : (hoveredAssetKey == key ? nil : hoveredAssetKey) }
    }
}
