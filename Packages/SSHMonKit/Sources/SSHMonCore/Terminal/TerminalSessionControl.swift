import Foundation
import os

struct DeliveredArbitrationSnapshot: Equatable, Sendable {
    let role: AirTTYPTYControlState.Role?
    let hasActiveController: Bool
    let controlDeniedSeq: UInt64
    let otherControllerObservedSeq: UInt64
}

struct TerminalPendingControlWait: Equatable, Sendable {
    let admission: TerminalControlAdmission
    let requireUncontrolled: Bool
    let startDeniedSeq: UInt64
    let startOtherControllerSeq: UInt64
}

@MainActor
final class TerminalControlRequest {
    let admission: TerminalControlAdmission
    let requireUncontrolled: Bool
    let task: Task<TerminalControlRequestResult, Never>
    let wireSubmitted: OSAllocatedUnfairLock<Bool>

    init(
        admission: TerminalControlAdmission,
        requireUncontrolled: Bool,
        task: Task<TerminalControlRequestResult, Never>,
        wireSubmitted: OSAllocatedUnfairLock<Bool>
    ) {
        self.admission = admission
        self.requireUncontrolled = requireUncontrolled
        self.task = task
        self.wireSubmitted = wireSubmitted
    }
}

extension TerminalSessionCore {
    /// Submission is only a transport result. Arbitration is reported by the event stream.
    public var isRequestingControl: Bool {
        scope.isLive && !isDetaching && !isEnded && !isClosePending && waitingForControl != nil
    }

    var deliveredArbitrationSnapshot: DeliveredArbitrationSnapshot {
        driver.inputGate.deliveredArbitrationSnapshot
    }

    var hasObservedDeliveredControlState: Bool {
        driver.inputGate.hasObservedDeliveredControlState
    }

    func refreshControlWait(publishedControlRole: AirTTYPTYControlState.Role? = nil) {
        guard let wait = waitingForControl else { return }
        let roleOnScreen = publishedControlRole ?? state.controlState?.role
        if roleOnScreen == .controller {
            waitingForControl = nil
            return
        }
        let current = driver.inputGate.controlAdmission(requireParsed: false)
        // If wire already granted `.controller` on this exact live attachment, keep waiting ONLY
        // until the same parser snapshot publishes `roleOnScreen == .controller` (or until wire
        // leaves `.controller` / attachment changes) so banner suppression never flashes or stalls.
        if current?.target == wait.admission.target, current?.role == .controller {
            return
        }
        let snapshot = driver.inputGate.deliveredArbitrationSnapshot
        let preconditionLost = wait.requireUncontrolled
            && (snapshot.hasActiveController
                || snapshot.otherControllerObservedSeq != wait.startOtherControllerSeq)
        if current != wait.admission
            || preconditionLost
            || snapshot.controlDeniedSeq != wait.startDeniedSeq {
            waitingForControl = nil
        }
    }

    func invalidateControlRequest() {
        inFlightInitialClaim?.task.cancel()
        inFlightInitialClaim = nil
        pendingControl?.task.cancel()
        pendingControl = nil
        waitingForControl = nil
    }

    /// Strictly one-shot initial claim delegated to `TerminalSessionInputGate.initialCreatorControlAdmission`:
    /// eligible ONLY during the initial non-replaced owner connection (`attachEpoch == 1`, `connectionEpoch == 0`,
    /// `generationEpoch == 0`, strict `expectedPTYSessionID` match), submits at most ONE wire `claimControl`
    /// (both serially and across concurrent callers), and permanently consumes eligibility once submitted.
    /// When `requireUncontrolled` is true, also aborts without submitting if another active controller holds or
    /// was observed on the PTY.
    func claimInitialControlOnce(
        expectedPTYSessionID: String,
        requireUncontrolled: Bool = false
    ) async -> TerminalControlRequestResult {
        if let existing = inFlightInitialClaim {
            guard existing.expectedPTYSessionID == expectedPTYSessionID,
                  existing.requireUncontrolled == requireUncontrolled else {
                return .unavailable
            }
            return await existing.task.value
        }
        guard !hasSubmittedInitialClaimOnWire else { return .unavailable }
        let claimTask = Task { @MainActor [weak self] () -> TerminalControlRequestResult in
            guard let self else { return .unavailable }
            return await self.runInitialCreatorClaimLoop(
                expectedPTYSessionID: expectedPTYSessionID,
                requireUncontrolled: requireUncontrolled
            )
        }
        inFlightInitialClaim = (expectedPTYSessionID, requireUncontrolled, claimTask)
        defer {
            if inFlightInitialClaim?.task == claimTask {
                inFlightInitialClaim = nil
            }
        }
        return await withTaskCancellationHandler {
            await claimTask.value
        } onCancel: {
            claimTask.cancel()
        }
    }

    private func runInitialCreatorClaimLoop(
        expectedPTYSessionID: String,
        requireUncontrolled: Bool
    ) async -> TerminalControlRequestResult {
        while !Task.isCancelled, !hasSubmittedInitialClaimOnWire,
              canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded, pendingForget == nil {
            switch driver.inputGate.initialCreatorControlAdmission(
                expectedPTYSessionID: expectedPTYSessionID,
                requireUncontrolled: requireUncontrolled
            ) {
            case .ineligible:
                return .unavailable
            case .waiting(let version):
                await driver.inputGate.waitUntilAdmissionVersionChanges(from: version)
                continue
            case .eligible(let version, let admission):
                if admission.role == .controller { return .alreadyController }
                let outcome = await executeControlClaim(
                    admission: admission,
                    forInitialCreatorClaim: true,
                    requireUncontrolled: requireUncontrolled
                )
                if outcome.wireSubmitted {
                    hasSubmittedInitialClaimOnWire = true
                    return outcome.result
                }
                // Only re-evaluate if a Gate event actually advanced admissionVersion; if transport
                // returned false without any admission change, settle immediately so UI never stalls.
                guard outcome.result == .superseded,
                      driver.inputGate.currentAdmissionVersion != version,
                      !Task.isCancelled, canRead, !isDetaching, !isEnded, !isClosePending else {
                    return outcome.result
                }
            }
        }
        return .unavailable
    }

    public func requestControl() async -> TerminalControlRequestResult {
        guard canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded,
              pendingForget == nil, let admission = driver.inputGate.controlAdmission() else {
            return .unavailable
        }
        return await executeControlClaim(
            admission: admission,
            forInitialCreatorClaim: false,
            requireUncontrolled: false
        ).result
    }

    private func executeControlClaim(
        admission: TerminalControlAdmission,
        forInitialCreatorClaim: Bool,
        requireUncontrolled: Bool
    ) async -> (result: TerminalControlRequestResult, wireSubmitted: Bool) {
        guard canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded,
              pendingForget == nil else {
            return (.unavailable, false)
        }
        guard admission.role != .controller else { return (.alreadyController, false) }
        if forInitialCreatorClaim && hasSubmittedInitialClaimOnWire {
            return (.unavailable, false)
        }
        let baseline = driver.inputGate.deliveredArbitrationSnapshot
        if requireUncontrolled && (baseline.hasActiveController || baseline.otherControllerObservedSeq > 0) {
            return (.unavailable, false)
        }
        let target = admission.target
        if let pendingControl, pendingControl.admission == admission {
            if pendingControl.requireUncontrolled == requireUncontrolled {
                let result = await pendingControl.task.value
                let submitted = pendingControl.wireSubmitted.withLock { $0 }
                if forInitialCreatorClaim && submitted { hasSubmittedInitialClaimOnWire = true }
                return (result, submitted)
            }
            // Manual/unconditional claim supersedes an in-flight conditional claim so it never
            // inherits the conditional abort precondition; conditional claims yield to manual ones.
            if pendingControl.requireUncontrolled && !requireUncontrolled {
                pendingControl.task.cancel()
                self.pendingControl = nil
            } else {
                return (.unavailable, false)
            }
        }

        let size = driver.inputGate.latestLocalLayoutSize
        let inputGate = driver.inputGate
        let isCurrent: @Sendable () -> Bool = { [weak inputGate] in
            guard let inputGate else { return false }
            guard inputGate.controlAdmission(requireParsed: false) == admission else { return false }
            if requireUncontrolled {
                let snapshot = inputGate.deliveredArbitrationSnapshot
                if snapshot.hasActiveController || snapshot.otherControllerObservedSeq != baseline.otherControllerObservedSeq {
                    return false
                }
            }
            return true
        }
        let wireFlag = OSAllocatedUnfairLock(initialState: false)
        let task = Task { [weak self, transport] () -> TerminalControlRequestResult in
            guard !Task.isCancelled, isCurrent() else {
                return .superseded
            }
            let result: TerminalControlRequestResult
            do {
                let sent = try await transport.claimControl(
                    forSessionID: target.sessionID,
                    expectedGeneration: target.generation,
                    expectedReplayLeg: target.replayLeg,
                    expectedArbitrationEpoch: admission.arbitrationEpoch,
                    size: size,
                    requireUncontrolled: requireUncontrolled,
                    isCurrent: isCurrent
                )
                if sent { wireFlag.withLock { $0 = true } }
                result = sent ? .submitted : .superseded
            } catch let error as AirTTYConnError {
                result = .failed(error)
            } catch {
                result = .failed(.init(code: .internal, message: error.localizedDescription))
            }
            guard !Task.isCancelled, let self,
                  let current = self.driver.inputGate.controlAdmission(requireParsed: false),
                  current.target == target else {
                return .superseded
            }
            let postSnapshot = self.driver.inputGate.deliveredArbitrationSnapshot
            let preconditionLost = requireUncontrolled
                && (postSnapshot.hasActiveController
                    || postSnapshot.otherControllerObservedSeq != baseline.otherControllerObservedSeq)
            let pendingGrantPublish = current.role == .controller
                && self.state.controlState?.role != .controller
            let pendingArbitration = current == admission
                && !preconditionLost
                && postSnapshot.controlDeniedSeq == baseline.controlDeniedSeq
            if result == .submitted && (pendingArbitration || pendingGrantPublish) {
                self.waitingForControl = TerminalPendingControlWait(
                    admission: admission,
                    requireUncontrolled: requireUncontrolled,
                    startDeniedSeq: baseline.controlDeniedSeq,
                    startOtherControllerSeq: baseline.otherControllerObservedSeq
                )
            }
            return result
        }
        let request = TerminalControlRequest(
            admission: admission, requireUncontrolled: requireUncontrolled, task: task, wireSubmitted: wireFlag
        )
        pendingControl = request
        defer { if pendingControl === request { pendingControl = nil } }
        let finalResult = await task.value
        let submitted = wireFlag.withLock { $0 }
        if forInitialCreatorClaim && submitted { hasSubmittedInitialClaimOnWire = true }
        return (finalResult, submitted)
    }
}
