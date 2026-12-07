import Foundation
import SSHMonCore
import SSHMonShared
import SwiftUI

extension ServerEditorSheet {
    /// Trims leading/trailing whitespace and maps empty strings to `nil` (`Auto`).
    static func normalizedSpriteID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func makeInitialDraft(for model: AppModel) -> ServerDefinition {
        if var existing = model.selectedServer {
            existing.spriteID = normalizedSpriteID(existing.spriteID)
            return existing
        }

        var fresh = ServerDefinition(authentication: .password, usesSSHConfig: false)
        if let peerID = model.pendingPeerNodeIDForNewServer {
            fresh.peerNodeID = peerID
            fresh.isPeerSelfHost = false
        }
        if let firstIdentity = model.identities.first {
            fresh.identityID = firstIdentity.id
            fresh.authentication = firstIdentity.authentication
            fresh.privateKeyPath = firstIdentity.privateKeyPath
            fresh.privateKeyBookmarkBase64 = firstIdentity.privateKeyBookmarkBase64
            let defaultUser = firstIdentity.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !defaultUser.isEmpty { fresh.username = defaultUser }
        }
        return fresh
    }

    /// Normalizes editable text fields and `spriteID`, and resolves linked identity properties before dirty-checking or saving.
    @MainActor
    static func prepareDraft(_ draft: ServerDefinition, for model: AppModel) -> ServerDefinition {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.usesPeerHostSSH && value.host.isEmpty {
            value.host = ServerDefinition.hostSSHPlaceholderHost
        }
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.privateKeyPath = value.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        value.spriteID = normalizedSpriteID(value.spriteID)
        if let linked = model.identity(for: value.identityID) {
            value.authentication = linked.authentication
            value.privateKeyPath = linked.privateKeyPath
            value.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64
            if value.username.isEmpty {
                value.username = linked.username.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return value
    }
}

/// Compact collapsible host character picker showing the live resolved `PixelSpriteView` preview and `PixelSpritePickerView`.
struct ServerInspectorSpriteSection: View {
    @Binding var draft: ServerDefinition
    @Binding var isExpanded: Bool
    var registry: PixelSpriteRegistry = .shared

    @State private var headerHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isChinese: Bool {
        L10n.resolvedLanguageCode.lowercased().hasPrefix("zh")
    }

    private var normalizedSelection: String? {
        ServerEditorSheet.normalizedSpriteID(draft.spriteID)
    }

    private var nameHint: String {
        "\(draft.name) \(draft.host)"
    }

    private var resolvedSprite: PixelSpriteDefinition {
        registry.resolveSprite(
            id: normalizedSelection,
            isLocal: false,
            isPeerDirect: draft.isPeerDirect,
            isJump: draft.jumpChannelID != nil,
            nameHint: nameHint
        )
    }

    var body: some View {
        let title = isChinese ? "节点角色" : "Node Character"
        let spriteName = resolvedSprite.displayName.localized()
        let summaryText = normalizedSelection == nil ? "Auto · \(spriteName)" : spriteName
        let toggleHint = isExpanded
            ? (isChinese ? "收起像素角色选择器" : "Collapse character picker")
            : (isChinese ? "展开选择像素角色" : "Expand to choose a pixel character")

        VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 12)
                        .accessibilityHidden(true)

                    PixelSpriteView(
                        server: draft,
                        pose: headerHovered ? .working : .idle,
                        size: 22,
                        isDecorative: true,
                        registry: registry
                    )
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(SettingsPalette.subtleFill)
                    )

                    Text(verbatim: title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)

                    Spacer(minLength: 6)

                    if normalizedSelection == nil {
                        Text(verbatim: summaryText)
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                    } else {
                        SettingsTagPill(text: spriteName, tint: MonitorColor.mint)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 42)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .background(
                headerHovered ? SettingsPalette.hover : SettingsPalette.card,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .onHover { headerHovered = $0 }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: summaryText))
            .accessibilityHint(Text(verbatim: toggleHint))

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    PixelSpritePickerView(
                        selection: $draft.spriteID,
                        isLocal: false,
                        isPeerDirect: draft.isPeerDirect,
                        isJump: draft.jumpChannelID != nil,
                        nameHint: nameHint,
                        registry: registry
                    )

                    Text(verbatim: isChinese
                         ? "悬停预览工作动画；更换角色不会中断当前 SSH / SFTP 会话。"
                         : "Hover to preview working animation; changing characters keeps live SSH / SFTP sessions connected.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(
                    SettingsPalette.card,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}
