import SwiftUI
import SSHMonCore

/// Calm empty-node landing stage centered around a crisp `48×48pt` (`3×` integer pixel scale)
/// colorful `PixelSpriteView`, ONE `.borderedProminent` primary CTA, and a single quiet inline
/// row of secondary quick preset triggers.
struct WorkbenchNodeLandingView: View {
    let node: WorkbenchNodeItem
    let localSession: WorkbenchSessionItem?
    let isDemo: Bool
    let launchNotice: String?
    let onPrimaryConnect: () -> Void
    let onLaunchPreset: (WorkbenchCommandPreset) -> Void
    let onOpenQuickLauncher: () -> Void

    @Environment(\.controlActiveState) private var controlActiveState

    private static let inlinePresets: [WorkbenchCommandPreset] = [
        .loginShell, .claudeCode, .codexCLI, .geminiCLI
    ]

    private var primaryCTATitle: String {
        if node.isLocal { return "打开本地终端" }
        if isDemo { return "预览终端" }
        if node.isPeerDirect { return "打开直连终端" }
        return "连接 SSH"
    }

    var body: some View {
        VStack(spacing: 18) {
            PixelSpriteView(
                rawSpriteID: node.spriteID,
                pose: node.aggregatedSpritePose,
                size: 48,
                isLocal: node.isLocal,
                isPeerDirect: node.isPeerDirect,
                isJump: node.isJump,
                nameHint: node.nameHint,
                isDecorative: false
            )

            VStack(spacing: 5) {
                Text(verbatim: node.name)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(verbatim: node.landingSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let localSession {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(localSession.isConnected ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                            .frame(width: 6, height: 6)
                        Text(verbatim: localSession.title)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                        Spacer(minLength: 8)
                        Text(verbatim: localSession.directory)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Text(verbatim: localSession.statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 400)
                .modifier(WorkbenchSolidCard(cornerRadius: 10))
            }

            Button(action: onPrimaryConnect) {
                Text(primaryCTATitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.regular)
            .help("\(primaryCTATitle) (⌘T)")

            HStack(spacing: 4) {
                ForEach(Array(Self.inlinePresets.enumerated()), id: \.element.id) { index, preset in
                    if index > 0 {
                        Text(verbatim: "·")
                            .font(.system(size: 11))
                            .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.65))
                            .accessibilityHidden(true)
                    }
                    Button {
                        onLaunchPreset(preset)
                    } label: {
                        Text(verbatim: preset.shortTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 24))
                    .help("在 \(node.name) 启动 \(preset.title)")
                }

                Text(verbatim: "·")
                    .font(.system(size: 11))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.65))
                    .accessibilityHidden(true)

                Menu {
                    Button {
                        onLaunchPreset(.antigravity)
                    } label: {
                        Label(WorkbenchCommandPreset.antigravity.title, systemImage: WorkbenchCommandPreset.antigravity.symbolName)
                    }
                    Button {
                        onLaunchPreset(.openCode)
                    } label: {
                        Label(WorkbenchCommandPreset.openCode.title, systemImage: WorkbenchCommandPreset.openCode.symbolName)
                    }
                    Divider()
                    Button {
                        onOpenQuickLauncher()
                    } label: {
                        Label("自定义目录与命令…  ⌥⌘T", systemImage: "slider.horizontal.below.rectangle")
                    }
                } label: {
                    Text("更多")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.leading, 6)
                        .padding(.trailing, 2)
                        .frame(height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .help("更多启动预设与自定义目录 (⌥⌘T)")
            }

            if let launchNotice, !launchNotice.isEmpty {
                Text(verbatim: launchNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AirTTYPalette.Surface.canvas)
    }
}
