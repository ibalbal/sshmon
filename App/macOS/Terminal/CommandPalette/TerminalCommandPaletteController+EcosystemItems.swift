import Foundation

extension TerminalCommandPaletteController {
    func appendEcosystemActionItems(for model: AppModel, into items: inout [TerminalPaletteItem]) {
        items.append(TerminalPaletteItem(
            id: "action.workbench.timeline",
            category: .action,
            title: "打开只读结构化时间线",
            subtitle: "查看 ACP / app-server / stream-json 脱敏事件流（不替代原生终端）",
            icon: "list.bullet.indent",
            searchKeywords: "timeline transcript acp codex claude stream-json readonly 时间线 结构化 脱敏 只读",
            perform: { [weak self, weak model, weak owner = context.workbench] _ in
                self?.dismiss()
                model?.openWorkbenchTranscriptTimeline(in: owner)
            }
        ))
        items.append(TerminalPaletteItem(
            id: "action.workbench.sandbox_planner",
            category: .action,
            title: "打开沙盒隔离计划与审计…",
            subtitle: "Docker / Devcontainer / Apple VZ Dry-Run 预检与安全护栏审计",
            icon: "shippingbox.and.arrow.backward",
            searchKeywords: "sandbox docker devcontainer apple vz container isolation plan 沙盒 隔离 容器 审计 预检",
            perform: { [weak self, weak model, weak owner = context.workbench] _ in
                self?.dismiss()
                model?.openWorkbenchSandboxPlanner(in: owner)
            }
        ))
        items.append(TerminalPaletteItem(
            id: "action.workbench.team_governance",
            category: .action,
            title: "打开团队治理与审计哈希链…",
            subtitle: "5 级 RBAC 成员、SHA-256 哈希链双校验、多区域中继与协作共享策略",
            icon: "person.2.badge.key",
            searchKeywords: "team rbac audit sha256 hash chain relay slack linear collab share 团队 治理 审计 中继 协作 共享",
            perform: { [weak self, weak model, weak owner = context.workbench] _ in
                self?.dismiss()
                model?.openWorkbenchTeamGovernance(.members, in: owner)
            }
        ))
    }
}
