import SwiftUI
import SSHMonCore

struct SSHIdentitiesIndexRail: View {
    let identities: [SSHIdentityProfile]
    @Binding var selectedID: UUID?
    @Binding var filter: SSHIdentitiesView.IdentityFilter
    @Binding var searchQuery: String
    let extractableCount: Int
    let busy: Bool
    let usageCount: (UUID) -> Int
    let onCreate: () -> Void
    let onImport: () -> Void
    let onExtract: () -> Void
    let onResetFilter: () -> Void
    let onEdit: (SSHIdentityProfile) -> Void
    let onCopyPublicKey: (String, UUID) -> Void
    let onRequestClearSecrets: (SSHIdentityProfile) -> Void
    let onRequestDelete: (SSHIdentityProfile) -> Void

    @State private var hoveredRowID: UUID?
    @State private var hoveredFilter: SSHIdentitiesView.IdentityFilter?
    @State private var extractHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            railHeader

            if extractableCount > 0 {
                extractionStrip
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }

            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(height: 1)

            if identities.isEmpty {
                emptyFilterHint
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(identities) { item in
                            identityRow(item)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(width: 224)
        .frame(maxHeight: .infinity)
        .background(SettingsPalette.inspector)
    }

    private var railHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("身份凭证")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                SSHIdentityRailIconButton(
                    symbol: "square.and.arrow.down",
                    help: "导入本地密钥…",
                    disabled: busy,
                    action: onImport
                )
                SSHIdentityRailIconButton(
                    symbol: "plus",
                    help: "新建身份凭证",
                    disabled: busy,
                    action: onCreate
                )
            }

            SettingsSearchInput(text: $searchQuery, placeholder: "搜索凭证或账号")
                .padding(.top, 10)

            HStack(spacing: 2) {
                ForEach(SSHIdentitiesView.IdentityFilter.allCases, id: \.self) { tab in
                    filterChip(tab)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private func filterChip(_ tab: SSHIdentitiesView.IdentityFilter) -> some View {
        let active = filter == tab
        let hovered = hoveredFilter == tab
        return Button {
            filter = tab
        } label: {
            Text(verbatim: tab.title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? MonitorColor.text : (hovered ? MonitorColor.secondary : SettingsPalette.tertiaryText))
                .lineLimit(1)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(
                    active ? SettingsPalette.selectedRow : (hovered ? SettingsPalette.hover.opacity(0.75) : .clear),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hoveredFilter = $0 ? tab : (hoveredFilter == tab ? nil : hoveredFilter) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
    }

    private var extractionStrip: some View {
        Button(action: onExtract) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
                Text("发现 \(extractableCount) 组可归档")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("归档")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.blue)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
                MonitorColor.blue.opacity(extractHovered ? 0.14 : 0.09),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .onHover { extractHovered = !busy && $0 }
    }

    private var emptyFilterHint: some View {
        VStack(spacing: 8) {
            Text("无匹配凭证")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            Button("重置筛选", action: onResetFilter)
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.blue)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 16)
        .padding(.top, 36)
    }

    private func identityRow(_ item: SSHIdentityProfile) -> some View {
        let isSelected = selectedID == item.id
        let isHovered = hoveredRowID == item.id
        let totalRefs = usageCount(item.id)

        return Button {
            selectedID = item.id
        } label: {
            HStack(spacing: 9) {
                Image(systemName: rowSymbol(for: item.authentication))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(rowSymbolTint(for: item.authentication, selected: isSelected))
                    .frame(width: 16)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: cleanLabel(item.displayName))
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if item.username.isEmpty {
                        Text("未预设默认账号")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                    } else {
                        Text(verbatim: "@\(item.username)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if totalRefs > 0 {
                    Text(verbatim: "\(totalRefs)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .background(
                isSelected ? SettingsPalette.selectedRow : (isHovered ? SettingsPalette.hover : .clear),
                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveredRowID = $0 ? item.id : (hoveredRowID == item.id ? nil : hoveredRowID) }
        .contextMenu { rowContextMenu(for: item) }
    }

    @ViewBuilder
    private func rowContextMenu(for item: SSHIdentityProfile) -> some View {
        Button { onEdit(item) } label: { Label("编辑身份凭证…", systemImage: "pencil") }
        if let pub = item.publicKey, !pub.isEmpty {
            Button { onCopyPublicKey(pub, item.id) } label: { Label("复制公钥 (.pub)", systemImage: "doc.on.doc") }
        }
        if item.hasSavedPassword || item.hasSavedPassphrase {
            Divider()
            Button(role: .destructive) { onRequestClearSecrets(item) } label: {
                Label("清除已存密码/口令…", systemImage: "eraser")
            }
            .disabled(busy)
        }
        Divider()
        Button(role: .destructive) { onRequestDelete(item) } label: {
            Label("删除此身份凭证…", systemImage: "trash")
        }
        .disabled(busy)
    }

    private func rowSymbol(for auth: AuthenticationMethod) -> String {
        switch auth {
        case .privateKey: return "key.fill"
        case .password: return "lock.shield"
        case .agent: return "terminal"
        }
    }

    private func rowSymbolTint(for auth: AuthenticationMethod, selected: Bool) -> Color {
        guard selected else { return SettingsPalette.tertiaryText }
        switch auth {
        case .privateKey: return MonitorColor.mint
        case .password: return MonitorColor.blue
        case .agent: return MonitorColor.secondary
        }
    }
}

private struct SSHIdentityRailIconButton: View {
    let symbol: String
    let help: LocalizedStringKey
    let disabled: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hovered && !disabled ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 26, height: 26)
                .background(
                    hovered && !disabled ? SettingsPalette.hover : .clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .onHover { hovered = $0 }
    }
}
