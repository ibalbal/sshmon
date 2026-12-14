import Foundation
import SwiftTerm

/// The writer owns raw input until the parser has determined the paste mode.
/// Only a fixed-size reservation ID ever reaches the dispatch queue.
enum TerminalSessionPendingInput: Sendable {
    case write(Data, TerminalInputKind)
    case paste(String)

    var byteCount: Int {
        switch self {
        case .write(let data, _): data.count
        case .paste(let text): text.utf8.count
        }
    }
}

extension TerminalSessionParserDriver {
    func enqueueUserWrite(data: Data, inputKind: TerminalInputKind) {
        enqueueInput(.write(data, inputKind))
    }

    func enqueuePaste(_ text: String) {
        enqueueInput(.paste(text))
    }

    private func enqueueInput(_ input: TerminalSessionPendingInput) {
        guard let id = writer.writes.reserve(input) else { return }
        parserQueue.async { [weak self] in
            guard let self else { return }
            let kind = self.writer.writes.commit(id) { input in
                switch input {
                case .write(let data, let kind):
                    return (data, kind)
                case .paste(let text):
                    let bracketed = self.stateGuard.readContent { $0.bracketedPasteMode }
                    return TerminalSessionTextAndSearch.encodePastePayload(text, bracketedPasteMode: bracketed)
                }
            }
            if let kind { self.dispatchUserInputAndSchedule(kind) }
        }
    }

    private func dispatchUserInputAndSchedule(_ inputKind: TerminalInputKind) {
        let changed = probes.dispatchSignals([.userInput(inputKind)], into: &state)
        if allowLiveProbes && !isDisconnected && stateGuard.synchronizedOutputDeadline == nil {
            scheduleSettleProbeIfNeeded()
        }
        if changed { scheduleCoalescedPublish() }
    }
}
