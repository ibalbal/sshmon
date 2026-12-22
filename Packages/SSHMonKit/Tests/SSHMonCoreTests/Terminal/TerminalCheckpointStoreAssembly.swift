import Foundation
import XCTest
@testable import SSHMonCore

// Fixture-only credentials for the pre-F2/F4 suites. No credential-free production save or delete.
extension TerminalCheckpointStore {
    nonisolated func fixtureAccess(_ account: String, _ node: String) throws -> AirTTYCheckpointAccess {
        guard let login = authority.signIn(account: account),
              let access = authority.access(.init(login: login, hostNodeID: node, policy: .persist))
        else { throw TerminalCheckpointStoreError.staleWrite }
        return access
    }

    nonisolated func fixtureBinding(_ value: TerminalCheckpoint) throws -> CheckpointBinding {
        let access = try fixtureAccess(value.accountID, value.hostNodeID)
        guard let binding = authority.bind(access, session: value.sessionID,
                                           hosting: value.ptySessionID == nil ? .inProcess : .localDaemon,
                                           pty: value.ptySessionID, target: .unspecified, scope: .owner)
        else { throw TerminalCheckpointStoreError.invalidCheckpoint }
        authority.releaseDisplay(binding)
        return binding
    }

    func save(_ value: TerminalCheckpoint) async throws {
        _ = try value.header()
        guard let permit = authority.issueSave(try fixtureBinding(value)) else { throw TerminalCheckpointStoreError.staleWrite }
        try await save(value, using: permit)
    }

    func all() async -> [TerminalCheckpoint] {
        do {
            return try coordinator.view(io: io) { _ in
                try coordinator.catalog.values.sorted(by: TerminalCheckpointCoordinator.Entry.older).reversed()
                    .compactMap { try coordinator.read($0) }
            }
        } catch { return [] }
    }

    func load(sessionID: UUID) async -> TerminalCheckpoint? {
        await all().first { $0.sessionID == sessionID }
    }

    nonisolated func issueSaveTicket(sessionID: UUID, accountID: String, hostNodeID: String? = nil,
                                     eligibilityEpoch: UInt64) -> AirTTYCheckpointSavePermit? {
        let key = authority.lock.withLock { authority.slots[sessionID]?.file?.identity }
        let node = hostNodeID ?? key?.node ?? "node-1"
        let pty: String?
        switch key?.host {
        case .managed(let id): pty = id
        case .inProcess: pty = nil
        case nil: pty = "netd-1"
        }
        do {
            let access = try fixtureAccess(accountID, node)
            guard let binding = authority.bind(access, session: sessionID, hosting: pty == nil ? .inProcess : .localDaemon,
                                               pty: pty, target: .unspecified, scope: .owner) else { return nil }
            authority.releaseDisplay(binding)
            return authority.issueSave(binding)
        } catch { return nil }
    }

    nonisolated func isTicketValid(_ ticket: AirTTYCheckpointSavePermit?) -> Bool {
        ticket.map(authority.isCurrent) ?? false
    }

    func commit(_ cp: TerminalCheckpoint, ticket: AirTTYCheckpointSavePermit?,
                isStillEligible: @escaping @Sendable () -> Bool) async -> TerminalCheckpointCommitOutcome {
        guard let ticket, isStillEligible() else { return .stale }
        do {
            try await save(cp, using: ticket)
            return .committed(savedAt: cp.savedAt)
        } catch TerminalCheckpointStoreError.staleWrite { return .stale }
        catch { return .failed(.io) }
    }

    func removeCheckingFailure(sessionID: UUID) async -> Bool {
        let pair = authority.lock.withLock {
            let key = authority.slots[sessionID]?.file?.identity
            let active = authority.sessions.values.first { state in
                state.binding.identity.session == sessionID && (key == nil || state.binding.identity == key)
            }
            return (active?.binding, key.flatMap { authority.pending[$0] })
        }
        do {
            let binding: CheckpointBinding
            if let active = pair.0 { binding = active }
            else if let cp = await load(sessionID: sessionID) { binding = try fixtureBinding(cp) }
            else { return true }
            guard let permit = pair.1.flatMap(authority.retry) ?? authority.remove(binding) else { return false }
            try await remove(sessionID: sessionID, using: permit)
            return true
        } catch { return false }
    }

    func remove(sessionID: UUID) async {
        let ok = await removeCheckingFailure(sessionID: sessionID)
        XCTAssertTrue(ok)
    }

    func removeAll(accountID: String) async {
        do {
            guard let login = authority.signIn(account: accountID) else {
                throw TerminalCheckpointStoreError.staleWrite
            }
            try await removeAll(for: login)
        }
        catch { XCTFail("Account cleanup failed: \(error)") }
    }

    func setDisplayed(_ id: UUID, _ displayed: Bool) async {
        let bindings = authority.lock.withLock { authority.sessions.values.map(\.binding).filter { $0.identity.session == id } }
        if !displayed {
            for binding in bindings { authority.releaseDisplay(binding) }
            return
        }
        do {
            guard let cp = await load(sessionID: id) else { return XCTFail("no checkpoint") }
            let binding = try fixtureBinding(cp)
            let file = try XCTUnwrap(authority.lock.withLock { authority.slots[id]?.file })
            let grant = try XCTUnwrap(authority.issueRead(binding, file: file, display: true))
            XCTAssertTrue(authority.protectDisplay(grant))
        } catch { XCTFail("Display failed: \(error)") }
    }

    func fixtureRemoveIfMatching(sessionID: UUID, expectedSavedAt: Date, expectedState: Data,
                                 expectedAccountID: String, expectedHostNodeID: String) async throws {
        guard let value = await load(sessionID: sessionID), value.accountID == expectedAccountID,
              value.hostNodeID == expectedHostNodeID, value.savedAt == expectedSavedAt,
              value.state == expectedState, let pty = value.ptySessionID else { return }
        let owner = try fixtureBinding(value)
        let file = try XCTUnwrap(authority.lock.withLock { authority.slots[sessionID]?.file })
        let grant = try XCTUnwrap(authority.issueRead(owner, file: file))
        let intent = AirTTYTerminalOpenIntent.restore(.init(ptySessionID: pty, resumeOffset: 0))
        let permit = try XCTUnwrap(authority.cleanCorrupt(grant, fallback: intent))
        let start = try removeCorrupt(using: permit)
        XCTAssertNotNil(start)
    }
}
