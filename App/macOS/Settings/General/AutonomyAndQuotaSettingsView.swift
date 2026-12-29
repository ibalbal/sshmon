import SSHMonCore
import SwiftUI

struct AutonomyAndQuotaSettingsView: View {
    var model: AppModel
    var meshController: MeshDaemonController
    @State private var store: AutonomyDefaultsStore
    @State private var backoffText: String
    @FocusState private var backoffFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, meshController: MeshDaemonController, store: AutonomyDefaultsStore? = nil) {
        self.model = model; self.meshController = meshController
        let resolved = store ?? AutonomyDefaultsStore.makeLive(storage: meshController.defaults, socketPath: meshController.controlSocketPath, stateDirectory: meshController.stateDirectory.path, isDemo: model.isDemo)
        _store = State(initialValue: resolved); _backoffText = State(initialValue: "\(resolved.backoffMinutesValue)")
    }

    var body: some View {
        let status = store.syncState.presentation
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "AI 与续跑") {
                HStack(spacing: 8) {
                    Label(status.label, systemImage: status.symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(status.tint)
                    Text("· 全局默认值，单个 Bot 可单独覆盖").font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                }
            } actions: {
                HStack(spacing: 8) {
                    Button(store.hasPendingLocalSync ? "重新同步" : "刷新状态") { Task { await store.syncWithDaemon(forceQuotaRefresh: true) } }
                        .buttonStyle(SettingsNeutralButtonStyle())
                    Button("恢复默认") { store.resetToLockedDefaults() }.buttonStyle(SettingsNeutralButtonStyle()).disabled(store.isLockedDefault)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    MacCopilotSettingsSectionView(coordinator: model.copilotCoordinator)
                    choiceSection("默认执行权限", "每个 Bot 可单独覆盖；高危 Tier C 灾难操作始终强制人工确认", "默认：需要审批", approvalOptions, selected: store.defaults.approvalMode,
                                  note: "rm -rf /、强推主分支、磁盘擦除、删库及密钥外泄等 Tier C 操作硬编码拦截，任何模式均不可绕过。") { m in store.apply { $0.approvalMode = m } }
                    choiceSection("默认额度用完策略", "每个 Bot 可单独覆盖；由后台 airtty-netd 持久化守护，关窗与休眠唤醒后仍自动续跑", "默认：同引擎续跑", strategyOptions,
                                  selected: store.defaults.quotaStrategy, note: nil) { s in store.apply { $0.quotaStrategy = s } }
                    enginePrioritySection
                    retrySection
                    DetectedAgentCLISectionView(
                        detectedCLIs: store.detectedCLIs,
                        quotas: store.quotas,
                        isProbing: store.isProbingCLIs,
                        copiedSetupCommand: store.copiedSetupCommand,
                        onRescan: { Task { await store.refreshDetectedCLIs(force: true) } },
                        onCopyClaudeSetup: { store.copyClaudeSetupCommand(socketPath: meshController.controlSocketPath) }
                    )
                    QuotaCollectionGuideSectionView(
                        quotas: store.quotas,
                        isLoadingQuotas: store.isLoadingQuotas,
                        copiedSetupCommand: store.copiedSetupCommand,
                        onCopyClaudeSetup: { store.copyClaudeSetupCommand(socketPath: meshController.controlSocketPath) }
                    )
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding).padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(SettingsPalette.canvas)
        .task { await store.syncWithDaemon(forceQuotaRefresh: false) }
        .onDisappear { store.cancelPendingSync() }
        .onChange(of: store.backoffMinutesValue) { _, mins in backoffText = "\(mins)" }
        .onChange(of: backoffFocused) { _, focused in if !focused { commitBackoffText() } }
    }

    private func choiceSection<T: Hashable>(_ title: String, _ subtitle: String, _ badge: String, _ options: [(T, String, String)],
                                            selected: T, note: String?, onSelect: @escaping (T) -> Void) -> some View {
        SettingsSection(title: title, subtitle: subtitle, badge: badge) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, opt in
                if idx > 0 { SettingsCardDivider() }
                Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { onSelect(opt.0) } } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: selected == opt.0 ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14, weight: selected == opt.0 ? .semibold : .regular))
                            .foregroundStyle(selected == opt.0 ? MonitorColor.mint : MonitorColor.secondary).padding(.top, 1).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(opt.1).font(.system(size: 12.5, weight: selected == opt.0 ? .semibold : .regular)).foregroundStyle(MonitorColor.text)
                            Text(opt.2).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.vertical, 3).frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected == opt.0 ? .isSelected : [])
            }
            if let note { SettingsNote(text: note, icon: "lock.shield", tone: MonitorColor.mint) }
        }
    }

    private var enginePrioritySection: some View {
        let order = AutonomyDefaultsStore.normalizedFallbackOrder(store.defaults.fallbackOrder)
        let badge = order.map(AutonomyDefaultsStore.compactEngineName).joined(separator: " → ")
        return SettingsSection(title: "主力引擎与备用接力顺序", subtitle: "自动切换备用引擎时按以下 5 引擎优先级依次尝试", badge: badge) {
            SettingsInspectorRow("主力引擎", subtitle: "新建 Bot 默认使用的 CLI 引擎") {
                Picker("主力引擎", selection: Binding(get: { store.defaults.defaultEngine }, set: { v in store.apply { $0.defaultEngine = v } })) {
                    ForEach(AutonomyDefaultsStore.selectablePrimaryEngines, id: \.self) { Text(AutonomyDefaultsStore.engineDisplayName($0)).tag($0) }
                }.labelsHidden().pickerStyle(.menu).frame(width: 184, height: 28)
            }
            SettingsCardDivider()
            ForEach(Array(order.enumerated()), id: \.element) { idx, engine in
                let name = AutonomyDefaultsStore.engineDisplayName(engine)
                let rankLabel = idx == 0 ? "首选" : (idx == 1 ? "次选" : (idx == order.count - 1 ? "兜底" : "备选 \(idx + 1)"))
                HStack(spacing: 10) {
                    Text("\(idx + 1)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                        .frame(width: 22, height: 22).background(SettingsPalette.subtleFill, in: Circle())
                    Text(name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(MonitorColor.text)
                    Text(rankLabel).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                    Spacer(minLength: 8)
                    reorderButton("chevron.up", "上移 \(name)", idx > 0) { store.apply { $0.fallbackOrder = AutonomyDefaultsStore.moveFallbackEngine(in: $0.fallbackOrder, at: idx, delta: -1) } }
                    reorderButton("chevron.down", "下移 \(name)", idx < order.count - 1) { store.apply { $0.fallbackOrder = AutonomyDefaultsStore.moveFallbackEngine(in: $0.fallbackOrder, at: idx, delta: 1) } }
                }.frame(minHeight: 32)
            }
        }
    }

    private var retrySection: some View {
        SettingsSection(title: "重试与退避", subtitle: "控制后台 airtty-netd 自动续跑的重试上限与无重置时间时的等待间隔") {
            SettingsInspectorRow("最大自动重试次数", subtitle: "范围 1–20 次，默认 5 次") {
                HStack(spacing: 8) {
                    Text("\(store.defaults.maxAutoRetries) 次").font(.system(size: 12.5, weight: .medium)).monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                    Stepper("最大自动重试次数", value: Binding(get: { store.defaults.maxAutoRetries }, set: { v in store.apply { $0.maxAutoRetries = v } }), in: 1...20)
                        .labelsHidden().frame(minHeight: 28).accessibilityValue("\(store.defaults.maxAutoRetries) 次")
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("无精确重置时间时退避", subtitle: "范围 1–1440 分钟，默认 15 分钟") {
                HStack(spacing: 8) {
                    TextField("分钟", text: $backoffText).textFieldStyle(.plain).multilineTextAlignment(.trailing).focused($backoffFocused)
                        .font(.system(size: 12.5, weight: .medium)).monospacedDigit().frame(width: 56, height: 28).padding(.horizontal, 6)
                        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(backoffFocused ? MonitorColor.mint : SettingsPalette.fieldBorder) }
                        .onSubmit { commitBackoffText() }.accessibilityLabel("退避分钟数")
                    Text("分钟").font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                    Stepper("退避分钟数", value: Binding(get: { store.backoffMinutesValue }, set: { m in store.apply { $0.fallbackBackoffSec = AutonomyDefaultsStore.backoffSeconds(from: m) } }), in: 1...1440, step: 1)
                        .labelsHidden().frame(minHeight: 28).accessibilityValue("\(store.backoffMinutesValue) 分钟")
                }
            }
        }
    }

    private var approvalOptions: [(ApprovalMode, String, String)] {
        [(.balanced, "需要审批 (推荐 · 默认)", "常规只读自动放行，修改文件或外部操作前征求确认"),
         (.autonomous, "放手跑 (自动执行常规修改/测试/发布)", "自动批准常规开发变更；高危 Tier C 操作与显式 Ask 规则仍强制拦截"),
         (.strict, "严格模式 (每次变更均确认)", "每次写入文件与执行命令前均等待人工确认")]
    }
    private var strategyOptions: [(QuotaExhaustedStrategy, String, String)] {
        [(.sameEngineResume, "同引擎到点自动续跑 (默认)", "持久化重置时间，待额度恢复后由后台守护自动续跑原引擎"),
         (.failoverChain, "自动切换备用引擎", "当前引擎触及 5h/周限额时，按下方备用顺序立即接力继续"),
         (.manual, "暂停等待手动处理", "保留现场并暂停任务，不自动重试或切换引擎")]
    }

    private func reorderButton(_ symbol: String, _ label: String, _ enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 28, height: 28)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
        }.buttonStyle(.plain).foregroundStyle(enabled ? MonitorColor.text : MonitorColor.secondary).opacity(enabled ? 1 : 0.4).disabled(!enabled).help(label).accessibilityLabel(label)
    }

    private func commitBackoffText() {
        guard let parsed = Int(backoffText.trimmingCharacters(in: .whitespacesAndNewlines)) else { backoffText = "\(store.backoffMinutesValue)"; return }
        let clamped = min(max(parsed, 1), 1440); backoffText = "\(clamped)"
        store.apply { $0.fallbackBackoffSec = AutonomyDefaultsStore.backoffSeconds(from: clamped) }
    }
}
