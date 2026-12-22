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

            let store = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore, connectionServiceProvider: { FakeConnectionService() }
            )
            await store.activateVerifiedAccount(trust)

            @MainActor func seedUnopenedCheckpoint(title: String) async throws -> (id: UUID, fileURL: URL) {
                let target = AirTTYConnectionTarget(serverID: title, host: "198.51.100.88", port: 22, username: "ops")
                let transport = FakeTerminalPTYTransport()
                let ctrl = MobileTerminalSessionController(
                    title: title, subtitle: "ops@198.51.100.88", serverID: nil, target: target, credentialSource: nil,
                    transport: transport, connectionEvents: nil,
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                    appearanceStore: appearance, checkpoints: cpStore,
                    checkpointing: trust.checkpointContext(for: target, policy: .persist),
                    hostingResolver: MobileHostingResolver(target: target)
                )
                store.registerSession(ctrl)
                try await connectLive(ctrl, transport: transport)
                await ctrl.saveCheckpoint()
                _ = await store.detachSession(id: ctrl.id)
                let fileURL = cpDir.appendingPathComponent("\(ctrl.id.uuidString).checkpoint")
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw TestFailure("Expected seeded checkpoint file on disk: \(fileURL.lastPathComponent)")
                }
                return (ctrl.id, fileURL)
            }

            let seeded1 = try await seedUnopenedCheckpoint(title: "fix2-retry-1")
            let entry1 = MobileTerminalHistoryEntry(
                id: seeded1.id, hostNodeID: trust.selfNodeID, ptySessionID: nil,
                title: "fix2-retry-1", subtitle: "ops@198.51.100.88",
                savedAt: Date(), hosting: .inProcess,
                isHostExitConfirmed: false, canReconnectAsNew: true
            )

            // Make cpDir read-only (0o500): reading checkpoint succeeds, deleting checkpoint fails with EACCES.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cpDir.path)

            // 1. Confirm first forget: checkpoint is readable, deletion fails -> .removalFailed, retry banner shown, file still exists.
            let actions = TerminalRecoveryActionCoordinator()
            actions.requestForgetHistory(entry1)
            guard let pending = actions.pendingConfirmation else {
                throw TestFailure("Expected pending confirmation for history forget")
            }
            let modifier = TerminalLifecycleConfirmationModifier(
                item: Bindable(actions).pendingConfirmation
            ) { action, captured in
                Task { await actions.execute(action, pending: captured, using: store) }
            }
            modifier.confirm(.forgetEndedHistory, for: pending)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "first deletion failure surfaced retry") {
                actions.pendingConfirmation == nil && actions.pendingRemovalRetry != nil
            }
            guard actions.pendingRemovalRetry?.hostExitConfirmed == false,
                  actions.pendingRemovalRetry?.summaryLabel == "删除失败 · 重试",
                  store.pendingUnopenedRemovalCores[seeded1.id] != nil,
                  FileManager.default.fileExists(atPath: seeded1.fileURL.path) else {
                throw TestFailure("First deletion failure must surface retry, retain owning Core, and leave checkpoint file on disk")
            }

            // 2. Retry while IO is STILL failing (cpDir still 0o500): MUST stay .removalFailed, never falsely report .forgotten!
            await actions.retryPendingRemoval(using: store)
            guard actions.pendingRemovalRetry != nil,
                  actions.pendingRemovalRetry?.hostExitConfirmed == false,
                  store.pendingUnopenedRemovalCores[seeded1.id] != nil,
                  FileManager.default.fileExists(atPath: seeded1.fileURL.path) else {
                throw TestFailure("Retry while IO still fails falsely cleared retry banner or lost file: retry=\(String(describing: actions.pendingRemovalRetry)) exists=\(FileManager.default.fileExists(atPath: seeded1.fileURL.path))")
            }

            // 3. Restore directory permissions -> retry MUST succeed with .forgotten, release Core, and physically delete the file.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path)
            await actions.retryPendingRemoval(using: store)
            let lookupAfterRetry = await store.loadCheckpointRead(
                sessionID: entry1.id, hostNodeID: entry1.hostNodeID, ptySessionID: nil, trust: trust
            )
            let remainingReads = try await cpStore.all(for: trust.login)
            guard actions.pendingRemovalRetry == nil,
                  actions.errorMessage == nil,
                  store.pendingUnopenedRemovalCores[seeded1.id] == nil,
                  !FileManager.default.fileExists(atPath: seeded1.fileURL.path),
                  case .notFound = lookupAfterRetry,
                  remainingReads.isEmpty else {
                throw TestFailure("Retry after IO recovery did not complete deletion cleanly: retry=\(String(describing: actions.pendingRemovalRetry)) exists=\(FileManager.default.fileExists(atPath: seeded1.fileURL.path)) lookup=\(lookupAfterRetry) reads=\(remainingReads.count)")
            }

            // 3b. Unopened active entry (`forgetHistoryOnlyForUnopenedActiveEntry`) follows the same retained-Core retry path.
            let peerTarget = AirTTYConnectionTarget(serverID: "peer-fix2", peerNodeID: "peer-fix2", peerService: .peer)
            let peerTransport = FakeTerminalPTYTransport()
            let peerCtrl = MobileTerminalSessionController(
                title: "fix2-active", subtitle: "Mac Studio", serverID: nil, target: peerTarget, credentialSource: nil,
                transport: peerTransport, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cpStore,
                checkpointing: trust.checkpointContext(for: peerTarget, policy: .persist),
                hostingResolver: MobileHostingResolver(target: peerTarget)
            )
            store.registerSession(peerCtrl)
            let peerRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            try await connectLive(peerCtrl, transport: peerTransport, ptySessionID: "pty-fix2-active", route: peerRoute)
            await peerCtrl.saveCheckpoint()
            _ = await store.detachSession(id: peerCtrl.id)
            let activeFileURL = cpDir.appendingPathComponent("\(peerCtrl.id.uuidString).checkpoint")
            let activeEntry = MobileTerminalActiveEntry(
                id: "peer-fix2|pty-fix2-active", openSessionID: nil, checkpointSessionID: peerCtrl.id,
                hostNodeID: "peer-fix2", ptySessionID: "pty-fix2-active", title: "fix2-active", terminalTitle: nil,
                subtitle: "Mac Studio", hosting: .peerDaemon(nodeID: "peer-fix2"), routeSource: .session(nil),
                controlRole: nil, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: true, startedAt: Date(), activity: .idlePrompt
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cpDir.path)
            actions.requestForget(activeEntry)
            guard let pendingActiveForget = actions.pendingConfirmation else {
                throw TestFailure("Expected pending confirmation for unopened active history-only forget")
            }
            modifier.confirm(.forgetHistoryOnly, for: pendingActiveForget)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "unopened active deletion failure surfaced retry") {
                actions.pendingConfirmation == nil && actions.pendingRemovalRetry != nil
            }
            await actions.retryPendingRemoval(using: store)
            guard actions.pendingRemovalRetry != nil,
                  store.pendingUnopenedRemovalCores[peerCtrl.id] != nil,
                  FileManager.default.fileExists(atPath: activeFileURL.path) else {
                throw TestFailure("Unopened active retry while IO still fails must remain .removalFailed with file intact")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path)
            await actions.retryPendingRemoval(using: store)
            let activeLookupAfter = await store.loadCheckpointRead(
                sessionID: peerCtrl.id, hostNodeID: "peer-fix2", ptySessionID: "pty-fix2-active", trust: trust
            )
            guard actions.pendingRemovalRetry == nil,
                  store.pendingUnopenedRemovalCores[peerCtrl.id] == nil,
                  !FileManager.default.fileExists(atPath: activeFileURL.path),
                  case .notFound = activeLookupAfter else {
                throw TestFailure("Unopened active retry after IO recovery did not complete deletion cleanly")
            }

            // 4. Logout revocation cleans up a pending unopened removal Core and purges the remaining checkpoint.
            let seeded2 = try await seedUnopenedCheckpoint(title: "fix2-retry-logout")
            let entry2 = MobileTerminalHistoryEntry(
                id: seeded2.id, hostNodeID: trust.selfNodeID, ptySessionID: nil,
                title: "fix2-retry-logout", subtitle: "ops@198.51.100.88",
                savedAt: Date(), hosting: .inProcess,
                isHostExitConfirmed: false, canReconnectAsNew: true
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cpDir.path)
            let failedBeforeLogout = await store.forgetUnopenedHistoryEntry(entry2)
            guard case .removalFailed(hostExitConfirmed: false) = failedBeforeLogout,
                  store.pendingUnopenedRemovalCores[seeded2.id] != nil,
                  FileManager.default.fileExists(atPath: seeded2.fileURL.path) else {
                throw TestFailure("Expected .removalFailed before logout, got \(failedBeforeLogout)")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cpDir.path)
            await store.revokeAllSessionsForLogout(deleteCheckpoints: true)
            guard store.pendingUnopenedRemovalCores.isEmpty,
                  !FileManager.default.fileExists(atPath: seeded2.fileURL.path) else {
                throw TestFailure("Logout revocation failed to release retained Core or purge pending unopened checkpoint file")
            }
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
