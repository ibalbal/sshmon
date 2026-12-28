import Foundation
import os

/// One outstanding request on one installed handle. Invalidation is synchronous
/// even when the wire writer is suspended behind another frame.
final class AirTTYControlClaim: Sendable {
    let sessionID: String
    let instanceID: String
    let generation: UInt64
    let replayLeg: UInt64
    let arbitrationEpoch: UInt64
    let requireUncontrolled: Bool
    let permit: AirTTYTerminalStartPermit
    let isCurrent: @Sendable () -> Bool
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(
        handle: any AirTTYPTYHandshake,
        generation: UInt64,
        replayLeg: UInt64,
        arbitrationEpoch: UInt64,
        requireUncontrolled: Bool = false,
        permit: AirTTYTerminalStartPermit,
        isCurrent: @escaping @Sendable () -> Bool
    ) {
        sessionID = handle.sessionID
        instanceID = handle.clientInstanceID
        self.generation = generation
        self.replayLeg = replayLeg
        self.arbitrationEpoch = arbitrationEpoch
        self.requireUncontrolled = requireUncontrolled
        self.permit = permit
        self.isCurrent = isCurrent
    }

    func invalidate() { active.withLock { $0 = false } }

    func matches(
        _ sessionID: String,
        _ instanceID: String,
        _ generation: UInt64,
        replayLeg: UInt64,
        arbitrationEpoch: UInt64,
        hasObservedOtherController: Bool = false
    ) -> Bool {
        self.sessionID == sessionID && self.instanceID == instanceID && self.generation == generation
            && self.replayLeg == replayLeg && self.arbitrationEpoch == arbitrationEpoch
            && (!requireUncontrolled || !hasObservedOtherController)
            && permit.whileLive() && active.withLock { $0 } && isCurrent()
    }

    func payload(_ size: TerminalSize) throws -> Data {
        struct Frame: Encodable {
            let type = AirTTYPTYControlType.claimControl
            let cols: Int
            let rows: Int
        }
        guard size.cols >= 2, size.rows >= 1, UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
            throw AirTTYConnError(code: .invalidRequest, message: "Invalid PTY dimensions")
        }
        return try AirTTYConnectionJSON.makeEncoder().encode(Frame(cols: size.cols, rows: size.rows))
    }
}

extension AirTTYTerminalAttachment {
    public func write(_ data: Data, token: TerminalWriteToken) async {
        _ = try? await submit(data, sessionID: nil, token: token)
    }

    public func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
        try await submit(data, sessionID: sessionID, token: token)
    }

    private func submit(_ data: Data, sessionID: String?, token: TerminalWriteToken) async throws -> Bool {
        guard !data.isEmpty, !isDrainingOrTerminal else { return false }
        guard lifecycle?.whileLive() == true, let target = handle as? any AirTTYPTYHandshake,
              token.handleID == target.clientInstanceID, let generation = token.generation,
              sessionID == nil || sessionID == target.sessionID, token.isCurrent() else {
            _ = try? await buffer.enqueue(.input(.discarded(bytes: data.count)))
            return false
        }
        if sessionID != nil {
            guard case .attached = phase else { return false }
        }
        do {
            return try await target.write(data, canQueue: sessionID == nil, forGeneration: generation)
        } catch {
            await propagateWriteFailure(error, on: target)
            throw error
        }
    }

    func invalidateClaim() {
        pendingClaim?.request.invalidate()
        pendingClaim = nil
    }

    public func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        try await claimControl(
            forSessionID: sessionID,
            expectedGeneration: expectedGeneration,
            expectedReplayLeg: expectedReplayLeg,
            expectedArbitrationEpoch: expectedArbitrationEpoch,
            size: size,
            requireUncontrolled: false,
            isCurrent: isCurrent
        )
    }

    public func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        requireUncontrolled: Bool,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        guard case .attached = phase, pendingClose == nil, let lifecycle, lifecycle.whileLive(),
              let target = handle as? any AirTTYPTYHandshake, target.sessionID == sessionID,
              isCurrent() else { return false }
        if let pendingClaim {
            let existing = pendingClaim.request
            let existingStillCurrent = existing.isCurrent()
            if existingStillCurrent
                && existing.generation == expectedGeneration
                && existing.replayLeg == expectedReplayLeg
                && existing.arbitrationEpoch == expectedArbitrationEpoch
                && existing.requireUncontrolled == requireUncontrolled {
                return try await pendingClaim.task.value
            }
            let incomingNewer = !existingStillCurrent
                || (existing.requireUncontrolled && !requireUncontrolled)
                || expectedGeneration > existing.generation
                || expectedReplayLeg > existing.replayLeg
                || expectedArbitrationEpoch > existing.arbitrationEpoch
            guard incomingNewer else { return false }
            invalidateClaim()
        }
        let claim = AirTTYControlClaim(
            handle: target,
            generation: expectedGeneration,
            replayLeg: expectedReplayLeg,
            arbitrationEpoch: expectedArbitrationEpoch,
            requireUncontrolled: requireUncontrolled,
            permit: lifecycle,
            isCurrent: isCurrent
        )
        let task = Task { try await target.claimControl(claim, size: size) }
        pendingClaim = (claim, task)
        defer { if pendingClaim?.request === claim { invalidateClaim() } }
        // Do NOT mutate `self.size` on unconfirmed claim submission; confirmed promotion triggers
        // controller layout sync through `resize(_:token:)`, the sole reconnect-size mutator.
        return try await task.value
    }
}

extension AirTTYPTYActivity {
    func canSendResize(_ auth: ResizeAuth) -> Bool {
        guard !Task.isCancelled, !stopped, !deliveryGate.isCancelled, canWrite,
              auth.revocationSeq == permissionRevocationSeq,
              auth.token.replayLeg == splitter.replayLeg,
              auth.token.handleID == deliveryGate.clientInstanceID else { return false }
        if let requiredEpoch = auth.token.requiredControllerArbitrationEpoch {
            guard splitter.controlState.role == .controller,
                  splitter.arbitrationEpoch == requiredEpoch else { return false }
        }
        guard auth.token.isCurrent() else { return false }
        if let expectedGen = auth.token.generation {
            guard expectedGen == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return false }
        }
        return true
    }

    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
        guard size.cols >= 2, size.rows >= 1,
              UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
            throw AirTTYConnError(code: .invalidRequest, message: "PTY dimensions must be >= 2x1 and fit in 16 bits")
        }
        let auth = ResizeAuth(revocationSeq: permissionRevocationSeq, token: token)
        guard canSendResize(auth) else { return false }
        let payload = try AirTTYConnectionJSON.makeEncoder().encode(size)
        let bytes = AirTTYStreamFrame.encode(AirTTYPTYFrame.resize, payload)
        return try await send(bytes, frameType: AirTTYPTYFrame.resize, payload: payload, resizeAuth: auth) == .sent
    }

    static func writeDeniedReason(for control: AirTTYPTYControlState) -> String {
        control.controllerDeviceName != nil
            ? "session write control is held by another attachment"
            : "attachment is in observer mode; send claim_control to write"
    }

    static func permissionDeniedError(_ reason: String) -> AirTTYConnError {
        AirTTYConnError(code: .policyDenied, message: reason, retryable: false, stage: .channel, reason: .notPermitted)
    }
}
