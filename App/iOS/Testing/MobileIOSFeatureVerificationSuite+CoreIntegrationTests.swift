#if DEBUG
import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

/// End-to-end 06C-D integration verification:
/// - Silent cold restoration, foreground `.automatic` vs hidden `.deferredAttach`, corrupt fallback `resumeOffset: 0`
/// - Live-verified `AuthStore` trust gate (06C-B P0), logout revocation & cross-account zero leakage
/// - `Info.plist` `CADisableMinimumFrameDurationOnPhone == true`
/// - Target-bound confirmations (Close Tab, `⌘W`, Forget Running, Recovery Coordinator, Diff, AIOps) -> `.targetChanged`
/// - Single-owner `lastCloseOutcome` / `clearCloseOutcome()` (06C-C #2)
/// - Offline history `canReconnectAsNew == false` (06C-C #3), connected manual reconnect (06C-C #4),
///   and unopened checkpoint deletion via unstarted `.historyOnly` Core (I-1 #4)
extension MobileIOSFeatureVerificationSuite {
    private static func makeVerifiedTrust(
        accountUserID: String,
        serverURL: String = "https://mesh.example.com",
        selfNodeID: String = "ios-self-d",
        checkpoints: TerminalCheckpointStore
    ) throws -> (trust: MobileTerminalTrustContext, bundle: MobileAuthBundle, status: MeshDaemonStatus) {
        let user = MeshUserInfo(id: accountUserID, username: accountUserID, role: "admin", maxNodes: 20, relayKbpsCap: 4096)
        let status = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: serverURL,
            signalConnected: true, selfNodeId: selfNodeID, user: user
        )
        let bundle = MobileAuthBundle(
            serverUrl: serverURL, accessToken: "live-tok-\(accountUserID)", refreshToken: "live-ref-\(accountUserID)",
            expiresAt: Int64(Date().timeIntervalSince1970) + 3600, user: user, status: status
        )
        guard let trust = MobileTerminalTrustContext.make(
            authBundle: bundle, daemonStatus: status, isLiveVerified: true, store: checkpoints
        ) else {
            throw TestFailure("Failed to create verified MobileTerminalTrustContext for \(accountUserID)")
        }
        return (trust, bundle, status)
    }

    static func runCoreIntegrationChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("06C-D #1: Built SSHMonIOS.app Info.plist enables CADisableMinimumFrameDurationOnPhone == true") {
            guard Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool == true else {
                throw TestFailure("SSHMonIOS.app Info.plist missing CADisableMinimumFrameDurationOnPhone = true")
            }
        }

        check("06C-D #2 (06C-B P0): AuthStore cached Keychain bundle stays fail-closed until live verification") {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-06cd-p0-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let cp = TerminalCheckpointStore(directory: dir)
            let isolatedAuth = AuthStore.makeIsolated(
                service: "com.airtty.ios.test.auth.p0.\(UUID().uuidString)",
                account: "mesh.auth.bundle.p0.\(UUID().uuidString)"
            )
            defer { isolatedAuth.cleanup() }
            let auth = isolatedAuth.store
            let user = MeshUserInfo(id: "u-cached", username: "cached", role: "admin", maxNodes: 10, relayKbpsCap: 4096)
            let cachedStatus = MeshDaemonStatus(
                running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
                signalConnected: true, selfNodeId: "ios-cached-node", user: user
            )
            let cachedBundle = MobileAuthBundle(
                serverUrl: "https://mesh.example.com", accessToken: "cached-tok", refreshToken: "cached-ref",
                expiresAt: Int64(Date().timeIntervalSince1970) + 3600, user: user, status: cachedStatus
            )
            auth.updateBundle(cachedBundle)
            guard !auth.isSessionLiveVerified,
                  auth.makeTerminalTrustContext(store: cp) == nil else {
                throw TestFailure("Unverified cached bundle must produce isSessionLiveVerified == false and nil trust context")
            }
        }

        await checkAsync("06C-D #3: Silent cold restoration launches ONLY foreground visible panes; hidden tab defers attach; corrupt checkpoint cleans & falls back resumeOffset 0") {
            let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-06cd-cold-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpDir = baseDir.appendingPathComponent("checkpoints", isDirectory: true)
            let layoutDir = baseDir.appendingPathComponent("layout", isDirectory: true)
            let cpStore = TerminalCheckpointStore(directory: cpDir)
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: layoutDir)
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.cold.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()
            let (trustA, _, _) = try makeVerifiedTrust(accountUserID: "acct-cold", checkpoints: cpStore)

            // Seed 3 managed checkpoints + 1 direct checkpoint using first store instance.
            let lanRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            let directRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())
            let seedService = FakeConnectionService(defaultRoute: lanRoute)
            seedService.scriptRoutes([lanRoute, lanRoute, lanRoute, directRoute])
            seedService.scriptPTYMetadata([
                .init(ptySessionID: "pty-fg-1", control: .init(role: .controller, writeMode: "exclusive")),
                .init(ptySessionID: "pty-fg-2", control: .init(role: .controller, writeMode: "exclusive")),
                .init(ptySessionID: "pty-bg-3", control: .init(role: .controller, writeMode: "exclusive")),
                .init(ptySessionID: nil, control: .init(role: .controller, writeMode: "exclusive")),
            ])
            let peerNode = MeshNodeInfo(id: "peer-mac-cold", name: "Mac Studio", online: true, allowHostPTY: true)
            let seedStore = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore, maxTerminalLeaves: 8,
                connectionServiceProvider: { seedService },
                peerListProvider: { [MeshPeerRuntimeStatus(node: peerNode)] }
            )
            await seedStore.activateVerifiedAccount(trustA)
            let peerTarget = AirTTYConnectionTarget(serverID: "peer-mac-cold", peerNodeID: "peer-mac-cold", peerService: .peer)
            let directTarget = AirTTYConnectionTarget(serverID: "direct-1", host: "198.51.100.44", port: 22, username: "ops")
            seedStore.openCustomSession(title: "fg-1", subtitle: "Mac Studio", serverID: nil, target: peerTarget, presentImmediately: false)
            guard let s1 = seedStore.sessions.last else { throw TestFailure("Missing s1") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "s1 connected") { s1.isConnectedAndControlConfirmed }
            seedStore.openCustomSession(title: "fg-2", subtitle: "Mac Studio", serverID: nil, target: peerTarget, presentImmediately: false)
            guard let s2 = seedStore.sessions.last else { throw TestFailure("Missing s2") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "s2 connected") { s2.isConnectedAndControlConfirmed }
            seedStore.openCustomSession(title: "bg-3", subtitle: "Mac Studio", serverID: nil, target: peerTarget, presentImmediately: false)
            guard let s3 = seedStore.sessions.last else { throw TestFailure("Missing s3") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "s3 connected") { s3.isConnectedAndControlConfirmed }
            seedStore.openCustomSession(title: "direct-4", subtitle: "ops@198.51.100.44", serverID: nil, target: directTarget, presentImmediately: false)
            guard let s4 = seedStore.sessions.last else { throw TestFailure("Missing s4") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "s4 connected") { s4.isConnectedAndControlConfirmed }
            guard seedStore.sessions.count == 4 else { throw TestFailure("Expected 4 seeded sessions") }
            // Place s1 & s2 in an iPad dual split; keep s3 & s4 as hidden background tabs.
            _ = seedStore.selectSession(s1.id)
            _ = seedStore.openSessionInRightSplit(s2.id)
            for h in seedService.ptyHandles.values { h.emitOutput(Data("saved-line\r\n".utf8)) }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "seeded output parsed") {
                [s1, s2, s3, s4].allSatisfy { $0.core.metrics.totalParsedBytes > 0 }
            }
            await seedStore.saveAllCheckpoints()
            for s in [s1, s2, s3, s4] { await s.detach() }

            // Cold relaunch into a brand-new TerminalStore with a fresh spy FakeConnectionService.
            let relaunchService = FakeConnectionService(defaultRoute: AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
            let relaunchStore = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore, maxTerminalLeaves: 8,
                connectionServiceProvider: { relaunchService },
                peerListProvider: { [MeshPeerRuntimeStatus(node: peerNode)] }
            )
            relaunchStore.setCompactWidth(false)
            await relaunchStore.activateVerifiedAccount(trustA)

            guard relaunchStore.sessions.count == 4,
                  relaunchStore.splitLeafIDs == [s1.id, s2.id] else {
                throw TestFailure("Cold restore split tree/count mismatch: count=\(relaunchStore.sessions.count) leaves=\(relaunchStore.splitLeafIDs)")
            }
            guard let r1 = relaunchStore.session(for: s1.id),
                  let r2 = relaunchStore.session(for: s2.id),
                  let r3 = relaunchStore.session(for: s3.id),
                  let r4 = relaunchStore.session(for: s4.id) else {
                throw TestFailure("Missing restored sessions")
            }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "foreground panes attached & background deferred ready") {
                r1.isConnectedAndControlConfirmed && r2.isConnectedAndControlConfirmed
                    && r3.isAwaitingDeferredAttach && r4.state.isHistoryOnly
            }
            // Strictly 2 foreground openPTY calls (r1 & r2); 0 for background r3 and 0 for direct history r4!
            let resumedIDs = Set(relaunchService.openedPTYRequests.compactMap { $0.resume?.ptySessionID })
            guard relaunchService.openedPTYRequests.count == 2,
                  resumedIDs == ["pty-fg-1", "pty-fg-2"],
                  relaunchService.openedPTYRequests.allSatisfy({ $0.resume?.attachIntent == .observe && $0.resume?.controlLease == nil }),
                  r3.isAwaitingDeferredAttach, r4.state.isHistoryOnly else {
                throw TestFailure("Expected strictly 2 foreground .observe attaches; got \(relaunchService.openedPTYRequests.count) resumed=\(resumedIDs)")
            }

            // Switching to background tab r3 triggers attachIfDeferred() -> 3rd openPTY with .observe!
            let deferredResult = await r3.attachIfDeferred()
            try await MobileTerminalSessionControllerTests.waitUntil(description: "r3 deferred attached") {
                r3.isConnectedAndControlConfirmed
            }
            guard deferredResult == .started, relaunchService.openedPTYRequests.count == 3,
                  relaunchService.openedPTYRequests.last?.resume?.ptySessionID == "pty-bg-3",
                  relaunchService.openedPTYRequests.last?.resume?.attachIntent == .observe else {
                throw TestFailure("Deferred attach for r3 failed")
            }

            // Corrupt terminal state bytes inside r3's checkpoint (preserving envelope length) -> Core cleans corrupt file & falls back to resumeOffset 0 without opening a second shell!
            _ = relaunchStore.selectSession(s3.id)
            await relaunchStore.saveAllCheckpoints()
            let cpFiles = try FileManager.default.contentsOfDirectory(at: cpDir, includingPropertiesForKeys: nil)
            guard let r3File = cpFiles.first(where: { $0.lastPathComponent.contains(s3.id.uuidString) }) else {
                throw TestFailure("Expected persisted checkpoint file for r3")
            }
            var rawPayload = try Data(contentsOf: r3File)
            guard rawPayload.count >= 16 else { throw TestFailure("Unexpected tiny checkpoint payload") }
            for i in (rawPayload.count - 16)..<rawPayload.count { rawPayload[i] ^= 0xFF }
            try rawPayload.write(to: r3File, options: .atomic)
            for s in relaunchStore.sessions { await s.detach() }

            let corruptService = FakeConnectionService(defaultRoute: AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
            let corruptStore = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore, maxTerminalLeaves: 8,
                connectionServiceProvider: { corruptService },
                peerListProvider: { [MeshPeerRuntimeStatus(node: peerNode)] }
            )
            corruptStore.setCompactWidth(false)
            await corruptStore.activateVerifiedAccount(trustA)
            guard let recoveredR3 = corruptStore.session(for: s3.id) else {
                throw TestFailure("Corrupt checkpoint session was not restored into fallback attach")
            }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "corrupt r3 fell back to resumeOffset 0") {
                recoveredR3.isConnectedAndControlConfirmed
            }
            let r3Requests = corruptService.openedPTYRequests.filter { $0.resume?.ptySessionID == "pty-bg-3" }
            guard r3Requests.count == 1,
                  r3Requests[0].resume?.resumeOffset == 0,
                  !FileManager.default.fileExists(atPath: r3File.path) else {
                throw TestFailure("Corrupt checkpoint must clean file and fallback strictly once with resumeOffset 0: reqs=\(r3Requests.count) offset=\(String(describing: r3Requests.first?.resume?.resumeOffset)) exists=\(FileManager.default.fileExists(atPath: r3File.path))")
            }
            for s in corruptStore.sessions { await s.detach() }
        }

        await checkAsync("06C-D #4: Logout revokes live Cores, clears presentedSnapshot/checkpoints/layout, and Account B sees zero Account A data") {
            let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-06cd-logout-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpStore = TerminalCheckpointStore(directory: baseDir.appendingPathComponent("cp", isDirectory: true))
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: baseDir.appendingPathComponent("layout", isDirectory: true))
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.logout.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()
            let service = FakeConnectionService(defaultRoute: AirTTYRoute(kind: .lan, engine: .netd, rttMs: 5, peerService: .peer, observedAt: Date()))
            let (trustA, _, _) = try makeVerifiedTrust(accountUserID: "user-A", checkpoints: cpStore)
            let (trustB, _, _) = try makeVerifiedTrust(accountUserID: "user-B", checkpoints: cpStore)

            let store = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore,
                connectionServiceProvider: { service }
            )
            await store.activateVerifiedAccount(trustA)
            let peerTarget = AirTTYConnectionTarget(serverID: "peer-a", peerNodeID: "peer-a", peerService: .peer)
            store.openCustomSession(title: "secret-A", subtitle: "Mac A", serverID: nil, target: peerTarget, presentImmediately: false)
            guard let retainedA = store.sessions.first else { throw TestFailure("Missing Account A session") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Account A attached") {
                retainedA.isConnectedAndControlConfirmed
            }
            await store.saveAllCheckpoints()
            guard !(try await cpStore.all(for: trustA.login)).isEmpty,
                  try layoutStore.load(for: trustA.accountID) != nil else {
                throw TestFailure("Expected checkpoint & layout persisted for Account A")
            }

            // Logout MUST synchronously unbind render source, revoke live Core, purge Account A checkpoints & layout!
            await store.revokeAllSessionsForLogout(deleteCheckpoints: true)
            guard store.sessions.isEmpty,
                  store.recoverySnapshot.activeEntries.isEmpty,
                  store.recoverySnapshot.historyEntries.isEmpty,
                  retainedA.hostView.presentedSnapshot == nil,
                  try layoutStore.load(for: trustA.accountID) == nil else {
                throw TestFailure("Logout did not revoke sessions, presentedSnapshot, or layout store")
            }
            if case .ended(_, let err) = retainedA.state.link, err?.code == .policyDenied {
                // Expected redacted/revoked state on retained old Core.
            } else {
                throw TestFailure("Retained old Core after logout was not redacted: \(retainedA.state.link)")
            }
            let freshTrustA = try makeVerifiedTrust(accountUserID: "user-A", checkpoints: cpStore).trust
            guard (try await cpStore.all(for: freshTrustA.login)).isEmpty else {
                throw TestFailure("Account A checkpoints survived logout removeAll")
            }

            // Switch to Account B: zero Account A sessions, checkpoints, titles, or layout.
            await store.activateVerifiedAccount(trustB)
            guard store.sessions.isEmpty,
                  store.recoverySnapshot.activeEntries.isEmpty,
                  store.recoverySnapshot.historyEntries.isEmpty else {
                throw TestFailure("Account B saw leaked Account A state")
            }
        }

        await checkAsync("06C-D #5 (P2-0506-confirm-target + 06C-C #1-#4): Confirmation target binding, single-owner clearCloseOutcome, offline history, manual reconnect & unopened forget") {
            let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-06cd-confirm-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpStore = TerminalCheckpointStore(directory: baseDir.appendingPathComponent("cp", isDirectory: true))
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: baseDir.appendingPathComponent("layout", isDirectory: true))
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.confirm.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()
            let (trust, _, _) = try makeVerifiedTrust(accountUserID: "user-confirm", checkpoints: cpStore)

            let target = AirTTYConnectionTarget(serverID: "peer-c", peerNodeID: "peer-c", peerService: .peer)
            let rawTransport = FakeTerminalPTYTransport(
                closeVerdicts: [[.controlDenied(reason: "busy", kind: .close)], [.ended(exitCode: nil, error: AirTTYConnError(code: .timedOut, message: "timeout"))]]
            )
            let transportSpy = MobileTerminalSessionControllerTests.WriteObservingTransport(inner: rawTransport)
            let transport = rawTransport
            let store = TerminalStore(
                appearanceStore: appearance, windowRenderProvider: registry,
                checkpoints: cpStore, layoutStore: layoutStore,
                connectionServiceProvider: { FakeConnectionService() },
                peerListProvider: { [MeshPeerRuntimeStatus(node: MeshNodeInfo(id: "peer-c", name: "Mac C", online: false, allowHostPTY: true))] }
            )
            await store.activateVerifiedAccount(trust)
            let ctrl = MobileTerminalSessionController(
                title: "mac-c", subtitle: "Mac C", serverID: nil, target: target, credentialSource: nil,
                transport: transportSpy, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cpStore,
                checkpointing: trust.checkpointContext(for: target, policy: .persist),
                hostingResolver: MobileHostingResolver(target: target)
            )
            store.registerSession(ctrl)
            try await connectLive(ctrl, transport: transport, ptySessionID: "pty-c-1", route: AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
            let bp = Data("\u{001B}[?2004h".utf8)
            await transport.inject(.output(.init(bytes: bp, kind: .live, offsets: 0..<UInt64(bp.count), shellGeneration: 1)))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "gen1 bp") { ctrl.state.modes.bracketedPasteMode }
            await ctrl.saveCheckpoint()

            // 5a. Capture close confirmation, Diff writeTarget, and AIOps writeTarget at gen 1 BEFORE shellReplaced(gen 2).
            let presGen1 = TerminalSessionHeaderPresentation.make(from: ctrl)
            let closePresentationState = TerminalWorkspacePresentationState()
            let closeCoordinator = TerminalSessionConfirmationCoordinator()
            closeCoordinator.requestClose(
                for: ctrl, presentation: presGen1,
                onDetach: { _ = await store.detachSession(id: ctrl.id) },
                onForget: { mode in await store.forgetSession(id: ctrl.id, mode: mode) }
            )
            guard let boundClose = closeCoordinator.pendingConfirmation,
                  let capturedWriteTarget = ctrl.writeTarget else {
                throw TestFailure("Expected boundClose confirmation and writeTarget at gen 1")
            }

            let coord = TerminalRecoveryActionCoordinator()
            let activeRow = MobileTerminalActiveEntry(
                id: "peer-c|pty-c-1", openSessionID: ctrl.id, checkpointSessionID: ctrl.id,
                hostNodeID: "peer-c", ptySessionID: "pty-c-1", title: "mac-c", terminalTitle: nil,
                subtitle: "Mac C", hosting: .peerDaemon(nodeID: "peer-c"), routeSource: ctrl.routeSource,
                controlRole: .controller, canWrite: true, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: false, startedAt: Date(), activity: .idlePrompt
            )
            coord.requestTerminate(activeRow, recovery: store)
            guard let pendingRecoveryTerminate = coord.pendingConfirmation else {
                throw TestFailure("Expected pendingConfirmation from recovery requestTerminate")
            }

            // Shell gets replaced while confirmation dialogs are open!
            await transport.inject(.shellReplaced(generation: 2))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "shell replaced to gen 2") {
                ctrl.currentAttachmentIdentity?.generation == 2
            }

            // Executing stale gen-1 close / recovery terminate / Diff send / AIOps paste MUST ALL fail closed with .targetChanged / "会话已变化，未执行"!
            let closeModifier = TerminalLifecycleConfirmationModifier(
                item: Bindable(closeCoordinator).pendingConfirmation
            ) { action, bound in
                closeCoordinator.performConfirmation(
                    action,
                    bound: bound,
                    presentationState: closePresentationState,
                    onForget: { id, mode in await store.forgetSession(id: id, mode: mode) }
                )
            }
            closeModifier.confirm(.confirmCloseAndTerminate, for: boundClose)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "stale close confirmation surfaced targetChanged feedback") {
                closeCoordinator.pendingConfirmation == nil
                    && closePresentationState.transientFeedback(for: ctrl.id) == TerminalSessionLifecycleRouter.targetChangedMessage
            }
            await coord.execute(.confirmCloseAndTerminate, pending: pendingRecoveryTerminate, using: store)

            let diffStore = MobileDiffReviewStore(workspaceID: "stale-diff", backend: .memory)
            _ = diffStore.addComment(filePath: "a.swift", side: .new, line: 1, body: "fix")
            let diffSent = await diffStore.sendOpenNotesToAgent { text in
                let r = await MobileDiffTerminalBridge.deliverResult(text, to: ctrl, target: capturedWriteTarget)
                return MobileDiffTerminalBridge.agentDeliveryResult(for: r, currentLink: ctrl.state.link)
            }

            let orch = CockpitOrchestrationStore()
            let aiopsOK = await orch.signAndPasteAIOpsFix(
                card: AIOpsDiagnosticCard(id: "c1", incidentId: "i1", nodeId: "peer-c", metricKind: "cpu", summaryRedacted: "high", confidence: 0.9, createdAtUnixMs: 1_700_000_000_000),
                suggestion: AIOpsFixSuggestion(command: "uptime", riskLevel: .low, rationale: "check"),
                to: ctrl, writeTarget: capturedWriteTarget, authBundle: nil,
                deviceNodeID: "ios-d", privateKey: Curve25519.Signing.PrivateKey(), stateDirectory: baseDir
            )
            guard closePresentationState.transientFeedback(for: ctrl.id) == TerminalSessionLifecycleRouter.targetChangedMessage,
                  coord.errorMessage == TerminalSessionLifecycleRouter.targetChangedMessage,
                  diffSent == 0, diffStore.lastDeliveryOutcome == .targetChanged, diffStore.openCount == 1,
                  !aiopsOK, orch.lastError == "会话已变化，未执行",
                  store.session(for: ctrl.id) != nil,
                  (await transport.acceptedWrites).isEmpty else {
                throw TestFailure("Target-bound confirmation guard failed: close=\(String(describing: closePresentationState.transientFeedback(for: ctrl.id))) coord=\(String(describing: coord.errorMessage)) diff=\(diffStore.lastDeliveryOutcome) aiops=\(orch.lastError)")
            }

            // 5b. Connected manual reconnect forwards reconnectNow() (06C-C #4).
            ctrl.reconnectNow()
            try await MobileTerminalSessionControllerTests.waitUntil(description: "reconnectNow forwarded") {
                transportSpy.observer.reconnectCount >= 1
            }

            // 5c. Single-owner close feedback: denied -> clearCloseOutcome() clears notice permanently -> next close sets terminationUnconfirmed (06C-C #2).
            guard let gen2Identity = ctrl.currentAttachmentIdentity else { throw TestFailure("Missing gen 2 identity") }
            let denied = await store.forgetSession(id: ctrl.id, mode: .terminating(expecting: gen2Identity))
            guard denied == .denied(reason: "busy"),
                  TerminalSessionHeaderPresentation.make(from: ctrl).notice?.kind == .closeDenied(reason: "busy") else {
                throw TestFailure("Expected denied close outcome projected into header notice")
            }
            ctrl.clearCloseOutcome()
            guard ctrl.lastCloseOutcome == nil,
                  TerminalSessionHeaderPresentation.make(from: ctrl).notice?.kind != .closeDenied(reason: "busy") else {
                throw TestFailure("clearCloseOutcome() did not clear close notice cleanly")
            }
            let unconfirmed = await store.forgetSession(id: ctrl.id, mode: .terminating(expecting: gen2Identity))
            guard case .terminationUnconfirmed = unconfirmed,
                  TerminalSessionHeaderPresentation.make(from: ctrl).notice?.kind == .terminationUnconfirmed,
                  store.session(for: ctrl.id) != nil else {
                throw TestFailure("Uncertain close must keep tab and project terminationUnconfirmed directly from Core")
            }

            // 5d. Save checkpoint & detach -> offline peer shows conservative offline entry -> open read-only history has canReconnectAsNew == false (06C-C #3) -> unopened forget via unstarted Core (I-1 #4).
            _ = await store.detachSession(id: ctrl.id)
            await store.refreshRecoveryEntries()
            guard let offlineEntry = store.recoverySnapshot.activeEntries.first(where: { $0.ptySessionID == "pty-c-1" && $0.isPeerOffline }),
                  case .openHistory(let offlineHistory) = TerminalRecoveryGrouping.openAction(for: offlineEntry, in: store.recoverySnapshot),
                  !offlineHistory.canReconnectAsNew else {
                throw TestFailure("Offline peer checkpoint must stay in active group with isPeerOffline == true and canReconnectAsNew == false")
            }
            guard let openedHistID = await store.openHistoryEntry(offlineHistory, presentWorkspace: false),
                  let histSession = store.session(for: openedHistID) else {
                throw TestFailure("Failed to open offline history entry")
            }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "offline history ready") {
                histSession.state.isHistoryOnly
            }
            guard !histSession.canReconnectAsNew,
                  TerminalSessionHeaderPresentation.make(from: histSession).primaryAction == nil else {
                throw TestFailure("Offline history must hide reconnectAsNew primary action (06C-C #3)")
            }
            if case .success = await store.reconnectAsNewSession(from: openedHistID) {
                throw TestFailure("reconnectAsNewSession must fail on offline history with canReconnectAsNew == false")
            }
            _ = await store.detachSession(id: openedHistID)

            // Delete unopened checkpoint via unstarted `.historyOnly` Core (I-1 #4).
            let unopenedForget = await store.forgetHistoryOnlyForUnopenedActiveEntry(offlineEntry)
            guard unopenedForget == .forgotten,
                  (try await cpStore.all(for: trust.login)).isEmpty else {
                throw TestFailure("Unopened checkpoint deletion via unstarted Core failed: \(unopenedForget)")
            }
        }
    }
}
#endif
