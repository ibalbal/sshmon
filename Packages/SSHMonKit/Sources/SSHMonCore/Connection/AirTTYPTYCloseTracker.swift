import Foundation

/// Result of attempting to send a host-arbitrated `PTYFrameClose{"requestID"}` frame (P2-00 §2 Clause 6).
enum AirTTYHostCloseSendResult: Sendable {
    case sent(requestID: String)
    case alreadyPending(requestID: String)
    case failed(AirTTYConnError)
    case stopped
}

/// Pure Clause 6 state machine managing at-most-one pending close request per logical attachment,
/// `requestID` matching/deduplication, and accepted-verdict tracking (wins over local timeout).
struct AirTTYPTYCloseTracker: Sendable {
    enum BeginResult: Sendable, Equatable {
        case start(requestID: String)
        case alreadyPending(requestID: String)
    }

    enum DenialResolution: Sendable, Equatable {
        case matched
        case ignored
    }

    private static let maxSettledHistory = 64

    private(set) var activeRequestID: String?
    private(set) var hostExitAccepted = false
    private var settledDeniedIDs: Set<String> = []
    private var settledOrder: [String] = []

    var hasPendingClose: Bool { activeRequestID != nil }

    /// Starts a new pending close request or merges a duplicate `close()` onto the active requestID
    /// without overwriting it.
    mutating func begin(makeID: () -> String = { UUID().uuidString }) -> BeginResult {
        if let existing = activeRequestID {
            return .alreadyPending(requestID: existing)
        }
        let generated = makeID()
        let requestID = AirTTYPTYCloseRequestPayload.isValidRequestID(generated)
            ? generated
            : UUID().uuidString
        activeRequestID = requestID
        return .start(requestID: requestID)
    }

    /// Matches an incoming `closeDenied{requestID, reason}` against the active close request.
    /// Duplicate, late, or foreign `requestID`s are ignored without clearing a newer pending close.
    mutating func resolveDenied(requestID: String) -> DenialResolution {
        if settledDeniedIDs.contains(requestID) {
            return .ignored
        }
        guard activeRequestID == requestID else {
            return .ignored
        }
        activeRequestID = nil
        recordSettledDenied(requestID)
        return .matched
    }

    /// Marks `PTYFrameExit` as accepted from the host wire so a racing local timeout cannot override it.
    mutating func markHostExitAccepted() {
        activeRequestID = nil
        hostExitAccepted = true
    }

    /// Reports whether the host has already delivered an accepted outcome (exit or matched denial)
    /// for `requestID`, even if the event is still draining through L1/L2.
    func hasAcceptedVerdict(for requestID: String) -> Bool {
        hostExitAccepted || settledDeniedIDs.contains(requestID)
    }

    mutating func clearOnStop() {
        activeRequestID = nil
    }

    private mutating func recordSettledDenied(_ requestID: String) {
        if settledDeniedIDs.insert(requestID).inserted {
            settledOrder.append(requestID)
            if settledOrder.count > Self.maxSettledHistory {
                settledDeniedIDs.remove(settledOrder.removeFirst())
            }
        }
    }

    static func encodeClosePayload(requestID: String) throws -> Data {
        try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYCloseRequestPayload(requestID: requestID))
    }

    static func encodeCloseFrame(requestID: String = UUID().uuidString) -> Data {
        let validID = AirTTYPTYCloseRequestPayload.isValidRequestID(requestID) ? requestID : UUID().uuidString
        let payload = (try? encodeClosePayload(requestID: validID))
            ?? Data("{\"requestID\":\"\(validID)\"}".utf8)
        return AirTTYStreamFrame.encode(AirTTYPTYFrame.close, payload)
    }
}

extension AirTTYPTYControlState {
    /// Builds Clause 5 running-resume options: `.auto` + `controlLease` ONLY when confirmed
    /// `.controller` with a valid non-empty host-issued lease; fail-closed `.observe` otherwise.
    static func runningResumeOptions(
        ptySessionID: String,
        resumeOffset: UInt64,
        delivered: AirTTYPTYControlState?,
        latest: AirTTYPTYControlState?
    ) -> AirTTYPTYResume {
        guard let delivered, delivered.role == .controller,
              let lease = delivered.controlLease, !lease.isEmpty else {
            return AirTTYPTYResume(
                ptySessionID: ptySessionID, resumeOffset: resumeOffset,
                attachIntent: .observe, controlLease: nil
            )
        }
        if let latest {
            guard latest.role == .controller, latest.controlLease == lease else {
                return AirTTYPTYResume(
                    ptySessionID: ptySessionID, resumeOffset: resumeOffset,
                    attachIntent: .observe, controlLease: nil
                )
            }
        }
        return AirTTYPTYResume(
            ptySessionID: ptySessionID, resumeOffset: resumeOffset,
            attachIntent: .auto, controlLease: lease
        )
    }
}
