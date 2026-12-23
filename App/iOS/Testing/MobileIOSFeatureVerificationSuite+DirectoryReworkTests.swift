#if DEBUG
import Foundation
import SSHMonCore

extension MobileIOSFeatureVerificationSuite {
    static func runDirectoryReworkChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await checkAsync("06D R1 local SSH tabs remain searchable and focusable without Mesh") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            let first = try await f.seed(nil)
            first.title = "Local Build"
            let second = try await f.seed(nil)
            await f.store.refreshRecoveryEntries()
            let snapshot = f.store.recoverySnapshot
            guard f.store.verifiedAccountID == nil, snapshot.activeEntries.count == 2,
                  snapshot.historyEntries.isEmpty, f.store.selectedSessionID == second.id,
                  snapshot.searchableEntries(matching: " build ").map(\.openSessionID) == [first.id],
                  let entry = snapshot.searchableEntries(matching: "Local").first,
                  entry.row.actions == [.focus, .closeDisplay],
                  await f.store.recover(entry.id) == first.id, f.store.activeSession === first,
                  f.store.isPresentingWorkspace, f.store.sessions.count == 2,
                  f.service.openedPTYRequests.isEmpty else { throw TestFailure("Local SSH tabs lost without Mesh") }
        }
        await checkAsync("06D R1 ended local SSH tab can be forgotten without a Mesh login") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            let transport = FakeTerminalPTYTransport()
            let tab = try await f.seed(nil, transport: transport)
            await transport.inject(.ended(exitCode: 0, error: nil))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "local tab ended") {
                if case .ended = tab.state.link { return true }
                return false
            }
            guard let ended = f.store.recoverySnapshot.historyEntries.first, ended.row.actions.contains(.forgetHistory),
                  let target = f.store.managementTarget(ended),
                  await f.store.manage(.forgetHistory, target: target) == .forgotten,
                  f.store.sessions.isEmpty, f.store.recoverySnapshot.entries.isEmpty else {
                throw TestFailure("Ended local tab presented an unusable forget action")
            }
        }
        for archivedPTY in ["build", "other"] {
            await checkAsync("06D R1 unknown archive on terminate, read recovers with \(archivedPTY)") {
                let f = try DirectoryFixture()
                defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
                f.peers = [f.peer("mac", online: true)]
                try await f.host("build")
                await f.store.activateVerifiedAccount(f.trust)
                let saved = try await f.seed(archivedPTY)
                await f.store.detachSession(id: saved.id)
                let files = try FileManager.default.contentsOfDirectory(at: f.root.appendingPathComponent("cp"),
                    includingPropertiesForKeys: nil)
                guard let file = files.first(where: { $0.pathExtension == "checkpoint" }) else {
                    throw TestFailure("Missing seed archive")
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
                // A fresh workspace has never observed any checkpoint reference.
                let store = TerminalStore(appearanceStore: f.appearance, windowRenderProvider: f.registry,
                    checkpoints: f.checkpoints, layoutStore: f.store.layoutStore,
                    connectionServiceProvider: { f.service }, peerListProvider: { f.peers })
                await store.activateVerifiedAccount(f.trust)
                guard let row = store.recoverySnapshot.activeEntries.first, row.row.checkpoint == nil,
                      store.recoverySnapshot.lastErrorMessage != nil, let target = store.managementTarget(row) else {
                    throw TestFailure("Expected host listing without readable history")
                }
                let failure = await store.manage(.terminate, target: target)
                guard failure == .removalFailed(hostExitConfirmed: true),
                      try await f.service.ptySessions.list(peerNodeID: "mac").isEmpty,
                      let retry = store.entry(for: row.id), retry.row.actions == [.retryRemoval],
                      let bound = store.managementTarget(retry),
                      await store.manage(.retryRemoval, target: bound) == failure else {
                    throw TestFailure("Unknown archive reported as deleted or retry lost")
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                guard await store.manage(.retryRemoval, target: bound) == .forgotten,
                      store.entry(for: row.id) == nil,
                      try await f.checkpoints.all(for: f.trust.login).compactMap({ $0.checkpoint?.sessionID })
                        == (archivedPTY == "build" ? [] : [saved.id]) else {
                    throw TestFailure("Failed to distinguish matching archive from confirmed absence")
                }
            }
        }
        await checkAsync("06D R1 cross-group dedup and offline confirmation keeps host process") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let open = try await f.seed("build")
            let direct = try await f.seed(nil)
            await f.store.detachSession(id: direct.id)
            let snapshot = f.store.recoverySnapshot
            guard snapshot.entries.count == 2,
                  snapshot.activeEntries.map(\.openSessionID) == [open.id],
                  snapshot.activeEntries.first?.row.checkpoint?.sessionID == open.id,
                  snapshot.historyEntries.map(\.id) == [.direct(sessionID: direct.id)] else {
                throw TestFailure("Host, tab and archive duplicated across groups")
            }
            f.peers = [f.peer("mac", online: false)]
            await f.store.detachSession(id: open.id)
            guard let offline = f.store.recoverySnapshot.activeEntries.first,
                  offline.row.actions == [.viewHistory, .forgetHistory] else { throw TestFailure("Offline actions") }
            let coordinator = TerminalRecoveryActionCoordinator()
            coordinator.request(.terminate, entry: offline, using: f.store)
            guard coordinator.pendingConfirmation == nil else { throw TestFailure("Offline terminate confirmation") }
            coordinator.request(.forgetHistory, entry: offline, using: f.store)
            guard let pending = coordinator.pendingConfirmation,
                  pending.confirmationSpec.actions.map(\.kind) == [.forgetHistoryOnly, .cancel] else {
                throw TestFailure("Unexpected destructive alternative")
            }
            await coordinator.execute(.forgetHistoryOnly, pending: pending, using: f.store)
            guard try await f.service.ptySessions.list(peerNodeID: "mac").map(\.ptySessionID) == ["build"],
                  try await f.checkpoints.all(for: f.trust.login).compactMap({ $0.checkpoint?.sessionID }) == [direct.id]
            else { throw TestFailure("Offline forget ended the process or removed unrelated history") }
        }
        await checkAsync("06D R1 repeated history-only deletion failures never terminate the process") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let tab = try await f.seed("build")
            await f.store.detachSession(id: tab.id)
            guard let row = f.store.recoverySnapshot.activeEntries.first
            else { throw TestFailure("Missing hosted history") }
            let dir = f.root.appendingPathComponent("cp").path
            @MainActor func perform(_ action: TerminalSessionAction) async throws -> TerminalForgetOutcome {
                guard let latest = f.store.entry(for: row.id), let target = f.store.managementTarget(latest)
                else { throw TestFailure("Missing retry target") }
                return await f.store.manage(action, target: target)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
            defer {
                do { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
                catch { assertionFailure("Failed to restore fixture permissions: \(error)") }
            }
            for action in [TerminalSessionAction.forgetHistory, .retryRemoval, .retryRemoval] {
                guard try await perform(action) == .removalFailed(hostExitConfirmed: false),
                      f.store.entry(for: row.id)?.row.actions == [.retryRemoval],
                      try FileManager.default.contentsOfDirectory(atPath: dir).contains(where: { $0.hasSuffix(".checkpoint") }),
                      try await f.service.ptySessions.list(peerNodeID: "mac").map(\.ptySessionID) == ["build"]
                else { throw TestFailure("Lost the original PTY, history or retry on \(action)") }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            guard try await perform(.retryRemoval) == .forgotten,
                  f.store.entry(for: row.id)?.row.actions.contains(.attach) == true,
                  try await f.checkpoints.all(for: f.trust.login).isEmpty,
                  try await f.service.ptySessions.list(peerNodeID: "mac").map(\.ptySessionID) == ["build"]
            else { throw TestFailure("Retry did not preserve the original process") }
        }
    }
}
#endif
