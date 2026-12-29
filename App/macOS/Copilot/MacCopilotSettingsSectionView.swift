import AppKit
import SSHMonCore
import SSHMonSSHMac
import SwiftUI

/// Native Settings card for AirTTY Soul Copilot (`v3` local GGUF engine + L1 habit memory)
/// inside `AutonomyAndQuotaSettingsView` ("AI 与续跑"). Kept <= 240 lines (`<= 350` View limit).
struct MacCopilotSettingsSectionView: View {
    @Bindable var coordinator: MacCopilotCoordinator

    private var badgeText: String {
        if !coordinator.preferences.isEnabled { return "已关闭" }
        return coordinator.inventory.availability.isReady ? "端侧就绪" : "基础护栏"
    }

    var body: some View {
        SettingsSection(
            title: "灵魂副驾（端侧本地模型 · 零云端上传）",
            subtitle: "基于 Qwen3.5 0.8B Fast + 2B Smart 本地 GGUF 引擎提供终端补全、高危预检、报错诊断、输出翻译摘要与个人习惯记忆",
            badge: badgeText
        ) {
            SettingsInspectorRow("启用灵魂副驾", subtitle: "在终端内提供零布局抖动建议与 ⇧⌘L 随叫随到指令栏；密码输入与全屏 TUI 自动静默") {
                Toggle("启用灵魂副驾", isOn: Binding(
                    get: { coordinator.preferences.isEnabled },
                    set: { v in coordinator.updatePreferences { $0.isEnabled = v } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            SettingsCardDivider()
            capabilityToggles

            SettingsCardDivider()
            runtimeInventoryRows

            SettingsCardDivider()
            modelDirectoryControls

            SettingsCardDivider()
            memoryAndSelfCheckRow

            if let memError = coordinator.memoryPersistenceError {
                SettingsNote(
                    text: memError,
                    icon: "exclamationmark.triangle.fill",
                    tone: MonitorColor.coral
                )
            }

            if let report = coordinator.selfCheckReport {
                SettingsNote(
                    text: "\(report.headline) — \(report.detail)",
                    icon: report.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                    tone: report.passed ? MonitorColor.mint : MonitorColor.copper
                )
            }
        }
        .task {
            await coordinator.refreshRuntimeStatus()
        }
    }

    private var capabilityToggles: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsInspectorRow("实时命令补全", subtitle: "停顿 180ms 后结合当前主机 OS/BSD/GNU、目录文件与 Git 分支提示后缀") {
                Toggle("实时命令补全", isOn: Binding(
                    get: { coordinator.preferences.inlineCompletionEnabled },
                    set: { v in coordinator.updatePreferences { $0.inlineCompletionEnabled = v } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!coordinator.preferences.isEnabled)
            }
            SettingsInspectorRow("高危命令预检", subtitle: "对 rm -rf / 写块设备 / 删库 / 强推等命令实时提示影响范围并禁用自动回车") {
                Toggle("高危命令预检", isOn: Binding(
                    get: { coordinator.preferences.riskPreviewEnabled },
                    set: { v in coordinator.updatePreferences { $0.riskPreviewEnabled = v } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!coordinator.preferences.isEnabled)
            }
            SettingsInspectorRow("报错自动诊断", subtitle: "命令非零退出时自动在左下角给出安静的一句话原因与可填入修复命令") {
                Toggle("报错自动诊断", isOn: Binding(
                    get: { coordinator.preferences.autoErrorDiagnosisEnabled },
                    set: { v in coordinator.updatePreferences { $0.autoErrorDiagnosisEnabled = v } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!coordinator.preferences.isEnabled)
            }
        }
    }

    private var runtimeInventoryRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(AirTTYCopilotModelTier.allCases, id: \.self) { tier in
                let state = coordinator.tierStates[tier] ?? .unconfigured
                let discovered = (tier == .fast) ? coordinator.inventory.fastModel : coordinator.inventory.smartModel
                HStack(spacing: 10) {
                    Circle()
                        .fill(discovered != nil ? MonitorColor.mint : MonitorColor.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tier.displayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)
                        Text(verbatim: state.summaryLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if let discovered {
                        SettingsTagPill(verbatim: discovered.quantization, tint: MonitorColor.mint)
                    } else {
                        SettingsTagPill(text: "未就绪", tint: MonitorColor.secondary)
                    }
                }
                .frame(minHeight: 30)
            }

            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: coordinator.inventory.serverBinaryURL.map { "推理守护：\($0.path)" } ?? coordinator.inventory.availability.statusDescription)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var modelDirectoryControls: some View {
        let currentDir = coordinator.preferences.customModelDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = currentDir.isEmpty
            ? "自动探测：\(coordinator.inventory.searchedDirectories.joined(separator: " · "))"
            : "当前目录：\(currentDir)"
        return SettingsInspectorRow("本地 GGUF 模型目录", subtitle: subtitle) {
            HStack(spacing: 8) {
                Button("选择目录…") {
                    chooseModelDirectory()
                }
                .buttonStyle(SettingsNeutralButtonStyle())
                .frame(minHeight: 28)

                if !currentDir.isEmpty {
                    Button("恢复自动") {
                        coordinator.updatePreferences { $0.customModelDirectory = "" }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .frame(minHeight: 28)
                }
            }
        }
    }

    private var memoryAndSelfCheckRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "本地习惯与会话记忆（当前共 \(coordinator.memoryEntryCount) 条记录）")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                Text("仅白名单安全命令落盘保存于本机数据目录，会话输出仅驻留内存，随时可一键彻底清空")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 8)
            Button("清空记忆") {
                coordinator.clearMemory()
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .disabled(!coordinator.hasClearableMemory)
            .frame(minHeight: 28)

            Button {
                Task { await coordinator.runSelfCheck() }
            } label: {
                Label(
                    coordinator.isRunningSelfCheck ? "自检中…" : "运行本机自检",
                    systemImage: "play.circle"
                )
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .disabled(coordinator.isRunningSelfCheck)
            .frame(minHeight: 28)
        }
    }

    private func chooseModelDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择包含 AirTTY Soul Copilot .gguf 模型的目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.updatePreferences { $0.customModelDirectory = url.path }
        }
    }
}
