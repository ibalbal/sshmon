import Foundation

@MainActor
final class TerminalControlRequest {
    let target: TerminalControlTarget
    let task: Task<TerminalControlRequestResult, Never>

    init(target: TerminalControlTarget, task: Task<TerminalControlRequestResult, Never>) {
        self.target = target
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
        if current?.target != waitingForControl.target || current?.arbitrationEpoch != waitingForControl.arbitrationEpoch {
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
        if let pendingControl, pendingControl.target == target { return await pendingControl.task.value }

        let size = stateGuard.readContent { TerminalSize(cols: $0.cols, rows: $0.rows) }
        let task = Task { [weak self, transport] () -> TerminalControlRequestResult in
            guard !Task.isCancelled, self?.driver.inputGate.controlAdmission()?.target == target else {
                return .superseded
            }
            let result: TerminalControlRequestResult
            do {
                let sent = try await transport.claimControl(
                    forSessionID: target.sessionID, expectedGeneration: target.generation, size: size
                )
                result = sent ? .submitted : .superseded
            } catch let error as AirTTYConnError {
                result = .failed(error)
            } catch {
                result = .failed(.init(code: .internal, message: error.localizedDescription))
            }
            guard !Task.isCancelled, let self,
                  let current = self.driver.inputGate.controlAdmission(requireParsed: false), current.target == target else {
                return .superseded
            }
            if result == .submitted, current.arbitrationEpoch == admission.arbitrationEpoch {
                self.waitingForControl = admission
            }
            return result
        }
        let request = TerminalControlRequest(target: target, task: task)
        pendingControl = request
        defer { if pendingControl === request { pendingControl = nil } }
        return await task.value
    }
}
