import Foundation
import os

@MainActor
final class TerminalControlRequest {
    let admission: TerminalControlAdmission
    let task: Task<TerminalControlRequestResult, Never>
    let wireSubmitted: OSAllocatedUnfairLock<Bool>
    let startDeniedSeq: UInt64

    init(
        admission: TerminalControlAdmission,
        task: Task<TerminalControlRequestResult, Never>,
        wireSubmitted: OSAllocatedUnfairLock<Bool>,
        startDeniedSeq: UInt64
    ) {
        self.admission = admission
        self.task = task
        self.wireSubmitted = wireSubmitted
        self.startDeniedSeq = startDeniedSeq
    }
}

extension TerminalSessionCore {
    /// Submission is only a transport result. Arbitration is reported by the event stream.
    public var isRequestingControl: Bool {
        scope.isLive && !isDetaching && !isEnded && !isClosePending && waitingForControl != nil
    }

    var deliveredControlDeniedSeq: UInt64 {
        driver.inputGate.deliveredControlDeniedSeq
    }

    func refreshControlWait() {
        guard let waitingForControl else { return }
        let current = driver.inputGate.controlAdmission(requireParsed: false)
        if current != waitingForControl || driver.inputGate.deliveredControlDeniedSeq != waitingForControlDeniedSeq {
            self.waitingForControl = nil
        }
    }

    func invalidateControlRequest() {
        inFlightInitialClaim?.task.cancel()
        inFlightInitialClaim = nil
        pendingControl?.task.cancel()
        pendingControl = nil
        waitingForControl = nil
    }

    /// Strictly one-shot creator claim delegated to `TerminalSessionInputGate.initialCreatorControlAdmission`:
    /// eligible ONLY during the initial non-replaced connection (`attachEpoch == 1`, `connectionEpoch == 0`,
    /// `generationEpoch == 0`, strict `expectedPTYSessionID` match), submits at most ONE wire `claimControl`
    /// (both serially and across concurrent callers), and permanently consumes eligibility once submitted.
    func claimInitialControlOnce(
        expectedPTYSessionID: String
    ) async -> (result: TerminalControlRequestResult, startDeniedSeq: UInt64) {
        if let existing = inFlightInitialClaim {
            guard existing.expectedPTYSessionID == expectedPTYSessionID else {
                return (.unavailable, driver.inputGate.deliveredControlDeniedSeq)
            }
            return await existing.task.value
        }
        guard !hasSubmittedInitialClaimOnWire else {
            return (.unavailable, driver.inputGate.deliveredControlDeniedSeq)
        }
        let claimTask = Task { @MainActor [weak self] () -> (result: TerminalControlRequestResult, startDeniedSeq: UInt64) in
            guard let self else { return (.unavailable, 0) }
            return await self.runInitialCreatorClaimLoop(expectedPTYSessionID: expectedPTYSessionID)
        }
        inFlightInitialClaim = (expectedPTYSessionID, claimTask)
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
        expectedPTYSessionID: String
    ) async -> (result: TerminalControlRequestResult, startDeniedSeq: UInt64) {
        while !Task.isCancelled, !hasSubmittedInitialClaimOnWire,
              canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded, pendingForget == nil {
            switch driver.inputGate.initialCreatorControlAdmission(expectedPTYSessionID: expectedPTYSessionID) {
            case .ineligible:
                return (.unavailable, driver.inputGate.deliveredControlDeniedSeq)
            case .waiting(let version):
                await driver.inputGate.waitUntilAdmissionVersionChanges(from: version)
                continue
            case .eligible(let version, let admission):
                if admission.role == .controller {
                    return (.alreadyController, driver.inputGate.deliveredControlDeniedSeq)
                }
                let outcome = await executeControlClaim(admission: admission, forInitialCreatorClaim: true)
                if outcome.wireSubmitted {
                    hasSubmittedInitialClaimOnWire = true
                    return (outcome.result, outcome.startDeniedSeq)
                }
                // Only re-evaluate if a Gate event actually advanced admissionVersion; if transport
                // returned false without any admission change, settle immediately so UI never stalls.
                guard outcome.result == .superseded,
                      driver.inputGate.currentAdmissionVersion != version,
                      !Task.isCancelled, canRead, !isDetaching, !isEnded, !isClosePending else {
                    return (outcome.result, outcome.startDeniedSeq)
                }
            }
        }
        return (.unavailable, driver.inputGate.deliveredControlDeniedSeq)
    }

    public func requestControl() async -> TerminalControlRequestResult {
        guard canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded,
              pendingForget == nil, let admission = driver.inputGate.controlAdmission() else {
            return .unavailable
        }
        return await executeControlClaim(admission: admission, forInitialCreatorClaim: false).result
    }

    private func executeControlClaim(
        admission: TerminalControlAdmission,
        forInitialCreatorClaim: Bool
    ) async -> (result: TerminalControlRequestResult, wireSubmitted: Bool, startDeniedSeq: UInt64) {
        let initialDeniedSeq = driver.inputGate.deliveredControlDeniedSeq
        guard canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded,
              pendingForget == nil else {
            return (.unavailable, false, initialDeniedSeq)
        }
        guard admission.role != .controller else { return (.alreadyController, false, initialDeniedSeq) }
        if forInitialCreatorClaim && hasSubmittedInitialClaimOnWire {
            return (.unavailable, false, initialDeniedSeq)
        }
        let target = admission.target
        if let pendingControl, pendingControl.admission == admission {
            let result = await pendingControl.task.value
            let submitted = pendingControl.wireSubmitted.withLock { $0 }
            if forInitialCreatorClaim && submitted { hasSubmittedInitialClaimOnWire = true }
            return (result, submitted, pendingControl.startDeniedSeq)
        }

        let size = driver.inputGate.latestLocalLayoutSize
        let startDeniedSeq = driver.inputGate.deliveredControlDeniedSeq
        let inputGate = driver.inputGate
        let isCurrent: @Sendable () -> Bool = { [weak inputGate] in
            inputGate?.controlAdmission(requireParsed: false) == admission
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
            if result == .submitted, current == admission,
               self.driver.inputGate.deliveredControlDeniedSeq == startDeniedSeq {
                self.waitingForControl = admission
                self.waitingForControlDeniedSeq = startDeniedSeq
            }
            return result
        }
        let request = TerminalControlRequest(
            admission: admission, task: task, wireSubmitted: wireFlag, startDeniedSeq: startDeniedSeq
        )
        pendingControl = request
        defer { if pendingControl === request { pendingControl = nil } }
        let finalResult = await task.value
        let submitted = wireFlag.withLock { $0 }
        if forInitialCreatorClaim && submitted { hasSubmittedInitialClaimOnWire = true }
        return (finalResult, submitted, startDeniedSeq)
    }
}
