#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

/// P2-06C-D Fix 2 regression tests:
/// - Unopened checkpoint deletion failure retains the owning Core so retry while IO is still failing
///   stays `.removalFailed`, succeeds with `.forgotten` once IO recovers, verifies the file is gone,
///   and releases retained Cores on `revokeAllSessionsForLogout`.
extension MobileIOSFeatureVerificationSuite {
    static func runFix2Checks(
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("06C-D Fix 2 #1 (P1): Unopened checkpoint removal failure retains owning Core across retries until IO recovers, and logout cleans up") {
            let baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-fix2-unopened-retry-\(UUID().uuidString)", isDirectory: true)
            let cpDir = baseDir.appendingPathComponent("cp", isDirectory: true)
            let layoutDir = baseDir.appendingPathComponent("layout", isDirectory: true)
            defer {
                if FileManager.default.fileExists(atPath: cpDir.path) {
                    do { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path) }
                    catch { NSLog("Fix2 test cpDir chmod restore failed: %@", error.localizedDescription) }
                }
                MobileTerminalSessionControllerTests.removeTempDirectory(baseDir)
            }

            let cpStore = TerminalCheckpointStore(directory: cpDir)
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: layoutDir)
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.fix2.retry.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()

            let user = MeshUserInfo(id: "u-fix2", username: "fix2", role: "admin", maxNodes: 10, relayKbpsCap: 4096)
            let status = MeshDaemonStatus(
                running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
                signalConnected: true, selfNodeId: "ios-self-fix2", user: user
            )
            let bundle = MobileAuthBundle(
                serverUrl: "https://mesh.example.com", accessToken: "tok-fix2", refreshToken: "ref-fix2",
                expiresAt: Int64(Date().timeIntervalSince1970) + 3600, user: user, status: status
            )
            guard let trust = MobileTerminalTrustContext.make(
                authBundle: bundle, daemonStatus: status, isLiveVerified: true, store: cpStore
            ) else { throw TestFailure("Failed to create trust context") }

            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            let store = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore, connectionServiceProvider: { f.service },
                peerListProvider: { f.peers })
            await store.activateVerifiedAccount(trust)

            @MainActor func seed(_ pty: String?) async throws -> MobileTerminalEntry {
                let target = pty == nil
                    ? AirTTYConnectionTarget(serverID: "direct", host: "198.51.100.88", port: 22, username: "ops")
                    : AirTTYConnectionTarget(serverID: "mac", peerNodeID: "mac", peerService: .peer)
                let transport = FakeTerminalPTYTransport()
                let ctrl = MobileTerminalSessionController(
                    title: pty ?? "direct", subtitle: "Mac", serverID: nil, target: target, credentialSource: nil,
                    transport: transport, connectionEvents: nil,
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                    appearanceStore: appearance, checkpoints: cpStore,
                    checkpointing: trust.checkpointContext(for: target), hostingResolver: MobileHostingResolver(target: target))
                store.registerSession(ctrl)
                try await connectLive(ctrl, transport: transport, ptySessionID: pty,
                    route: pty == nil ? nil : .init(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
                await ctrl.saveCheckpoint()
                await store.detachSession(id: ctrl.id)
                guard let entry = store.recoverySnapshot.entries.first(where: { $0.row.checkpoint?.sessionID == ctrl.id }) else {
                    throw TestFailure("Expected persisted screen")
                }
                return entry
            }
            let direct = try await seed(nil)
            let hosted = try await seed("build")
            guard let first = store.managementTarget(direct), let second = store.managementTarget(hosted) else {
                throw TestFailure("Missing targets")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cpDir.path)
            guard await store.manage(.forgetHistory, target: first) == .removalFailed(hostExitConfirmed: false),
                  await store.manage(.terminate, target: second) == .removalFailed(hostExitConfirmed: true),
                  try await f.service.ptySessions.list(peerNodeID: "mac").isEmpty else {
                throw TestFailure("Expected independent read-only directory failures")
            }
            @MainActor func retry(_ entry: MobileTerminalEntry) async throws -> TerminalForgetOutcome {
                guard let row = store.entry(for: entry.id), row.row.actions == [.retryRemoval],
                      let target = store.managementTarget(row) else { throw TestFailure("Lost retry") }
                return await store.manage(.retryRemoval, target: target)
            }
            guard try await retry(direct) == .removalFailed(hostExitConfirmed: false),
                  try await retry(hosted) == .removalFailed(hostExitConfirmed: true),
                  try FileManager.default.contentsOfDirectory(atPath: cpDir.path).filter({ $0.hasSuffix(".checkpoint") }).count == 2 else {
                throw TestFailure("Retry must keep both files while I/O still fails")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path)
            try await f.host("build")
            guard try await retry(hosted) == .forgotten,
                  try await f.service.ptySessions.list(peerNodeID: "mac").count == 1,
                  store.entry(for: direct.id)?.row.actions == [.retryRemoval],
                  try await retry(direct) == .forgotten, try await cpStore.all(for: trust.login).isEmpty else {
                throw TestFailure("Retry must delete only the intended file without terminating again")
            }
            let last = try await seed(nil)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cpDir.path)
            guard let target = store.managementTarget(last),
                  await store.manage(.forgetHistory, target: target) == .removalFailed(hostExitConfirmed: false) else {
                throw TestFailure("Expected retry before logout")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path)
            await store.revokeAllSessionsForLogout(deleteCheckpoints: true)
            guard store.directory.removals.isEmpty else { throw TestFailure("Logout retained retry") }
            guard let freshTrust = MobileTerminalTrustContext.make(
                authBundle: bundle, daemonStatus: status, isLiveVerified: true, store: cpStore
            ) else { throw TestFailure("Failed to re-sign in after logout") }
            guard (try await cpStore.all(for: freshTrust.login)).isEmpty else {
                throw TestFailure("Checkpoint survived logout after pending removal failure")
            }
        }
    }
}
#endif
