import Foundation
import os

/// Non-secret declaration shared by all business requests. An operation gets a new ID even
/// when several operations use the same immutable credential source.
struct AirTTYProviderOperation: Sendable {
    let target: AirTTYConnectionTarget
    let id: String?
    let actionID: String?
    let snapshot: AirTTYAuthSnapshot?
    let original: AirTTYConnectionTarget
    private let source: (any AirTTYCredentialSource)?
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(target: AirTTYConnectionTarget, source: (any AirTTYCredentialSource)?, enabled: Bool) {
        original = target
        guard enabled, !target.local, target.peerService != .peer else {
            self.target = target
            self.source = nil
            id = nil
            actionID = nil
            snapshot = nil
            return
        }
        id = UUID().uuidString.lowercased()
        let snapshot = source?.snapshot ?? AirTTYAuthSnapshot.standalone(for: target)
        self.snapshot = snapshot
        self.source = source
        let quick = source as? AirTTYQuickConnectCredentialSource
        let manual = source as? AirTTYOneTimeOverrideCredentialSource
        actionID = quick?.actionID ?? snapshot.binding.actionID?.uuidString.lowercased() ??
            (target.serverID.isEmpty ? snapshot.configVersion : nil)
        var declaration = snapshot.revisions.declare(target)
        if quick?.requiresPassword == true || manual?.requiresPassword == true {
            declaration.authMethod = "password"
        }
        self.target = declaration
    }

    var valid: Bool {
        guard active.withLock({ $0 }) else { return false }
        guard let snapshot else { return true }
        return snapshot.binding.matchesTarget(original) && (source?.isCurrent(for: original) ?? true)
    }

    var writeGate: AirTTYWriteGate {
        {
            try Task.checkCancellation()
            guard valid else { throw AirTTYConnError.authRequired(.configChanged, message: "Credential snapshot changed") }
        }
    }

    func request(epoch: String, snapshot: AirTTYAuthSnapshot, interactive: Bool,
                 context: AirTTYConnectionRequestContext) -> AirTTYProviderRequest {
        AirTTYProviderRequest(epoch: epoch, target: original, snapshot: snapshot, context: context,
            interactive: interactive, isCurrent: { valid },
            read: { prompt, readContext in
                guard let source else { return .missing }
                do {
                    try Task.checkCancellation()
                    let value = try await source.credentials(for: prompt, target: original, context: readContext)
                    return value?.answer(prompt.need) ?? .missing
                } catch is CancellationError {
                    return .cancelled
                } catch AirTTYCredentialReadError.stale {
                    return .stale
                } catch {
                    return .unavailable
                }
            }, accepted: { _, _ in }, actionID: actionID, passwordOverride: target.authMethod == "password", cancel: { cancel() })
    }

    func cancel() { active.withLock { $0 = false } }

    // Keep the cancellation gate, never a credential source, on a closed handle.
    func endStream(in events: ConnectionEventStore) -> @Sendable () -> Void {
        { [id, active, weak events] in
            guard let id else { return }
            active.withLock { $0 = false }
            Task { await events?.finishProviderRequest(id) }
        }
    }

    func finish(in events: ConnectionEventStore, success: Bool, confirmation: AirTTYAuthorizationConfirmation?) async {
        if let id {
            await events.completeProviderOpen(id, success: success && valid, confirmation: confirmation)
        } else {
            confirmation?.finish(nil)
        }
        await (source as? AirTTYQuickConnectCredentialSource)?.releaseInput()
        await (source as? AirTTYOneTimeOverrideCredentialSource)?.releaseInput()
    }
}

extension ConnectionClient {
    func withProvider<Value>(
        target: AirTTYConnectionTarget, source: (any AirTTYCredentialSource)?, interactive: Bool,
        enabled: Bool = true, context: AirTTYConnectionRequestContext,
        perform: (AirTTYProviderOperation) async throws -> Value
    ) async throws -> Value {
        let operation = AirTTYProviderOperation(target: target, source: source, enabled: enabled)
        do {
            let value = try await withTaskCancellationHandler {
                if let id = operation.id, let snapshot = operation.snapshot {
                    try await http.requireCapability(AirTTYProtocolHandshake.credentialProviderCapability)
                    try operation.writeGate()
                    let epoch = try await events.providerEpoch()
                    let request = operation.request(epoch: epoch, snapshot: snapshot, interactive: interactive, context: context)
                    try await events.registerProviderRequest(id, request: request)
                }
                try Task.checkCancellation()
                return try await perform(operation)
            } onCancel: {
                operation.cancel()
            }
            await operation.finish(in: events, success: true, confirmation: context.confirmation)
            return value
        } catch {
            await operation.finish(in: events, success: false, confirmation: context.confirmation)
            throw error
        }
    }
}

extension ConnectionClient {
    public func bindCredentialRegistry(_ registry: AirTTYCredentialBindingRegistry) -> UUID {
        registry.observePublication(retire: { [weak self, weak registry] target, snapshot in
            self?.scheduleRetirement(target, snapshot: snapshot, registry: registry)
        }) { [weak events] versions in
            Task { await events?.invalidateProviderRequests(versions) }
        }
    }
}
