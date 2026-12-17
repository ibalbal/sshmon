#if DEBUG
import Foundation

extension FakeConnectionService {
    public func syncForwards(
        serverID: String, target: AirTTYConnectionTarget?, rules: [ForwardSpec], interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?, mayAuthenticate: Bool, requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus] {
        try Task.checkCancellation()
        let target = try target.map {
            try airttyFakeTarget($0, source: credentialSource, enabled: rules.contains(where: \.enabled))
        }
        return try lock.airttySync {
            state.recordedForwardSyncs.append(RecordedForwardSync(
                serverID: serverID, target: target, rules: rules, sessionID: nil,
                interactive: interactive
            ))
            if let error = state.popError(for: .syncForwards) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedForwardSyncResults) {
                let statuses = try scripted.get()
                state.storedForwards[serverID] = statuses
                return statuses
            }
            if target == nil && rules.isEmpty { state.storedForwards.removeValue(forKey: serverID); return [] }
            let previous = state.storedForwards[serverID] ?? []
            let statuses = rules.enumerated().map { index, rule in
                let bound = "\(rule.bindHost):\(rule.bindPort == 0 ? 49_152 + index : rule.bindPort)"
                let existing = previous.first(where: { $0.ruleID == rule.id })?.boundAddress
                return AirTTYForwardStatus(ruleID: rule.id, state: rule.enabled ? .active : .stopped, boundAddress: existing ?? bound)
            }
            state.storedForwards[serverID] = statuses
            return statuses
        }
    }

    public func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] {
        try lock.airttySync {
            state.recordedForwardStatusQueries.append(serverID)
            if let error = state.popError(for: .forwardStatuses) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedForwardStatusResults) { return try scripted.get() }
            if let serverID { return state.storedForwards[serverID] ?? [] }
            return state.storedForwards.keys.sorted().flatMap { state.storedForwards[$0] ?? [] }
        }
    }

}
#endif
