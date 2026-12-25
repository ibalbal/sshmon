import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointServerTests: XCTestCase {
    private func sample(_ server: String?, account: String = "a", pty: String? = "p") -> TerminalCheckpoint {
        TerminalCheckpoint(sessionID: UUID(), ptySessionID: pty, streamOffset: 0, shellGeneration: nil,
                           accountID: account, hostNodeID: "node", serverID: server, cols: 80, rows: 24,
                           state: Data([1]), title: "test", workingDirectory: nil, savedAt: Date())
    }

    private func binding(_ value: TerminalCheckpoint, in store: TerminalCheckpointStore) throws -> CheckpointBinding {
        let login = try XCTUnwrap(store.signIn(account: value.accountID))
        let access = try XCTUnwrap(store.access(for: .init(login: login, hostNodeID: value.hostNodeID,
                                                           serverID: value.serverID, policy: .persist)))
        return try XCTUnwrap(store.authority.bind(access, session: value.sessionID,
            hosting: value.ptySessionID == nil ? .inProcess : .localDaemon,
            pty: value.ptySessionID, target: .unspecified, scope: .owner))
    }

    func testCheckpointWithoutServerFieldOmitsKey() throws {
        let old = sample(nil)
        let header = try old.header()
        XCTAssertEqual(Array(header[8..<10]), [0, 3])
        let fields = try PropertyListSerialization.propertyList(from: Data(header.dropFirst(14)), format: nil)
        XCTAssertNil(try XCTUnwrap(fields as? [String: Any])["serverID"])
        XCTAssertEqual(try TerminalCheckpoint.decode(header + old.state, sessionID: old.sessionID), old)
    }

    func testCommittedFilesWithoutActiveBindingsAndServerProvenance() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let value = sample("web")
        let binding = try binding(value, in: store)
        let wrong = TerminalCheckpoint(sessionID: value.sessionID, ptySessionID: value.ptySessionID,
            streamOffset: 0, shellGeneration: nil, accountID: value.accountID, hostNodeID: value.hostNodeID,
            serverID: "db", cols: 80, rows: 24, state: Data([1]), title: "test", workingDirectory: nil, savedAt: Date())
        do {
            try await store.save(wrong, using: XCTUnwrap(store.authority.issueSave(binding)))
            XCTFail("archive was relabeled")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }
        try await store.save(value, using: XCTUnwrap(store.authority.issueSave(binding)))
        store.authority.end(binding)
        let reads = try await store.all(for: binding.login)
        let ref = TerminalCheckpointRef(try XCTUnwrap(reads.first?.checkpoint))
        XCTAssertEqual(ref.key, .hosted(accountID: "a", hostNodeID: "node", ptySessionID: "p"))
        XCTAssertEqual(ref.serverID, "web")
        try await store.removeAll(accountID: "a", serverID: "web")
        let remaining = try await store.all(for: binding.login)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testScopedRemovalRevokesEvenUncommittedBindingsAcrossStores() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let second = TerminalCheckpointStore(directory: dir)
        let deleted = [sample("web"), sample("web", pty: nil)]
        let kept = [sample(nil), sample("db"), sample("web", account: "b")]
        for value in deleted + kept {
            let owner = try binding(value, in: store)
            try await store.save(value, using: XCTUnwrap(store.authority.issueSave(owner)))
        }
        let late = sample("web")
        let owner = try binding(late, in: store)
        let permit = try XCTUnwrap(store.authority.issueSave(owner))
        try await second.removeAll(accountID: "a", serverID: "web")
        XCTAssertNil(store.authority.issueSave(owner))
        do {
            try await store.save(late, using: permit)
            XCTFail("revoked write succeeded")
        } catch let error as TerminalCheckpointStoreError { XCTAssertEqual(error, .staleWrite) }
        for account in ["a", "b"] {
            let login = try XCTUnwrap(store.signIn(account: account))
            let actual = try await store.all(for: login).map { try XCTUnwrap($0.checkpoint) }
            XCTAssertEqual(Set(actual.map(\.sessionID)), Set(kept.filter { $0.accountID == account }.map(\.sessionID)))
        }
    }

    func testRemovalWhileWriteIsStaged() async throws {
        let staged = DemandLatch()
        let resume = DemandLatch()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            staged.signal()
            await resume.wait(count: 1)
        })
        let value = sample("web")
        let owner = try binding(value, in: store)
        let permit = try XCTUnwrap(store.authority.issueSave(owner))
        let write = Task { try await store.save(value, using: permit) }
        await staged.wait(count: 1)
        try await store.removeAll(accountID: "a", serverID: "web")
        resume.signal()
        do {
            try await write.value
            XCTFail("staged save recreated history")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }
        let files = try await store.all(for: owner.login)
        XCTAssertTrue(files.isEmpty)
    }

    func testDiskFailureKeepsBatchRetryableAndWritersRevoked() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let failing = TerminalCheckpointStore(directory: dir, step: { step in
            if case .victim(1) = step { throw POSIXError(.EIO) }
        })
        let values = [sample("web"), sample("web", pty: nil)]
        let owners = try values.map { try binding($0, in: store) }
        for (value, owner) in zip(values, owners) {
            try await store.save(value, using: XCTUnwrap(store.authority.issueSave(owner)))
        }
        do {
            try await failing.removeAll(accountID: "a", serverID: "web")
            XCTFail("failed delete reported success")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EIO)
        }
        let retained = try await store.all(for: owners[0].login)
        XCTAssertEqual(retained.count, 2)
        for owner in owners { XCTAssertNil(store.authority.issueSave(owner)) }
        try await store.removeAll(accountID: "a", serverID: "web")
        let after = try await store.all(for: owners[0].login)
        XCTAssertTrue(after.isEmpty)
    }

    func testPeriodicAndExplicitSavesCannotRecreateRemovedArchive() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let login = try XCTUnwrap(store.signIn(account: "a"))
        let context = TerminalCheckpointContext(login: login, hostNodeID: "node", serverID: "web", policy: .persist)
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(id: UUID(), transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context, hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: TerminalSize(cols: 80, rows: 24), scheduler: scheduler, framePublishInterval: .zero)
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "p")))
        await demand.wait(count: 2)
        await transport.inject(.output(makeOutputSegment("A", at: 0)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        await core.saveCheckpoint()
        let before = try await store.all(for: login)
        XCTAssertEqual(before.first?.checkpoint?.serverID, "web")
        await transport.inject(.output(makeOutputSegment("B", at: 1)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        XCTAssertGreaterThan(scheduler.pendingTimerCount, 0)
        try await store.removeAll(accountID: "a", serverID: "web")
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(31))
        await core.saveCheckpoint()
        let after = try await store.all(for: login)
        XCTAssertTrue(after.isEmpty)
        XCTAssertNil(before.first?.checkpoint)
    }
}
