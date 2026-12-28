import Foundation

/// Pure state machine for PTY wire offset correction, replay boundaries,
/// in-band output generation stamping, control arbitration state, and
/// multi-point data frame splitting (§1 rule 5, §2).
///
/// Offset and synthetic recovery rules match Go's `frame.OutputCursor`.
struct AirTTYPTYFrameSplitter: Sendable {
    static let maxOutputChunkBytes = AirTTYStreamBudget.maxOutputSegmentBytes
    static let maxPendingGenerationBoundaries = 64
    static let maxPendingGenerationSpanBytes: UInt64 = 4 * 1024 * 1024
    static let maxPendingSizeBoundaries = 64
    static let maxPendingSizeSpanBytes: UInt64 = 4 * 1024 * 1024

    private struct GenerationBoundary: Sendable, Equatable {
        let atOffset: UInt64
        let generation: UInt64
    }

    private struct SizeBoundary: Sendable, Equatable {
        let atOffset: UInt64
        let cols: Int
        let rows: Int
    }

    private(set) var offset: UInt64
    private(set) var recoveryBytes: Int = 0
    private(set) var activeReplayUntil: UInt64?
    /// Connection-minted monotonic replay leg counter (starts at 0, +1 on every `replayBoundary`).
    private(set) var replayLeg: UInt64 = 0
    /// Connection-minted monotonic role arbitration counter (starts at 1 for initialControl, +1 on actual role changes).
    private(set) var arbitrationEpoch: UInt64 = 1
    /// Connection-layer monotonic counter incremented whenever another controller is observed while `.observer`.
    private(set) var otherControllerObservedSeq: UInt64 = 0
    private(set) var controlState: AirTTYPTYControlState

    var hasObservedOtherController: Bool {
        (controlState.role == .observer && controlState.hasActiveController) || otherControllerObservedSeq > 0
    }
    private(set) var currentOutputGeneration: UInt64?
    private(set) var currentOutputSize: (cols: Int, rows: Int)?
    private var committedOutputGeneration: UInt64 = 0
    private var pendingGenerations: [GenerationBoundary] = []
    private var pendingGenerationIndex = 0
    private var pendingSizes: [SizeBoundary] = []
    private var pendingSizeIndex = 0
    private let initialShellGeneration: UInt64

    private var pendingGenerationCount: Int {
        pendingGenerations.count - pendingGenerationIndex
    }

    private var firstPendingGeneration: GenerationBoundary? {
        pendingGenerationIndex < pendingGenerations.count ? pendingGenerations[pendingGenerationIndex] : nil
    }

    private var lastPendingGeneration: GenerationBoundary? {
        pendingGenerationIndex < pendingGenerations.count ? pendingGenerations[pendingGenerations.count - 1] : nil
    }

    private var pendingSizeCount: Int {
        pendingSizes.count - pendingSizeIndex
    }

    private var firstPendingSize: SizeBoundary? {
        pendingSizeIndex < pendingSizes.count ? pendingSizes[pendingSizeIndex] : nil
    }

    private var lastPendingSize: SizeBoundary? {
        pendingSizeIndex < pendingSizes.count ? pendingSizes[pendingSizes.count - 1] : nil
    }

    init(session: AirTTYPTYSessionControlMessage) throws {
        guard session.shellGeneration > 0 else {
            throw AirTTYConnectionHTTP.protocolError("Invalid initial PTY shell generation")
        }
        guard session.replayUntil >= session.replayFrom else {
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY replay range")
        }
        offset = session.replayFrom
        activeReplayUntil = session.replayFrom < session.replayUntil ? session.replayUntil : nil
        controlState = session.control
        initialShellGeneration = session.shellGeneration
        _ = installControlState(session.control, isInitial: true)
    }

    /// Single owner for installing any connection-layer control state so `arbitrationEpoch`
    /// and irreversible `otherControllerObservedSeq` stay synchronized across initial attach,
    /// replay boundaries, presence updates, and control denials.
    private mutating func installControlState(
        _ next: AirTTYPTYControlState,
        isInitial: Bool = false
    ) -> AirTTYPTYControlState {
        if !isInitial && next.role != controlState.role {
            arbitrationEpoch &+= 1
        }
        var stamped = next
        stamped.arbitrationEpoch = isInitial ? 1 : arbitrationEpoch
        controlState = stamped
        if stamped.role == .observer && stamped.hasActiveController {
            otherControllerObservedSeq &+= 1
        }
        return stamped
    }

    mutating func applyOutputSize(_ message: AirTTYPTYOutputSizeControlMessage) throws -> [AirTTYTerminalEvent] {
        let cols = message.cols
        let rows = message.rows
        let atOffset = message.atOffset
        guard cols >= 2, cols <= Int(UInt16.max), rows >= 1, rows <= Int(UInt16.max) else {
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY output size dimensions")
        }
        guard atOffset >= offset else {
            throw AirTTYConnectionHTTP.protocolError("PTY output size offset regressed")
        }
        guard atOffset - offset <= Self.maxPendingSizeSpanBytes else {
            throw AirTTYConnectionHTTP.protocolError("PTY output size boundary span exceeded")
        }
        if let last = lastPendingSize {
            guard atOffset >= last.atOffset else {
                throw AirTTYConnectionHTTP.protocolError("PTY output size boundary regressed")
            }
            if atOffset == last.atOffset {
                pendingSizes[pendingSizes.count - 1] = SizeBoundary(atOffset: atOffset, cols: cols, rows: rows)
            } else {
                guard pendingSizeCount < Self.maxPendingSizeBoundaries else {
                    throw AirTTYConnectionHTTP.protocolError("Too many pending PTY output size boundaries")
                }
                pendingSizes.append(SizeBoundary(atOffset: atOffset, cols: cols, rows: rows))
            }
            return []
        }
        if atOffset == offset {
            currentOutputSize = (cols, rows)
            return [.outputSize(cols: cols, rows: rows, atOffset: atOffset)]
        }
        pendingSizes.append(SizeBoundary(atOffset: atOffset, cols: cols, rows: rows))
        return []
    }

    mutating func applyOutputGeneration(_ message: AirTTYPTYOutputGenerationControlMessage) throws {
        let generation = message.shellGeneration
        let atOffset = message.atOffset
        guard generation > 0 else {
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY output shell generation")
        }
        guard atOffset >= offset else {
            throw AirTTYConnectionHTTP.protocolError("PTY output generation offset regressed")
        }
        guard atOffset - offset <= Self.maxPendingGenerationSpanBytes else {
            throw AirTTYConnectionHTTP.protocolError("PTY output generation boundary span exceeded")
        }
        if let last = lastPendingGeneration {
            guard atOffset >= last.atOffset else {
                throw AirTTYConnectionHTTP.protocolError("PTY output generation boundary regressed")
            }
            guard generation >= last.generation else {
                throw AirTTYConnectionHTTP.protocolError("PTY output shell generation regressed")
            }
            if atOffset == last.atOffset {
                pendingGenerations[pendingGenerations.count - 1] = GenerationBoundary(
                    atOffset: atOffset, generation: generation
                )
            } else {
                guard pendingGenerationCount < Self.maxPendingGenerationBoundaries else {
                    throw AirTTYConnectionHTTP.protocolError("Too many pending PTY output generation boundaries")
                }
                pendingGenerations.append(GenerationBoundary(atOffset: atOffset, generation: generation))
            }
            return
        }
        guard generation >= committedOutputGeneration else {
            throw AirTTYConnectionHTTP.protocolError("PTY output shell generation regressed")
        }
        if atOffset == offset {
            committedOutputGeneration = generation
            currentOutputGeneration = generation
        } else {
            pendingGenerations.append(GenerationBoundary(atOffset: atOffset, generation: generation))
        }
    }

    mutating func applyOverflowReset(baseOffset: UInt64, recoveryBytes: Int) throws -> [AirTTYTerminalEvent] {
        guard recoveryBytes >= 0 else {
            throw AirTTYConnectionHTTP.protocolError("Missing or invalid PTY overflow metadata")
        }
        var events: [AirTTYTerminalEvent] = []
        if baseOffset > offset {
            offset = baseOffset
            advancePendingGenerations()
            events.append(.streamGap(resumeAt: baseOffset))
            if let until = activeReplayUntil, offset >= until {
                activeReplayUntil = nil
                events.append(.replayEnded(at: offset))
            }
        }
        // Every accepted overflow reset unconditionally invalidates authoritative output size
        // and clears all pending boundaries (mirroring `applyReplayBoundary`) so a pipelined future
        // `outputSize` cannot trigger a false regression error against the post-overflow `outputSize(atOffset: baseOffset)`.
        pendingSizes.removeAll(keepingCapacity: true)
        pendingSizeIndex = 0
        currentOutputSize = nil
        self.recoveryBytes = recoveryBytes
        return events
    }

    mutating func applyReplayBoundary(
        _ message: AirTTYPTYReplayBoundaryControlMessage
    ) throws -> [AirTTYTerminalEvent] {
        guard message.shellGeneration > 0 else {
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY replay boundary shell generation")
        }
        guard message.currentOffset >= offset else {
            throw AirTTYConnectionHTTP.protocolError("PTY replay boundary regressed")
        }
        // Clear old-link unconsumed synthetic recovery skip and pending future boundaries.
        replayLeg &+= 1
        recoveryBytes = 0
        pendingGenerations.removeAll(keepingCapacity: true)
        pendingGenerationIndex = 0
        currentOutputGeneration = nil
        pendingSizes.removeAll(keepingCapacity: true)
        pendingSizeIndex = 0
        currentOutputSize = nil

        let stampedControl = installControlState(message.control)

        let hasReplay = message.currentOffset > offset
        // Emit `.replayLegChanged` BEFORE `.controlChanged` so replay gating closes before role transitions.
        var events: [AirTTYTerminalEvent] = [
            .replayLegChanged(leg: replayLeg, inReplay: hasReplay),
            .controlChanged(stampedControl)
        ]
        // Supersede any previously active replay without fabricating a completion event.
        if !hasReplay {
            activeReplayUntil = nil
            events.append(.replayEnded(at: offset))
        } else {
            activeReplayUntil = message.currentOffset
        }
        return events
    }

    func applyRoute(_ route: AirTTYRoute) -> [AirTTYTerminalEvent] {
        // Plain route updates must not clear leftover synthetic recoveryBytes.
        [.routeChanged(route)]
    }

    mutating func applyPresenceUpdate(_ payload: AirTTYPTYControlPayload) throws -> [AirTTYTerminalEvent] {
        guard let rawRole = payload.yourRole,
              let role = AirTTYPTYControlState.Role(rawValue: rawRole),
              let writeMode = payload.writeMode,
              writeMode == "exclusive" || writeMode == "shared" else {
            throw AirTTYConnectionHTTP.protocolError("Missing or invalid PTY presence control state")
        }
        let lease: String?
        if let rawLease = payload.controlLease {
            guard !rawLease.isEmpty, role == .controller else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY presence controlLease")
            }
            lease = rawLease
        } else {
            lease = nil
        }
        let deviceName = payload.controllerDeviceName.flatMap { $0.isEmpty ? nil : $0 }
        let controllerID = payload.controllerID.flatMap { $0 == 0 ? nil : $0 }
        let next = installControlState(AirTTYPTYControlState(
            role: role,
            writeMode: writeMode,
            controllerDeviceName: deviceName,
            controlLease: lease,
            controllerID: controllerID
        ))
        return [.controlChanged(next)]
    }

    mutating func applyControlDenied(_ payload: AirTTYPTYControlPayload) throws -> [AirTTYTerminalEvent] {
        if payload.controlLease != nil {
            throw AirTTYConnectionHTTP.protocolError("Unexpected PTY controlLease on control_denied")
        }
        let reason = payload.reason ?? ""
        var events: [AirTTYTerminalEvent] = []
        if payload.yourRole != nil || payload.writeMode != nil
            || payload.controllerDeviceName != nil || payload.controllerID != nil {
            let role: AirTTYPTYControlState.Role
            if let rawRole = payload.yourRole {
                guard let parsed = AirTTYPTYControlState.Role(rawValue: rawRole) else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid PTY control_denied role")
                }
                role = parsed
            } else {
                role = controlState.role
            }
            let writeMode: String
            if let mode = payload.writeMode {
                guard mode == "exclusive" || mode == "shared" else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid PTY control_denied write mode")
                }
                writeMode = mode
            } else {
                writeMode = controlState.writeMode
            }
            let hasControllerUpdate = payload.controllerDeviceName != nil
                || payload.controllerID != nil
                || payload.writeMode != nil
            let deviceName: String?
            let controllerID: UInt64?
            if hasControllerUpdate {
                deviceName = payload.controllerDeviceName.flatMap { $0.isEmpty ? nil : $0 }
                controllerID = payload.controllerID.flatMap { $0 == 0 ? nil : $0 }
            } else {
                deviceName = controlState.controllerDeviceName
                controllerID = controlState.controllerID
            }
            let lease: String? = role == .controller ? controlState.controlLease : nil
            let updated = AirTTYPTYControlState(
                role: role,
                writeMode: writeMode,
                controllerDeviceName: deviceName,
                controlLease: lease,
                controllerID: controllerID
            )
            if updated != controlState || updated.controllerID != controlState.controllerID {
                events.append(.controlChanged(installControlState(updated)))
            }
        }
        events.append(.controlDenied(reason: reason, kind: .write))
        return events
    }

    mutating func splitData(_ payload: Data) throws -> [AirTTYTerminalEvent] {
        guard !payload.isEmpty else { return [] }
        let totalSynthetic = min(recoveryBytes, payload.count)
        let totalReal = payload.count - totalSynthetic
        if totalReal > 0 {
            guard !offset.addingReportingOverflow(UInt64(totalReal)).overflow else {
                throw AirTTYConnectionHTTP.protocolError("PTY output offset overflow")
            }
        }

        var events: [AirTTYTerminalEvent] = []
        var index = payload.startIndex
        while index < payload.endIndex {
            drainReadyOutputSizes(into: &events)
            guard currentOutputSize != nil else {
                throw AirTTYConnectionHTTP.protocolError("PTY output arrived before outputSize")
            }

            if recoveryBytes > 0 {
                let count = min(recoveryBytes, payload.endIndex - index, Self.maxOutputChunkBytes)
                let chunk = Data(payload[index..<(index + count)])
                index += count
                recoveryBytes -= count
                let generation = currentOutputGeneration ?? initialShellGeneration
                events.append(.output(AirTTYTerminalOutput(
                    bytes: chunk, kind: .synthetic, offsets: offset..<offset, shellGeneration: generation
                )))
                continue
            }

            advancePendingGenerations()
            guard let generation = currentOutputGeneration else {
                throw AirTTYConnectionHTTP.protocolError("PTY output arrived before outputGeneration")
            }

            var limit = min(payload.endIndex - index, Self.maxOutputChunkBytes)
            let kind: AirTTYTerminalOutput.Kind
            if let until = activeReplayUntil, offset < until {
                kind = .replay
                let toReplayEnd = until - offset
                if toReplayEnd < UInt64(limit) { limit = Int(toReplayEnd) }
            } else {
                kind = .live
            }
            if let nextBoundary = firstPendingGeneration {
                let toGenBoundary = nextBoundary.atOffset - offset
                if toGenBoundary < UInt64(limit) { limit = Int(toGenBoundary) }
            }
            if let nextSize = firstPendingSize {
                let toSizeBoundary = nextSize.atOffset - offset
                if toSizeBoundary < UInt64(limit) { limit = Int(toSizeBoundary) }
            }

            let nextOffset = offset + UInt64(limit)
            let chunk = Data(payload[index..<(index + limit)])
            let range = offset..<nextOffset
            index += limit
            offset = nextOffset
            events.append(.output(AirTTYTerminalOutput(
                bytes: chunk, kind: kind, offsets: range, shellGeneration: generation
            )))

            if let until = activeReplayUntil, offset == until {
                activeReplayUntil = nil
                events.append(.replayEnded(at: until))
            }
            drainReadyOutputSizes(into: &events)
        }
        return events
    }

    private mutating func drainReadyOutputSizes(into events: inout [AirTTYTerminalEvent]) {
        while pendingSizeIndex < pendingSizes.count,
              pendingSizes[pendingSizeIndex].atOffset <= offset {
            let boundary = pendingSizes[pendingSizeIndex]
            currentOutputSize = (boundary.cols, boundary.rows)
            events.append(.outputSize(cols: boundary.cols, rows: boundary.rows, atOffset: boundary.atOffset))
            pendingSizeIndex += 1
        }
        compactPendingSizes()
    }

    private mutating func compactPendingSizes() {
        if pendingSizeIndex == pendingSizes.count {
            pendingSizes.removeAll(keepingCapacity: true)
            pendingSizeIndex = 0
        } else if pendingSizeIndex >= 32 && pendingSizeIndex * 2 >= pendingSizes.count {
            pendingSizes.removeFirst(pendingSizeIndex)
            pendingSizeIndex = 0
        }
    }

    private mutating func advancePendingGenerations() {
        while pendingGenerationIndex < pendingGenerations.count,
              pendingGenerations[pendingGenerationIndex].atOffset <= offset {
            let boundary = pendingGenerations[pendingGenerationIndex]
            committedOutputGeneration = boundary.generation
            currentOutputGeneration = boundary.generation
            pendingGenerationIndex += 1
        }
        if pendingGenerationIndex == pendingGenerations.count {
            pendingGenerations.removeAll(keepingCapacity: true)
            pendingGenerationIndex = 0
        } else if pendingGenerationIndex >= 32 && pendingGenerationIndex * 2 >= pendingGenerations.count {
            pendingGenerations.removeFirst(pendingGenerationIndex)
            pendingGenerationIndex = 0
        }
    }
}
