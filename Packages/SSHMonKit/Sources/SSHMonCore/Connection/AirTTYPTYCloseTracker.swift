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

/// Control state a living session has already accepted. Nil fields are unconfirmed, not a stored lease.
public struct AirTTYConfirmedControl: Sendable, Equatable {
    public var delivered: AirTTYPTYControlState?
    public var latest: AirTTYPTYControlState?

    public init(delivered: AirTTYPTYControlState?, latest: AirTTYPTYControlState?) {
        self.delivered = delivered
        self.latest = latest
    }
}

/// Resume parameters for one caller-chosen target, plus the archive screen when that archive is this target.
public struct AirTTYResumeDecision: Sendable, Equatable {
    public var resume: AirTTYPTYResume
    /// Non-nil only when the archive's hosted PTY is the caller's target. Callers must not restore a nil screen.
    public var screen: TerminalCheckpoint?

    public init(resume: AirTTYPTYResume, screen: TerminalCheckpoint?) {
        self.resume = resume
        self.screen = screen
    }
}

extension AirTTYPTYControlState {
    /// Builds Clause 5 running-resume options from the session's own confirmed control.
    static func runningResumeOptions(
        ptySessionID: String,
        resumeOffset: UInt64,
        delivered: AirTTYPTYControlState?,
        latest: AirTTYPTYControlState?
    ) -> AirTTYPTYResume {
        resume(
            ptySessionID: ptySessionID,
            resumeOffset: resumeOffset,
            archive: nil,
            confirmed: AirTTYConfirmedControl(delivered: delivered, latest: latest)
        ).resume
    }

    /// The PTY a cold restore attaches, if any.
    /// A hosted archive PTY wins over `layoutPTY`. The layout PTY is used only when there is no archive.
    /// An in-process archive returns nil even when the layout names a PTY, so that pane stays history.
    public static func coldRestoreTarget(archive: TerminalCheckpoint?, layoutPTY: String?) -> String? {
        if let archive {
            guard let pty = archive.ptySessionID, case .explicit(let id) = CheckpointTarget(pty) else { return nil }
            return id
        }
        guard case .explicit(let id) = CheckpointTarget(layoutPTY) else { return nil }
        return id
    }

    /// Resume parameters for one caller-chosen target PTY.
    ///
    /// A checkpoint applies only when `CheckpointIdentity` accepts it as this target (same hosted PTY).
    /// A mismatch is `.observe` at `resumeOffset`, with no lease and no screen.
    /// `confirmed == nil` reads the lease from that matching archive (cold restore, never `claim_control`).
    /// A non-nil `confirmed` reads only the living session's control state, including when that state is still nil.
    ///
    /// Mac cold restore picks the target with `coldRestoreTarget`: the hosted archive PTY wins over the layout PTY.
    public static func resume(
        ptySessionID: String,
        resumeOffset: UInt64,
        archive: TerminalCheckpoint?,
        confirmed: AirTTYConfirmedControl?
    ) -> AirTTYResumeDecision {
        let screen = applicableArchive(archive, target: ptySessionID)
        let offset = screen?.streamOffset ?? resumeOffset
        let lease = confirmed.map { confirmedControllerLease(delivered: $0.delivered, latest: $0.latest) } ?? screen?.controlLease
        return AirTTYResumeDecision(resume: makeResume(ptySessionID: ptySessionID, resumeOffset: offset, confirmedControllerLease: lease), screen: screen)
    }

    private static func makeResume(
        ptySessionID: String,
        resumeOffset: UInt64,
        confirmedControllerLease: String?
    ) -> AirTTYPTYResume {
        if let lease = confirmedControllerLease, !lease.isEmpty {
            return AirTTYPTYResume(
                ptySessionID: ptySessionID, resumeOffset: resumeOffset,
                attachIntent: .auto, controlLease: lease
            )
        }
        return AirTTYPTYResume(
            ptySessionID: ptySessionID, resumeOffset: resumeOffset,
            attachIntent: .observe, controlLease: nil
        )
    }

    /// Same identity check the scope uses. A foreign or in-process archive does not apply to `target`.
    private static func applicableArchive(_ archive: TerminalCheckpoint?, target: String) -> TerminalCheckpoint? {
        guard let archive,
              let identity = CheckpointIdentity(
                account: archive.accountID, node: archive.hostNodeID, session: archive.sessionID,
                hosting: .localDaemon, pty: archive.ptySessionID, target: CheckpointTarget(target)
              ),
              identity.matches(.restore(AirTTYPTYResume(ptySessionID: target, resumeOffset: 0))) else { return nil }
        return archive
    }

    private static func confirmedControllerLease(
        delivered: AirTTYPTYControlState?,
        latest: AirTTYPTYControlState?
    ) -> String? {
        guard let delivered, delivered.role == .controller,
              let lease = delivered.controlLease, !lease.isEmpty else { return nil }
        if let latest {
            guard latest.role == .controller, latest.controlLease == lease else { return nil }
        }
        return lease
    }
}
