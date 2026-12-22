import Foundation

extension TerminalCheckpointAuthority {
    func eviction(_ file: CheckpointFile) -> CheckpointEviction? {
        lock.withLock {
            let key = file.identity
            guard let slot = slots[key.session], slot.file == file, slot.displayed.isEmpty,
                  quarantine[key.account] == nil, pending[key] == nil, let order = nextLocked() else { return nil }
            return CheckpointEviction(issuer: issuer, file: file, slot: slot.version,
                                      fence: fences[key] ?? 0, order: order)
        }
    }

    private func canEvictLocked(_ item: CheckpointEviction) -> Bool {
        let key = item.file.identity
        guard item.issuer == issuer, let slot = slots[key.session], slot.version == item.slot,
              slot.file == item.file, slot.displayed.isEmpty, pending[key] == nil,
              quarantine[key.account] == nil else { return false }
        return item.fence == fences[key, default: 0]
    }

    /// The transaction domain owns preparation, capacity and exact file verification. Only its
    /// bounded atomic marker switch runs here. A thrown error must mean no marker was installed.
    func commitSave(_ permit: AirTTYCheckpointSavePermit, file: CheckpointFile,
                    evicting: [CheckpointEviction] = [], switchMarker: () throws -> Void) throws {
        try lock.withLock {
            let grant = permit.grant
            let key = file.identity
            guard grant.operation == .save, key == grant.binding.identity, validLocked(grant),
                  file.version != grant.expected?.version,
                  evicting.allSatisfy({ $0.file.identity.session != key.session && canEvictLocked($0) }),
                  Set(evicting.map { $0.file.identity.session }).count == evicting.count,
                  let version = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            if let previous = grant.expected, previous.identity != key {
                guard sessions[grant.binding.serial]?.migrating == previous,
                      pending[previous.identity] == nil else { throw TerminalCheckpointStoreError.staleWrite }
            }
            grant.consumed = true
            try switchMarker()
            for item in evicting {
                fences[item.file.identity] = version
                slots[item.file.identity.session] = Slot(version: version)
            }
            var slot = slots[key.session] ?? Slot()
            let prior = slot.file?.identity
            slot.file = file
            // An empty slot can have bindings for different PTYs. Only the committed owner is visible.
            slot.displayed = slot.displayed.filter { sessions[$0]?.binding.identity == key }
            if let prior, prior != key {
                fences[prior] = version
                // The verified migration now owns the file it displays.
                slot.displayed.insert(grant.binding.serial)
            }
            slot.version = version
            slot.lastSave = grant.order
            slots[key.session] = slot
            sessions[grant.binding.serial]?.slot = version
            sessions[grant.binding.serial]?.migrating = nil
        }
    }

    /// nil denotes explicit forget without termination. Pass the actual immutable outcome for
    /// terminating forget, including natural exits that predate the request.
    func forget(_ binding: CheckpointBinding, outcome: TerminalCloseOutcome?, unreadable: CheckpointPhysicalVersion? = nil) -> CheckpointForgetDecision {
        let code: Int32?
        switch outcome {
        case .denied(let reason): return .finished(.denied(reason: reason))
        case .attachmentEndedWithoutConfirmedExit(let error):
            return .finished(.terminationUnconfirmed(error: error))
        case .targetChanged: return .finished(.targetChanged)
        case .confirmedHostExit(let status): code = status
        case nil: code = nil
        }
        return lock.withLock {
            guard let permit = beginLocked(binding, operation: .forget, exitCode: code, unreadable: unreadable) else {
                return .finished(.removalFailed(hostExitConfirmed: code != nil))
            }
            return .attempt(permit)
        }
    }

    func remove(_ binding: CheckpointBinding) -> AirTTYCheckpointRemovalPermit? {
        lock.withLock { beginLocked(binding, operation: .remove, exitCode: nil) }
    }

    func cleanCorrupt(_ read: CheckpointGrant, fallback: AirTTYTerminalOpenIntent) -> AirTTYCheckpointRemovalPermit? {
        lock.withLock {
            guard read.operation == .publish, validLocked(read), read.binding.identity.matches(fallback),
                  read.expected?.identity == read.binding.identity else { return nil }
            read.consumed = true
            return beginLocked(read.binding, operation: .corrupt(fallback), exitCode: nil)
        }
    }

    private func beginLocked(_ binding: CheckpointBinding, operation: CheckpointOperation,
                             exitCode: Int32?, unreadable: CheckpointPhysicalVersion? = nil) -> AirTTYCheckpointRemovalPermit? {
        let key = binding.identity
        guard let state = sessionLocked(binding), pending[key] == nil, let order = nextLocked() else { return nil }
        let slot = slots[key.session] ?? Slot()
        let owned = slot.file?.identity == key && state.slot == slot.version
        let request = CheckpointRemovalRequest(binding: binding, operation: operation,
                                               original: owned ? slot.file : nil, slot: slot.version,
                                               unreadable: slot.file == nil && state.slot == slot.version ? unreadable : nil, exitCode: exitCode, serial: order)
        if operation == .forget { endLocked(binding, at: order) }
        return attemptLocked(request, order: order)
    }

    private func attemptLocked(_ request: CheckpointRemovalRequest, order: UInt64) -> AirTTYCheckpointRemovalPermit {
        let key = request.binding.identity
        fences[key] = order
        let grant = CheckpointGrant(request.binding, fence: order, slot: request.slot,
                                    expected: request.original, operation: request.operation, order: order)
        let permit = AirTTYCheckpointRemovalPermit(grant: grant, request: request)
        pending[key] = permit
        return permit
    }

    /// Failed cold restores have no retry owner. A new open must verify the file again.
    func releaseCorruptAttempt(_ permit: AirTTYCheckpointRemovalPermit) {
        lock.withLock {
            let key = permit.request.binding.identity
            guard pending[key]?.grant === permit.grant else { return }
            pending[key] = nil
        }
    }

    func retry(_ failed: AirTTYCheckpointRemovalPermit) -> AirTTYCheckpointRemovalPermit? {
        let unchanged = failed.request.unreadable?.matchesCurrentFile() == true
        return lock.withLock {
            let binding = failed.request.binding
            guard liveLocked(binding.login), pending[binding.identity]?.grant === failed.grant,
                  failed.grant.consumed, let order = nextLocked() else { return nil }
            let old = failed.request
            if unchanged, let current = slots[binding.identity.session],
               current.file?.identity == binding.identity {
                let verified = CheckpointRemovalRequest(binding: binding, operation: old.operation,
                    original: current.file, slot: current.version, unreadable: nil,
                    exitCode: old.exitCode, serial: old.serial)
                return attemptLocked(verified, order: order)
            }
            return attemptLocked(old, order: order)
        }
    }

    private func activeLocked(_ permit: AirTTYCheckpointRemovalPermit) -> Bool {
        let key = permit.request.binding.identity
        return liveLocked(permit.request.binding.login) && pending[key]?.grant === permit.grant
            && !permit.grant.consumed && fences[key] == permit.grant.fence
    }

    /// Includes unreadable ownership and failures before the transaction can be staged.
    @discardableResult
    func failRemoval(_ permit: AirTTYCheckpointRemovalPermit) -> Bool {
        lock.withLock {
            guard activeLocked(permit), let order = nextLocked() else { return false }
            permit.grant.consumed = true
            fences[permit.request.binding.identity] = order
            return true
        }
    }

    /// A verified rescan after a failed removal can discover an external replacement or
    /// absence. Never transfer the failed request's deletion rights to this new slot.
    func reconcile(_ failed: AirTTYCheckpointRemovalPermit, verified: CheckpointFile?) -> Bool {
        lock.withLock {
            let request = failed.request
            let key = request.binding.identity
            let slot = slots[key.session] ?? Slot()
            guard liveLocked(request.binding.login), pending[key]?.grant === failed.grant,
                  failed.grant.consumed, slot.version == request.slot, slot.file == request.original,
                  verified != slot.file, verified == nil || verified?.identity.session == key.session,
                  let order = nextLocked() else { return false }
            slots[key.session] = Slot(version: order, file: verified)
            fences[key] = order
            return true
        }
    }

    /// observed == nil means verified absence, never an I/O or decoding failure.
    @discardableResult
    func commitRemoval(_ permit: AirTTYCheckpointRemovalPermit, observed: CheckpointFile?,
                       switchMarker: () throws -> Void) throws -> AirTTYTerminalStartPermit? {
        try lock.withLock {
            let request = permit.request
            let key = request.binding.identity
            guard activeLocked(permit), let order = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            let slot = slots[key.session] ?? Slot()
            permit.grant.consumed = true
            fences[key] = order
            if let original = request.original, original == observed, slot.version == request.slot,
               slot.file == original {
                try switchMarker()
                slots[key.session] = Slot(version: order)
            } else if observed != slot.file {
                // A stale ledger cannot certify absence or a change of owner. Reconcile first.
                throw TerminalCheckpointStoreError.staleWrite
            }
            pending[key] = nil
            if case .corrupt(let intent) = request.operation, request.original != nil,
               slots[key.session]?.version == order {
                return startLocked(request.binding, intent: intent)
            }
            return nil
        }
    }

    /// Logout has one synchronous cut even when no session has reached the Store.
    func revoke(_ login: CheckpointLogin) -> CheckpointCleanup? {
        lock.withLock {
            guard liveLocked(login), let order = nextLocked() else { return nil }
            accounts[login.account] = nil
            let cleanup = CheckpointCleanup(login: login, order: order)
            quarantine[login.account] = cleanup
            for entry in connections.values where entry.binding.login == login {
                connections[entry.binding.serial] = nil
            }
            for session in sessions.values where session.binding.login == login {
                endLocked(session.binding, at: order)
            }
            for key in pending.keys where key.account == login.account {
                pending[key] = nil
                fences[key] = order
            }
            for slot in slots.values {
                if let key = slot.file?.identity, key.account == login.account { fences[key] = order }
            }
            return cleanup
        }
    }

    /// A failed marker leaves the old account quarantined and the same cleanup retryable.
    func commitCleanup(_ cleanup: CheckpointCleanup, files: Set<UUID>, switchMarker: () throws -> Void) throws {
        try lock.withLock {
            let account = cleanup.login.account
            guard quarantine[account] == cleanup,
                  Set(slots.values.compactMap { slot -> UUID? in
                      guard let key = slot.file?.identity, key.account == account else { return nil }
                      return key.session
                  }) == files, let order = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            try switchMarker()
            for id in files { slots[id] = Slot(version: order) }
            quarantine[account] = nil
        }
    }
}
