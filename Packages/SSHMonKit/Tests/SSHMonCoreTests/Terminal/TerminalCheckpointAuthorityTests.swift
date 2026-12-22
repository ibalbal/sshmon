import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalCheckpointAuthorityTests: XCTestCase {
    typealias Authority = TerminalCheckpointAuthority
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let id = UUID()
    lazy var authority = Authority.shared(for: directory)

    func access(_ account: String = "account", node: String = "node",
                policy: TerminalCheckpointContext.Policy = .persist,
                using other: Authority? = nil) throws -> AirTTYCheckpointAccess {
        let a = other ?? authority
        let login = try XCTUnwrap(a.signIn(account: account))
        return try XCTUnwrap(a.access(.init(login: login, hostNodeID: node, policy: policy)))
    }

    func bind(_ pty: String = "A", as explicit: AirTTYCheckpointAccess? = nil,
              using other: Authority? = nil) throws -> CheckpointBinding {
        let a = other ?? authority
        let credential = try explicit ?? access(using: a)
        return try XCTUnwrap(a.bind(credential, session: id, hosting: .localDaemon, pty: pty,
                                    target: .unspecified, scope: .owner))
    }

    @discardableResult
    func save(_ binding: CheckpointBinding) throws -> CheckpointFile {
        let permit = try XCTUnwrap(authority.issueSave(binding))
        let file = CheckpointFile(identity: binding.identity, version: UUID())
        try authority.commitSave(permit, file: file) {}
        return file
    }

    func forget(_ binding: CheckpointBinding, exit: Int32? = nil) throws -> AirTTYCheckpointRemovalPermit {
        switch authority.forget(binding, outcome: exit.map { .confirmedHostExit(exitCode: $0) }) {
        case .attempt(let permit): return permit
        case .finished(let result):
            XCTFail("Unexpected decision \(result)")
            throw TerminalCheckpointStoreError.staleWrite
        }
    }

    func testA01A02InvalidTargetCannotAcquireSave() throws {
        let owner = try bind()
        let current = try XCTUnwrap(authority.issueSave(owner))
        for target in ["", "  \n"] {
            XCTAssertNil(authority.bind(try access(), session: id, hosting: .localDaemon, pty: "A",
                                        target: CheckpointTarget(target), scope: .owner))
            XCTAssertNil(authority.bind(try access(), session: id, hosting: .localDaemon, pty: target,
                                        target: .unspecified, scope: .owner))
        }
        XCTAssertTrue(authority.isCurrent(current))
    }

    func testA03A04A05A17SlotConflictAndBothReplacementOrders() throws {
        let a = try bind()
        let first = try save(a)
        let b = try bind("B")
        XCTAssertNil(authority.issueSave(b))
        let wrong = try forget(b)
        try authority.commitRemoval(wrong, observed: first) { XCTFail("deleted A") }
        let late = try XCTUnwrap(authority.issueSave(a))
        let replacement = try XCTUnwrap(authority.attached(a, hosting: .localDaemon, pty: "B",
                                                           scope: .owner, replacedSession: true))
        XCTAssertThrowsError(try authority.commitSave(late, file: .init(identity: a.identity, version: UUID())) {
            XCTFail("late A committed")
        })
        let second = try save(replacement)
        XCTAssertNotNil(authority.issueRead(replacement, file: second))
        XCTAssertNil(authority.issueSave(try bind()))
    }

    func testA06A07ForeignForgetPreservesOtherOwner() throws {
        for other in [try access("other"), try access(node: "other")] {
            let a = try bind()
            let late = try XCTUnwrap(authority.issueSave(a))
            let b = try bind(as: other)
            let file = try save(b)
            let valid = try XCTUnwrap(authority.issueSave(b))
            try authority.commitRemoval(try forget(a), observed: file) { XCTFail("deleted foreign slot") }
            XCTAssertFalse(authority.isCurrent(late))
            XCTAssertTrue(authority.isCurrent(valid))
            try authority.commitRemoval(try forget(b), observed: file) {}
        }
    }

    func testA08OldCoreCannotDeleteRecreatedFile() throws {
        let old = try bind()
        let first = try save(old)
        try authority.commitRemoval(try XCTUnwrap(authority.remove(old)), observed: first) {}
        XCTAssertNotNil(authority.issueSave(old))
        let fresh = try bind()
        let second = try save(fresh)
        try authority.commitRemoval(try forget(old), observed: second) { XCTFail("deleted new incarnation") }
        XCTAssertNotNil(authority.issueRead(fresh, file: second))
    }

    func testA09A10A13A21FailureRetryOnlyOriginalAndConfirmedExit() throws {
        let owner = try bind()
        let file = try save(owner)
        let publicWriter = try bind()
        let late = try XCTUnwrap(authority.issueSave(publicWriter))
        let first = try forget(owner, exit: 17)
        XCTAssertTrue(authority.failRemoval(first))
        XCTAssertEqual(first.request.failure, .removalFailed(hostExitConfirmed: true))
        XCTAssertNil(authority.issueSave(publicWriter))
        let second = try XCTUnwrap(authority.retry(first))
        XCTAssertThrowsError(try authority.commitRemoval(second, observed: file) { throw CocoaError(.fileWriteNoPermission) })
        XCTAssertNil(authority.retry(first))
        XCTAssertNil(authority.issueSave(publicWriter))
        let third = try XCTUnwrap(authority.retry(second))
        XCTAssertGreaterThan(second.grant.fence, first.grant.fence)
        XCTAssertGreaterThan(third.grant.fence, second.grant.fence)
        XCTAssertEqual(third.request.exitCode, 17)
        XCTAssertEqual(third.request.original, file)
        var writes = 0
        try authority.commitRemoval(third, observed: file) { writes += 1 }
        XCTAssertEqual(writes, 1)
        XCTAssertNil(authority.retry(third))
        XCTAssertFalse(authority.isCurrent(late))
        XCTAssertNil(authority.issueSave(owner))
        XCTAssertNotNil(authority.issueSave(publicWriter))
    }

    func testA11ReplacementCannotBeDeletedByRetry() throws {
        let a = try bind()
        let first = try save(a)
        let failed = try forget(a)
        XCTAssertTrue(authority.failRemoval(failed))
        let retry = try XCTUnwrap(authority.retry(failed))
        let changed = CheckpointFile(identity: first.identity, version: UUID())
        XCTAssertThrowsError(try authority.commitRemoval(retry, observed: changed) { XCTFail("deleted replacement") })
        XCTAssertNil(authority.issueSave(try bind()))
        XCTAssertTrue(authority.reconcile(retry, verified: changed))
        let final = try XCTUnwrap(authority.retry(retry))
        try authority.commitRemoval(final, observed: changed) { XCTFail("deleted new version") }
        XCTAssertNotNil(authority.issueRead(try bind(), file: changed))
    }

    func testA12A18ForgetOrReleaseWithoutDisk() throws {
        let a = try bind()
        let writer = try bind()
        let late = try XCTUnwrap(authority.issueSave(writer))
        try authority.commitRemoval(try forget(a), observed: nil) { XCTFail("missing") }
        XCTAssertFalse(authority.isCurrent(late))
        let beforeEnd = try XCTUnwrap(authority.issueSave(writer))
        authority.end(writer)
        XCTAssertFalse(authority.isCurrent(beforeEnd))
    }

    func testA14HostingAndScope() throws {
        let credential = try access()
        for host in [TerminalHosting.unknown, .peerDaemon(nodeID: "wrong"), .localDaemon] {
            XCTAssertNil(authority.bind(credential, session: id, hosting: host, pty: nil,
                                        target: .unspecified, scope: .owner))
        }
        XCTAssertNil(authority.bind(credential, session: id, hosting: .localDaemon, pty: "A",
                                    target: .explicit("B"), scope: .owner))
        XCTAssertNil(authority.bind(credential, session: id, hosting: .inProcess, pty: nil,
                                    target: .unspecified, scope: .guest))
        let local = try XCTUnwrap(authority.bind(credential, session: id, hosting: .inProcess, pty: nil,
                                                 target: .unspecified, scope: .owner))
        let file = try save(local)
        let sensitive = try access(policy: .doNotPersist(.sensitive))
        let reader = try XCTUnwrap(authority.bind(sensitive, session: id, hosting: .inProcess, pty: nil,
                                                  target: .unspecified, scope: nil))
        XCTAssertNil(authority.issueSave(reader))
        XCTAssertNotNil(authority.issueRead(reader, file: file))
    }

    func testA15A19A20A25RevokeQuarantineAndRelogin() throws {
        let original = try access()
        let a = try bind(as: original)
        let file = try save(a)
        let writer = try XCTUnwrap(authority.issueSave(a))
        let other = try bind(as: access("other"))
        let noFile = try XCTUnwrap(authority.bind(original, session: UUID(), hosting: .localDaemon,
                                                  pty: "C", target: .unspecified, scope: .owner))
        let cleanup = try XCTUnwrap(authority.revoke(original.login))
        XCTAssertThrowsError(try authority.commitCleanup(cleanup, files: [id]) { throw CocoaError(.fileWriteNoPermission) })
        XCTAssertNil(authority.signIn(account: original.login.account))
        XCTAssertFalse(authority.isCurrent(noFile))
        XCTAssertTrue(authority.isCurrent(other))
        try authority.commitCleanup(cleanup, files: [id]) {}
        let fresh = try access()
        XCTAssertNotEqual(original.login, fresh.login)
        XCTAssertFalse(authority.isCurrent(writer))
        XCTAssertNil(authority.issueSave(a))
        XCTAssertNil(authority.issueRead(a, file: file))
        XCTAssertNil(authority.access(original.context))
        XCTAssertNotNil(authority.issueSave(try bind(as: fresh)))
    }

    func testA16OwnerGuestOwner() throws {
        let owner = try bind()
        let old = try XCTUnwrap(authority.issueSave(owner))
        XCTAssertNil(authority.attached(owner, hosting: .localDaemon, pty: "A", scope: .guest, replacedSession: false))
        XCTAssertNotNil(authority.issueSave(try bind()))
        XCTAssertFalse(authority.isCurrent(old))
        XCTAssertNil(authority.issueSave(owner))
    }

    func testA22DeniedAndUnknownPreserveEligibility() throws {
        let a = try bind()
        let current = try XCTUnwrap(authority.issueSave(a))
        let cases: [(TerminalCloseOutcome, TerminalForgetOutcome)] = [
            (.denied(reason: "owner"), .denied(reason: "owner")),
            (.attachmentEndedWithoutConfirmedExit(error: nil), .terminationUnconfirmed(error: nil)),
            (.targetChanged, .targetChanged)
        ]
        for (outcome, expected) in cases {
            guard case .finished(let result) = authority.forget(a, outcome: outcome) else { return XCTFail() }
            XCTAssertEqual(result, expected)
            XCTAssertTrue(authority.isCurrent(current))
            XCTAssertNotNil(authority.issueSave(a))
        }
    }

    func testA23DirectoryAlias() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let alias = directory.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
        let other = Authority.shared(for: alias)
        XCTAssertTrue(other === authority)
        let a = try bind()
        let late = try XCTUnwrap(authority.issueSave(a))
        try save(a)
        XCTAssertFalse(other.isCurrent(late))
        try fm.removeItem(at: directory)
    }

    func testA24IssuerAndOrderBoundary() throws {
        let dir = directory.appendingPathComponent("rebuilt")
        let old: AirTTYCheckpointSavePermit = try {
            let a = Authority.shared(for: dir)
            return try XCTUnwrap(a.issueSave(bind(using: a)))
        }()
        let rebuilt = Authority.shared(for: dir)
        XCTAssertNotEqual(rebuilt.issuer, old.grant.binding.login.issuer)
        XCTAssertFalse(rebuilt.isCurrent(old))
        let binding = try bind()
        let permit = try XCTUnwrap(authority.issueSave(binding))
        let file = CheckpointFile(identity: binding.identity, version: UUID())
        try authority.commitSave(permit, file: file) {}
        XCTAssertThrowsError(try authority.commitSave(permit, file: file) { XCTFail("replayed") })
        #if DEBUG
        let edge = Authority.nearExhaustion(remaining: 3)
        let last = try bind(using: edge)
        let final = try XCTUnwrap(edge.issueSave(last))
        XCTAssertEqual(final.grant.order, .max)
        XCTAssertNil(edge.issueSave(last))
        XCTAssertFalse(edge.isCurrent(final))
        #endif
    }
}

extension TerminalCheckpointAuthorityTests {
    @MainActor
    func testA15RevokeReadDisplayAndStartIncludingNoFile() throws {
        let login = try access()
        let a = try bind(as: login)
        let file = try save(a)
        let publication = try XCTUnwrap(authority.issueRead(a, file: file))
        let display = try XCTUnwrap(authority.issueRead(a, file: file, display: true))
        let intent = AirTTYTerminalOpenIntent.restore(.init(ptySessionID: "A", resumeOffset: 1))
        let start = try XCTUnwrap(authority.issueStart(a, intent: intent))
        let connection = try XCTUnwrap(authority.connection(login: login.login, intent: .new))
        let plain = try XCTUnwrap(authority.issueStart(connection))
        XCTAssertNotNil(authority.revoke(login.login))
        XCTAssertFalse(authority.publish(publication) { XCTFail("stale publication") })
        XCTAssertFalse(authority.protectDisplay(display))
        XCTAssertEqual(start.commit(intent) { XCTFail("opened") }, .revoked)
        XCTAssertEqual(plain.commit(.new) { XCTFail("opened") }, .revoked)
        XCTAssertFalse(authority.isCurrent(connection))
    }

    func testA10CorruptRemovalDerivesOnlyBoundFallback() throws {
        let a = try bind()
        let file = try save(a)
        let read = try XCTUnwrap(authority.issueRead(a, file: file))
        let intent = AirTTYTerminalOpenIntent.restore(.init(ptySessionID: "A", resumeOffset: 0))
        XCTAssertNil(authority.cleanCorrupt(read, fallback: .new))
        let removal = try XCTUnwrap(authority.cleanCorrupt(read, fallback: intent))
        XCTAssertNil(authority.issueStart(a, intent: intent))
        let fallback = try XCTUnwrap(authority.commitRemoval(removal, observed: file) {})
        XCTAssertEqual(fallback.commit(.new) { XCTFail("wrong intent") }, .revoked)
        XCTAssertEqual(fallback.commit(intent) {}, .started)
        XCTAssertEqual(fallback.commit(intent) { XCTFail("replay") }, .revoked)
    }

    func testA20SaveJoinAndEvictionRevalidateTogether() throws {
        let a = try bind()
        let file = try save(a)
        XCTAssertNil(authority.eviction(file))
        authority.releaseDisplay(a)
        let victim = try XCTUnwrap(authority.eviction(file))
        let other = try XCTUnwrap(authority.bind(access(), session: UUID(), hosting: .localDaemon,
                                                 pty: "C", target: .unspecified, scope: .owner))
        let permit = try XCTUnwrap(authority.issueSave(other))
        let new = CheckpointFile(identity: other.identity, version: UUID())
        XCTAssertTrue(authority.join(permit, binding: other, snapshot: 1, requested: 1) {})
        XCTAssertFalse(authority.join(permit, binding: other, snapshot: 1, requested: 2) { XCTFail("merged") })
        let display = try XCTUnwrap(authority.issueRead(a, file: file, display: true))
        XCTAssertTrue(authority.protectDisplay(display))
        XCTAssertThrowsError(try authority.commitSave(permit, file: new, evicting: [victim]) { XCTFail("evicted") })
        authority.releaseDisplay(a)
        let fresh = try XCTUnwrap(authority.issueSave(other))
        try authority.commitSave(fresh, file: new, evicting: [victim]) {}
        XCTAssertNil(authority.issueRead(a, file: file))
        XCTAssertFalse(authority.join(permit, binding: other, snapshot: 1, requested: 1) { XCTFail("merged stale") })
    }
}
