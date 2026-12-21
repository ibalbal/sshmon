import Foundation

public struct TerminalWriteTarget: Sendable, Equatable {
    public let sessionID: UUID
    public let attachmentID: String
    public let generation: UInt64

    // Keep an issued target bound even across same-name, same-generation reattachments.
    fileprivate let admission: WriteAdmission
}

public enum TerminalDeliveryRequest: Sendable, Equatable {
    case text(String)
    case paste(String, requireBracketedForMultiline: Bool)
    case bytes(Data)
}

public enum TerminalDeliveryRejection: Sendable, Equatable {
    case empty, wrongSession, notAttached, notWritable, staleGeneration
    case bracketedPasteRequired, queueFull, closed, notSent
}

public enum TerminalDeliveryResult: Sendable, Equatable {
    /// The client channel wrote the complete payload. Host execution is unconfirmed.
    case written(bytes: Int)
    case rejected(TerminalDeliveryRejection)
    case indeterminate(AirTTYConnError)
}

struct TerminalDelivery: Sendable {
    let id: UUID
    let admission: WriteAdmission
    let requireBracketed: Bool
    let completion: CheckedContinuation<TerminalDeliveryResult, Never>
}

extension TerminalSessionCore {
    public var writeTarget: TerminalWriteTarget? {
        guard canRead, !isDetaching, !isEnded,
              let admission = driver.inputGate.currentAdmissionSnapshot().capture(.delivery, from: publishedInputStamp),
              let attachmentID = admission.sessionID, let generation = admission.generation else { return nil }
        return TerminalWriteTarget(sessionID: id, attachmentID: attachmentID,
                                   generation: generation, admission: admission)
    }

    public func deliver(
        _ request: TerminalDeliveryRequest, to target: TerminalWriteTarget
    ) async -> TerminalDeliveryResult {
        guard target.sessionID == id else { return .rejected(.wrongSession) }
        guard canRead, !isEnded, !isDetaching else { return .rejected(.closed) }
        let snapshot = driver.inputGate.currentAdmissionSnapshot()
        if let reason = snapshot.validate(target.admission) { return .rejected(reason) }

        let input: TerminalSessionPendingInput
        var requireBracketed = false
        switch request {
        case .text(let text): input = .write(Data(text.utf8), .typing)
        case .bytes(let data): input = .write(data, .typing)
        case .paste(let text, let required):
            input = .paste(text)
            requireBracketed = required
        }
        let id = UUID()
        let writes = driver.writer.writes
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let delivery = TerminalDelivery(id: id, admission: target.admission, requireBracketed: requireBracketed,
                                                completion: continuation)
                driver.enqueueInput(input, source: .delivery(delivery))
            }
        } onCancel: {
            writes.cancel(id)
        }
    }
}
