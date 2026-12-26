import Foundation

/// Identity installed with the displayed frame. Permission itself belongs to delivered.
struct WriteAdmissionStamp: Sendable, Equatable {
    var handleID: String?
    var attachEpoch: UInt64 = 0
    var sessionID: String?
    var writableGeneration: UInt64?
    var generationEpoch: UInt64 = 0
    var permissionEpoch: UInt64 = 0
    var online = false
    var inReplay = false
    var connectionEpoch: UInt64 = 0
    /// Connection-minted replay leg carried verbatim from `.attached` (0) and `.replayLegChanged`.
    var replayLeg: UInt64 = 0

    var attachmentStamp: AttachmentIdentityStamp? {
        guard online, let sessionID, let generation = writableGeneration else { return nil }
        return AttachmentIdentityStamp(
            attachEpoch: attachEpoch,
            handleID: handleID,
            sessionID: sessionID,
            generation: generation,
            generationEpoch: generationEpoch
        )
    }
}

struct AttachmentIdentityStamp: Sendable, Equatable {
    let attachEpoch: UInt64
    let handleID: String?
    let sessionID: String
    let generation: UInt64
    let generationEpoch: UInt64
}

struct TerminalControlTarget: Sendable, Equatable {
    let sessionID: String
    let generation: UInt64
    let attachEpoch: UInt64
    let generationEpoch: UInt64
    let connectionEpoch: UInt64
    let replayLeg: UInt64
}

struct TerminalControlAdmission: Sendable, Equatable {
    let target: TerminalControlTarget
    let role: AirTTYPTYControlState.Role
    let arbitrationEpoch: UInt64
}

struct WriteAdmission: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case user, reply(generation: UInt64?), delivery, resize(controllerArbitrationEpoch: UInt64?)
    }

    let kind: Kind
    let stamp: WriteAdmissionStamp

    var sessionID: String? { stamp.sessionID }
    var generation: UInt64? { stamp.writableGeneration }
    var attachmentStamp: AttachmentIdentityStamp? { stamp.attachmentStamp }
    var immediateSessionID: String? {
        switch kind {
        case .reply, .delivery: sessionID
        case .user, .resize: nil
        }
    }
}

struct WriteAdmissionSnapshot: Sendable, Equatable {
    let isOpen: Bool
    let current: WriteAdmissionStamp
    let writable: Bool
    let role: AirTTYPTYControlState.Role?
    let arbitrationEpoch: UInt64

    var permitsUnboundReservation: Bool { isOpen && current.attachEpoch == 0 }

    func capture(_ kind: WriteAdmission.Kind, from stamp: WriteAdmissionStamp) -> WriteAdmission? {
        let admission = WriteAdmission(kind: kind, stamp: stamp)
        return validate(admission) == nil ? admission : nil
    }

    var currentAttachmentStamp: AttachmentIdentityStamp? { current.attachmentStamp }

    func captureAttachmentIdentity(from stamp: WriteAdmissionStamp) -> AttachmentIdentityStamp? {
        guard let candidate = stamp.attachmentStamp, matchesAttachmentIdentity(candidate) else { return nil }
        return candidate
    }

    func matchesAttachmentIdentity(_ identity: AttachmentIdentityStamp) -> Bool {
        guard isOpen, let current = current.attachmentStamp else { return false }
        return current == identity
    }

    /// A nil rejection means valid. Only Connection decides how to queue offline input.
    func validate(_ admission: WriteAdmission) -> TerminalDeliveryRejection? {
        guard isOpen else { return .closed }
        let stamp = admission.stamp
        guard stamp.attachEpoch == current.attachEpoch, stamp.handleID == current.handleID,
              current.sessionID != nil, stamp.sessionID == current.sessionID else { return .notAttached }
        switch admission.kind {
        case .user:
            break
        case .reply, .delivery:
            guard stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch else { return .notAttached }
        case .resize(let requiredControllerEpoch):
            guard !stamp.inReplay, !current.inReplay, stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch,
                  stamp.replayLeg == current.replayLeg else { return .notAttached }
            if let requiredControllerEpoch {
                guard role == .controller, arbitrationEpoch == requiredControllerEpoch else { return .notWritable }
            }
        }
        guard stamp.generationEpoch == current.generationEpoch,
              stamp.writableGeneration == current.writableGeneration,
              let generation = current.writableGeneration else { return .staleGeneration }
        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
        return nil
    }
}

struct ResizeAdmissionState: Sendable, Equatable {
    let isTerminated: Bool
    let isHistoryOnly: Bool
    let parsed: WriteAdmissionStamp
    let parsedRole: AirTTYPTYControlState.Role?
    let parsedArbitrationEpoch: UInt64
    let deliveredAttachEpoch: UInt64
    let deliveredWritable: Bool
    let deliveredRole: AirTTYPTYControlState.Role?
    let deliveredArbitrationEpoch: UInt64
    let deliveredPermissionEpoch: UInt64
    let latestLocalLayoutSize: TerminalSize
    let localLayoutRevision: UInt64
    let lastSubmittedResizeRevision: UInt64
    let deliveredSnapshot: WriteAdmissionSnapshot
}
