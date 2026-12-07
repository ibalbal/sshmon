import Foundation

extension AutopilotWorkbenchStore {
    func buildHeuristicPlan(
        goal: String,
        target: AutopilotTargetSelection,
        nodes: [WorkbenchNodeItem]
    ) -> AutopilotPlanDraft {
        let clauses = Self.splitHeuristicClauses(goal)
        let primary = resolvedPrimaryNode(for: target, nodes: nodes)
        let isAuto = target == .auto
        let agent = RaceSlotConfig.supportedAgents.contains(defaultAgent) ? defaultAgent : .claude

        if clauses.count <= 1 {
            let item = AutopilotSubtaskItem(
                id: "st-1", title: goal, waveIndex: 1, isParallel: false,
                targetNodeLabel: primary.name, targetNodeTier: primary.tier, agentKind: agent, maxRetries: maxRetries
            )
            return AutopilotPlanDraft(
                goal: goal, subtasks: [item], targetNodeLabel: primary.name,
                targetNodeTier: isAuto ? nil : primary.tier, isAutoNode: isAuto,
                autoStartMulti: autoStartMulti, maxRetries: maxRetries
            )
        }

        let online = isAuto ? nodes.filter(\.isOnline).map { ($0.name, $0.tier) } : [(primary.name, primary.tier)]
        let pool = online.isEmpty ? [("This Mac", WorkbenchNodeTier.local)] : online
        let wave1Clauses = Array(clauses.prefix(3))
        var subtasks = wave1Clauses.enumerated().map { idx, clause in
            let slot = pool[idx % pool.count]
            return AutopilotSubtaskItem(
                id: "st-\(idx + 1)", title: clause, waveIndex: 1, isParallel: wave1Clauses.count > 1,
                targetNodeLabel: slot.0, targetNodeTier: slot.1, agentKind: agent, maxRetries: maxRetries
            )
        }
        let followUpTitle = clauses.count > 3 ? clauses.dropFirst(3).joined(separator: "；") : "汇总上游摘要并运行验证测试"
        subtasks.append(AutopilotSubtaskItem(
            id: "st-\(subtasks.count + 1)", title: followUpTitle, waveIndex: 2, isParallel: false,
            dependsOn: subtasks.map(\.id), targetNodeLabel: primary.name, targetNodeTier: primary.tier,
            agentKind: agent, maxRetries: maxRetries
        ))
        return AutopilotPlanDraft(
            goal: goal, subtasks: subtasks,
            targetNodeLabel: isAuto ? "auto (\(primary.name))" : primary.name,
            targetNodeTier: isAuto ? nil : primary.tier, isAutoNode: isAuto,
            autoStartMulti: autoStartMulti, maxRetries: maxRetries
        )
    }

    private func resolvedPrimaryNode(
        for target: AutopilotTargetSelection,
        nodes: [WorkbenchNodeItem]
    ) -> (name: String, tier: WorkbenchNodeTier) {
        if case let .node(_, name, tier) = target { return (name, tier) }
        if let preferred = nodes.first(where: { $0.isOnline && $0.isLocal }) ?? nodes.first(where: \.isOnline) {
            return (preferred.name, preferred.tier)
        }
        return ("This Mac", .local)
    }

    static func splitHeuristicClauses(_ rawGoal: String) -> [String] {
        let trimmed = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let separators = [
            "\n", "；", ";", "->", "→", " + ", "，然后", ", then ", " and then ",
            "并且", "同时", "然后", "接着", "以及", " and "
        ]
        var normalized = trimmed
        for token in separators {
            normalized = normalized.replacingOccurrences(of: token, with: "\u{001F}", options: [.caseInsensitive])
        }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "，,。."))
        let parts = normalized.split(separator: "\u{001F}")
            .map { $0.trimmingCharacters(in: trimSet) }
            .filter { $0.count >= 2 }
        return parts.isEmpty ? [trimmed] : parts
    }
}
