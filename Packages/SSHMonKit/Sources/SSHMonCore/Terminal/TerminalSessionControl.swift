import Foundation

@MainActor
final class TerminalControlRequest {
    let admission: TerminalControlAdmission
    let task: Task<TerminalControlRequestResult, Never>

    init(admission: TerminalControlAdmission, task: Task<TerminalControlRequestResult, Never>) {
        self.admission = admission
        self.task = task
    }
}

extension TerminalSessionCore {
    /// Submission is only a transport result. Arbitration is reported by the event stream.
    public var isRequestingControl: Bool {
        scope.isLive && !isDetaching && !isEnded && !isClosePending && waitingForControl != nil
    }

    func refreshControlWait() {
        guard let waitingForControl else { return }
        let current = driver.inputGate.controlAdmission(requireParsed: false)
        if current != waitingForControl || driver.inputGate.deliveredControlDeniedSeq != waitingForControlDeniedSeq {
            self.waitingForControl = nil
        }
    }

    func invalidateControlRequest() {
        pendingControl?.task.cancel()
        pendingControl = nil
        waitingForControl = nil
    }

    public func requestControl() async -> TerminalControlRequestResult {
        guard canRead, hasLaunchedTransport, !isRestoring, !isClosePending, !isDetaching, !isEnded,
              pendingForget == nil, let admission = driver.inputGate.controlAdmission() else { return .unavailable }
        guard admission.role != .controller else { return .alreadyController }
        let target = admission.target
        if let pendingControl, pendingControl.admission == admission { return await pendingControl.task.value }

        let size = driver.inputGate.latestLocalLayoutSize
        let startDeniedSeq = driver.inputGate.deliveredControlDeniedSeq
        let inputGate = driver.inputGate
        let isCurrent: @Sendable () -> Bool = { [weak inputGate] in
            inputGate?.controlAdmission(requireParsed: false) == admission
        }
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
        let request = TerminalControlRequest(admission: admission, task: task)
        pendingControl = request
        defer { if pendingControl === request { pendingControl = nil } }
        return await task.value
    }
}
