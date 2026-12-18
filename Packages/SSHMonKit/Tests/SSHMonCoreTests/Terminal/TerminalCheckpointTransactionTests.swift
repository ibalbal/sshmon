import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalCheckpointTransactionTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func sample(_ id: UUID = UUID(), _ pty: String = "A", bytes: Int = 512,
                        account: String = "acct", node: String = "node") -> TerminalCheckpoint {
        TerminalCheckpoint(sessionID: id, ptySessionID: pty, streamOffset: 44, shellGeneration: 1,
                           accountID: account, hostNodeID: node, cols: 80, rows: 24,
                           state: Data(repeating: 17, count: bytes), title: "t", workingDirectory: nil,
                           savedAt: Date(timeIntervalSince1970: 123))
    }

    func testD01SilentShortWrite() async throws {
        let dir = try root()
        let a = sample()
        let store = TerminalCheckpointStore(directory: dir)
        try await store.save(a)
        let short = TerminalCheckpointStore(directory: dir, writeState: { try $0.write(contentsOf: $1.dropLast()) })
        do { try await short.save(sample(a.sessionID, bytes: 777)); XCTFail("short write committed") }
        catch { XCTAssertFalse(error is CancellationError) }
        let loaded = await store.load(sessionID: a.sessionID)
        XCTAssertTrue(loaded == a)
    }

    func testA04ForeignPTYCannotReplace() async throws {
        let dir = try root()
        let a = sample()
        let store = TerminalCheckpointStore(directory: dir)
        try await store.save(a)
        do { try await store.save(sample(a.sessionID, "B")); XCTFail("foreign PTY committed") }
        catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
        let loaded = await store.load(sessionID: a.sessionID)
        XCTAssertTrue(loaded == a)
    }

    func testD15PreserveUnknownBackup() throws {
        let dir = try root()
        let file = dir.appendingPathComponent(".evict-bak.\(UUID().uuidString).tmp")
        let checkpoint = sample()
        let bytes = try checkpoint.header() + checkpoint.state
        try bytes.write(to: file)
        _ = TerminalCheckpointStore(directory: dir)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
}

extension TerminalCheckpointTransactionTests {
    private struct SetUp {
        let dir: URL
        let old: [TerminalCheckpoint]
        let capacity: Int
        let next: TerminalCheckpoint
    }

    private func seed(replace: Bool = true) async throws -> SetUp {
        let dir = try root()
        let store = TerminalCheckpointStore(directory: dir)
        let old = (0..<4).map { _ in sample() }
        for cp in old { try await store.save(cp) }
        let header = try old[0].header().count
        let size = header + 512
        let next = sample(replace ? old[3].sessionID : UUID(), bytes: 3 * size + 64 - header)
        return SetUp(dir: dir, old: old, capacity: size * 4, next: next)
    }

    private func check(_ store: TerminalCheckpointStore, _ dir: URL, _ expected: [TerminalCheckpoint]) async throws {
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "checkpoint" }
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), Set(expected.map { $0.sessionID.uuidString + ".checkpoint" }))
        let access = try store.fixtureAccess("acct", "node")
        let listed = try await store.all(using: access).compactMap(\.checkpoint)
        XCTAssertEqual(Set(listed.map(\.sessionID)), Set(expected.map(\.sessionID)))
        var total = 0
        for cp in expected {
            let raw = try Data(contentsOf: dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint"))
            let bytes = try cp.header() + cp.state
            total += bytes.count
            XCTAssertEqual(SHA256.hash(data: raw), SHA256.hash(data: bytes))
            let loaded = try await store.load(sessionID: cp.sessionID, using: access)
            XCTAssertEqual(loaded?.checkpoint, cp)
        }
        let ledger = try store.coordinator.view(io: store.io) { _ in
            store.coordinator.catalog.values.reduce(0) { $0 + $1.bytes }
        }
        XCTAssertEqual(ledger, total)
    }

    private func reject(_ store: TerminalCheckpointStore, _ cp: TerminalCheckpoint) async {
        do { try await store.save(cp); XCTFail("unexpected commit") }
        catch { XCTAssertFalse(error is CancellationError) }
    }

    func testD01ToD06D11PrepareApplyAndMarkerFailures() async throws {
        let f = try await seed()
        for failure in [CheckpointStep.stageSync, .backup(0), .backup(2), .intent, .prepared,
                        .replace, .victim(1), .victim(2), .marker] {
            let store = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
                if $0 == failure { throw POSIXError($0 == .stageSync ? .ENOSPC : .EIO) }
            })
            await reject(store, f.next)
            try await check(store, f.dir, f.old)
        }
    }

    private func interrupted(_ f: SetUp, at failure: CheckpointStep) async throws {
        let store = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
            if $0 == .marker || $0 == failure { throw POSIXError(.EIO) }
        })
        await reject(store, f.next)
        let access = try store.fixtureAccess("acct", "node")
        do { _ = try await store.all(using: access); XCTFail("failed recovery published all") }
        catch { XCTAssertTrue(error is POSIXError) }
        do { _ = try await store.load(sessionID: f.next.sessionID, using: access); XCTFail("failed recovery published load") }
        catch { XCTAssertTrue(error is POSIXError) }
        let journal = f.dir.appendingPathComponent(".airtty-transaction")
        for cp in f.old {
            let data = try Data(contentsOf: journal.appendingPathComponent(cp.sessionID.uuidString + ".old"))
            XCTAssertEqual(data, try cp.header() + cp.state)
        }
    }

    func testD07ToD09D13RepeatedRecovery() async throws {
        for point in [CheckpointStep.rollback(1), .rollback(0), .discardTarget, .recovered] {
            let f = try await seed(replace: point != .discardTarget)
            try await interrupted(f, at: point)
            try await check(TerminalCheckpointStore(directory: f.dir), f.dir, f.old)
        }
    }

    func testD14QuarantineUnprovableIntent() async throws {
        for mode in 0..<3 {
            let f = try await seed()
            try await interrupted(f, at: .rollback(0))
            let journal = f.dir.appendingPathComponent(".airtty-transaction")
            let first = journal.appendingPathComponent(f.old[0].sessionID.uuidString + ".old")
            switch mode {
            case 0: try FileManager.default.removeItem(at: first)
            case 1: try Data([0]).write(to: journal.appendingPathComponent("intent"))
            default: try Data([0]).write(to: first)
            }
            let store = TerminalCheckpointStore(directory: f.dir)
            let access = try store.fixtureAccess("acct", "node")
            do { _ = try await store.all(using: access); XCTFail("uncertain view") }
            catch { XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path)) }
            await reject(store, sample())
            let survivor = journal.appendingPathComponent(f.old[1].sessionID.uuidString + ".old")
            XCTAssertEqual(try Data(contentsOf: survivor), try f.old[1].header() + f.old[1].state)
        }
    }

    func testD12D26CommittedInterruption() async throws {
        for point in [CheckpointStep.afterMarker, .cleanup] {
            let f = try await seed()
            let store = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
                if $0 == point { throw POSIXError(.EIO) }
            })
            try await store.save(f.next)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent(".airtty-transaction/committed").path))
            try await check(TerminalCheckpointStore(directory: f.dir), f.dir, [f.next])
        }
    }

    func testD19D20DisplayOrDeletionAfterPlan() async throws {
        for display in [true, false] {
            let f = try await seed()
            let other = TerminalCheckpointStore(directory: f.dir)
            let owner = try other.fixtureBinding(f.old[0])
            let auth = other.authority
            let file = try XCTUnwrap(auth.lock.withLock { auth.slots[owner.identity.session]?.file })
            let grant = try XCTUnwrap(auth.issueRead(owner, file: file, display: true))
            let writer = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
                guard $0 == .marker else { return }
                if display { XCTAssertTrue(auth.protectDisplay(grant)) }
                else { XCTAssertNotNil(auth.remove(owner)) }
            })
            await reject(writer, f.next)
            if !display {
                let removal = try XCTUnwrap(auth.lock.withLock { auth.pending[owner.identity] })
                XCTAssertTrue(auth.failRemoval(removal))
                let retry = try XCTUnwrap(auth.retry(removal))
                try await other.remove(sessionID: f.old[0].sessionID, using: retry)
                try await check(other, f.dir, Array(f.old.dropFirst()))
            } else { try await check(other, f.dir, f.old) }
        }
    }

    func testD23ConvergenceFailureAndRecovery() async throws {
        let f = try await seed()
        let store = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity / 2, step: {
            if $0 == .victim(1) { throw POSIXError(.ENOSPC) }
        })
        try await check(store, f.dir, f.old)
        try await check(TerminalCheckpointStore(directory: f.dir, capacity: f.capacity / 2),
                        f.dir, Array(f.old.suffix(2)))
    }

    func testD24ProtectionDuringPreparation() async throws {
        let f = try await seed()
        let writer = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
            guard $0 == .marker else { return }
            let journal = f.dir.appendingPathComponent(".airtty-transaction")
            let paths = try FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil)
            XCTAssertEqual(paths.count, 6)
            for url in paths + [journal, f.dir.appendingPathComponent(f.next.sessionID.uuidString + ".checkpoint")] {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                XCTAssertEqual(attrs[.posixPermissions] as? Int, url == journal ? 0o700 : 0o600)
                XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
                #if os(iOS)
                XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
                #endif
            }
        })
        try await writer.save(f.next)
        try await check(writer, f.dir, [f.next])
    }
}

extension TerminalCheckpointTransactionTests {
    #if os(macOS)
    func testD18ProcessLeaseAndTakeover() async throws {
        let dir = try root()
        func probe() throws -> Int32 {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            task.arguments = ["-e", "open(my $d, '<', $ARGV[0]) or die $!; exit(flock($d,6) ? 0 : 9)", dir.path]
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        }
        let a = sample()
        do {
            let owner = TerminalCheckpointStore(directory: dir)
            try await owner.save(a)
            XCTAssertEqual(try probe(), 9)
            try await check(owner, dir, [a])
        }
        XCTAssertEqual(try probe(), 0)
        try await check(TerminalCheckpointStore(directory: dir), dir, [a])
    }
    #endif

    func testD22StableTieAndReadDoesNotRefresh() async throws {
        let f = try await seed()
        let sorted = f.old.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        for cp in sorted {
            let path = f.dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 500)], ofItemAtPath: path.path)
        }
        let store = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity)
        let original = await store.load(sessionID: sorted[0].sessionID)
        XCTAssertEqual(original, sorted[0])
        let new = sample()
        try await store.save(new)
        try await check(store, f.dir, Array(sorted.dropFirst()) + [new])
    }

    func testD25DeleteAndCorruptCleanupRevokedAtMarker() async throws {
        for corrupt in [false, true] {
            let dir = try root()
            let store = TerminalCheckpointStore(directory: dir)
            let cp = sample()
            try await store.save(cp)
            let access = try store.fixtureAccess("acct", "node")
            let auth = store.authority
            let owner = try store.fixtureBinding(cp)
            let permit: AirTTYCheckpointRemovalPermit
            if corrupt {
                let file = try XCTUnwrap(auth.lock.withLock { auth.slots[cp.sessionID]?.file })
                let grant = try XCTUnwrap(auth.issueRead(owner, file: file))
                permit = try XCTUnwrap(auth.cleanCorrupt(grant, fallback: .restore(.init(ptySessionID: "A", resumeOffset: 0))))
            } else { permit = try XCTUnwrap(auth.remove(owner)) }
            let writer = TerminalCheckpointStore(directory: dir, step: {
                if $0 == .marker { XCTAssertNotNil(auth.revoke(access)) }
            })
            do {
                if corrupt { _ = try await writer.removeCorrupt(using: permit) }
                else { try await writer.remove(sessionID: cp.sessionID, using: permit) }
                XCTFail("stale delete")
            }
            catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
            let bytes = try Data(contentsOf: dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint"))
            XCTAssertEqual(bytes, try cp.header() + cp.state)
            try await store.removeAll(accountID: "acct", using: access)
            try await check(store, dir, [])
        }
    }

    func testA01ToA05A17ExactTargetReplacementAndForget() async throws {
        let dir = try root()
        let store = TerminalCheckpointStore(directory: dir)
        let a = sample()
        let b = sample(a.sessionID, "B")
        let auth = store.authority
        let owner = try store.fixtureBinding(a)
        try await store.save(a, using: XCTUnwrap(auth.issueSave(owner)))
        let late = try XCTUnwrap(auth.issueSave(owner))
        let access = try store.fixtureAccess("acct", "node")
        for target in ["", "  "] {
            XCTAssertNil(auth.bind(access, session: a.sessionID, hosting: .localDaemon, pty: "A",
                                   target: CheckpointTarget(target), scope: .owner))
        }
        let other = try store.fixtureBinding(b)
        guard case .attempt(let deletion) = auth.forget(other, outcome: nil) else { return XCTFail() }
        try await store.remove(sessionID: a.sessionID, using: deletion)
        XCTAssertTrue(auth.isCurrent(late))
        try await check(store, dir, [a])
        let next = try XCTUnwrap(auth.attached(owner, hosting: .localDaemon, pty: "B", scope: .owner, replacedSession: true))
        try await store.save(b, using: XCTUnwrap(auth.issueSave(next)))
        do { try await store.save(a, using: late); XCTFail("resurrected") }
        catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
        try await check(store, dir, [b])
    }

    func testA06A07A08A12A14ConflictingAndRecreatedSlots() async throws {
        for foreign in [sample(account: "else"), sample(node: "else")] {
            let dir = try root()
            let store = TerminalCheckpointStore(directory: dir)
            let auth = store.authority
            let cp = sample(foreign.sessionID)
            let old = try store.fixtureBinding(cp)
            let late = try XCTUnwrap(auth.issueSave(old))
            try await store.save(foreign)
            guard case .attempt(let removal) = auth.forget(old, outcome: nil) else { return XCTFail() }
            try await store.remove(sessionID: cp.sessionID, using: removal)
            XCTAssertFalse(auth.isCurrent(late))
            let wrong = try await store.all(using: store.fixtureAccess("acct", "node"))
            XCTAssertTrue(wrong.isEmpty)
            let fresh = try store.fixtureBinding(foreign)
            try await store.remove(sessionID: cp.sessionID, using: XCTUnwrap(auth.remove(fresh)))
            try await store.save(foreign)
            guard case .attempt(let stale) = auth.forget(fresh, outcome: nil) else { return XCTFail() }
            try await store.remove(sessionID: cp.sessionID, using: stale)
            let bytes = try Data(contentsOf: dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint"))
            XCTAssertEqual(bytes, try foreign.header() + foreign.state)
            let absent = sample()
            let pending = try store.fixtureBinding(absent)
            let queued = try XCTUnwrap(auth.issueSave(pending))
            guard case .attempt(let forget) = auth.forget(pending, outcome: nil) else { return XCTFail() }
            try await store.remove(sessionID: absent.sessionID, using: forget)
            do { try await store.save(absent, using: queued); XCTFail("late save") }
            catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
        }
    }

    func testA09A10A11A13FailedRetriesAndChangedFile() async throws {
        for replace in [true, false] {
            let dir = try root()
            let store = TerminalCheckpointStore(directory: dir)
            let cp = sample()
            try await store.save(cp)
            let auth = store.authority
            let owner = try store.fixtureBinding(cp)
            let file = dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint")
            let bad = TerminalCheckpointStore(directory: dir, removeFile: { _ in throw POSIXError(.EACCES) })
            guard case .attempt(let first) = auth.forget(owner, outcome: .confirmedHostExit(exitCode: 12)) else { return XCTFail() }
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            do { try await store.remove(sessionID: cp.sessionID, using: first); XCTFail("unreadable") }
            catch { XCTAssertEqual(first.request.failure, .removalFailed(hostExitConfirmed: true)) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let second = try XCTUnwrap(auth.retry(first))
            do { try await bad.remove(sessionID: cp.sessionID, using: second); XCTFail("EACCES") }
            catch { XCTAssertEqual((error as? POSIXError)?.code, .EACCES) }
            await reject(store, cp)
            let changed = sample(cp.sessionID, bytes: 700)
            if replace { try (changed.header() + changed.state).write(to: file, options: .atomic) }
            let reopened = TerminalCheckpointStore(directory: dir)
            let final = try XCTUnwrap(auth.retry(second))
            try await reopened.remove(sessionID: cp.sessionID, using: final)
            try await check(store, dir, replace ? [changed] : [])
        }
    }

    func testA15A25LogoutFailureIsolationAndRetry() async throws {
        let dir = try root()
        let cp = sample()
        let other = sample(account: "else")
        let store = TerminalCheckpointStore(directory: dir)
        try await store.save(cp)
        try await store.save(other)
        let access = try store.fixtureAccess("acct", "node")
        let read = try await store.load(sessionID: cp.sessionID, using: access)
        XCTAssertEqual(read?.checkpoint, cp)
        let writer = try XCTUnwrap(store.authority.issueSave(store.fixtureBinding(cp)))
        let failing = TerminalCheckpointStore(directory: dir, step: {
            if $0 == .marker { throw POSIXError(.EIO) }
        })
        do { try await failing.removeAll(accountID: "acct", using: access); XCTFail("cleanup succeeded") }
        catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        XCTAssertNil(read?.checkpoint)
        XCTAssertFalse(store.authority.isCurrent(writer))
        XCTAssertNil(store.authority.signIn(account: "acct"))
        try await store.removeAll(accountID: "acct", using: access)
        let fresh = try store.fixtureAccess("acct", "node")
        let empty = try await store.all(using: fresh)
        XCTAssertTrue(empty.isEmpty)
        let survivor = try await store.load(sessionID: other.sessionID, using: store.fixtureAccess("else", "node"))
        XCTAssertEqual(survivor?.checkpoint, other)
    }
}

extension TerminalCheckpointTransactionTests {
    func testD10ReadersDuringApplyAndRollback() async throws {
        for point in [CheckpointStep.victim(0), .victim(2), .rollback(1)] {
            let f = try await seed()
            let reader = TerminalCheckpointStore(directory: f.dir)
            let access = try reader.fixtureAccess("acct", "node")
            let paused = TestAsyncGate()
            let resume = DispatchSemaphore(value: 0)
            let writer = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: { step in
                if step == point {
                    if reader.coordinator.disk.try() {
                        reader.coordinator.disk.unlock()
                        XCTFail("view was not serialized")
                    }
                    paused.signal()
                    if resume.wait(timeout: .now() + 10) != .success { throw POSIXError(.ETIMEDOUT) }
                }
                if step == .marker { throw POSIXError(.EIO) }
            })
            let operation = Task.detached { try await writer.save(f.next) }
            await paused.wait()
            let launched = TestAsyncGate()
            let concurrent = Task.detached {
                launched.signal()
                return try await reader.all(using: access).compactMap(\.checkpoint)
            }
            await launched.wait()
            resume.signal()
            do { try await operation.value; XCTFail("unexpected commit") }
            catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
            let observed = try await concurrent.value
            XCTAssertEqual(Set(observed.map(\.sessionID)), Set(f.old.map(\.sessionID)))
            try await check(reader, f.dir, f.old)
        }
    }

    func testD20A18EndAtFinalMarker() async throws {
        let f = try await seed()
        let reader = TerminalCheckpointStore(directory: f.dir)
        let owner = try reader.fixtureBinding(f.next)
        let permit = try XCTUnwrap(reader.authority.issueSave(owner))
        let writer = TerminalCheckpointStore(directory: f.dir, capacity: f.capacity, step: {
            if $0 == .marker { reader.authority.end(owner) }
        })
        do { try await writer.save(f.next, using: permit); XCTFail("ended owner committed") }
        catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
        try await check(reader, f.dir, f.old)
    }

    func testD25A25RestartCleanupCannotExpandToReplacement() async throws {
        let dir = try root()
        let cp = sample()
        do {
            let store = TerminalCheckpointStore(directory: dir)
            try await store.save(cp)
            let access = try store.fixtureAccess("acct", "node")
            let failing = TerminalCheckpointStore(directory: dir, step: {
                if $0 == .marker { throw POSIXError(.EIO) }
            })
            do { try await failing.removeAll(accountID: "acct", using: access); XCTFail("cleanup succeeded") }
            catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO) }
        }
        let path = dir.appendingPathComponent(cp.sessionID.uuidString + ".checkpoint")
        let changed = sample(cp.sessionID, bytes: 600)
        let bytes = try changed.header() + changed.state
        try bytes.write(to: path, options: .atomic)
        let reopened = TerminalCheckpointStore(directory: dir)
        let access = try reopened.fixtureAccess("acct", "node")
        let hidden = try await reopened.all(using: access)
        XCTAssertTrue(hidden.isEmpty)
        do { try await reopened.removeAll(accountID: "acct", using: access); XCTFail("deleted replacement") }
        catch { XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite) }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }
}
