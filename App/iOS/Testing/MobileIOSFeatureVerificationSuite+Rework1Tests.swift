#if DEBUG
import CryptoKit
import Foundation
import os
import Security
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

/// P2-06C-D Rework 1 regression tests covering all 4 accepted findings:
/// 1. P0 AIOps remediation matching strictly by `peerNodeID` (never mutable tab title)
/// 2. P1 View-layer `⌘W` and Close/Forget confirmation button invoking Core `forget(.terminating(expecting:))`
/// 3. P1 Checkpoint read failure returning `.removalFailed(hostExitConfirmed: false)` + inline 「删除失败 · 重试」
/// 4. P1 AuthStore injectable Keychain `(service, account)` namespace preventing shared Keychain mutation
extension MobileIOSFeatureVerificationSuite {
    private final class IsolatedMemoryKeychainBackend: MobileKeychainBackend, @unchecked Sendable {
        private struct Key: Hashable {
            let service: String
            let account: String
        }

        private let storage = OSAllocatedUnfairLock<[Key: Data]>(initialState: [:])

        private static func key(from query: [String: Any]) -> Key? {
            guard let service = query[kSecAttrService as String] as? String,
                  let account = query[kSecAttrAccount as String] as? String else { return nil }
            return Key(service: service, account: account)
        }

        func snapshot(service: String, account: String) -> Data? { storage.withLock { $0[Key(service: service, account: account)] } }

        func copyMatching(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
            guard let key = Self.key(from: query) else { return errSecParam }
            guard let data = storage.withLock({ $0[key] }) else { return errSecItemNotFound }
            if (query[kSecReturnData as String] as? Bool) == true { result?.pointee = data as CFData }
            else if (query[kSecReturnAttributes as String] as? Bool) == true {
                result?.pointee = [kSecAttrService as String: key.service, kSecAttrAccount as String: key.account] as CFDictionary
            }
            return errSecSuccess
        }

        func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
            guard let key = Self.key(from: query), let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
            return storage.withLock { dict in
                guard dict[key] != nil else { return errSecItemNotFound }
                dict[key] = data; return errSecSuccess
            }
        }

        func add(_ query: [String: Any]) -> OSStatus {
            guard let key = Self.key(from: query), let data = query[kSecValueData as String] as? Data else { return errSecParam }
            return storage.withLock { dict in
                guard dict[key] == nil else { return errSecDuplicateItem }
                dict[key] = data; return errSecSuccess
            }
        }

        func delete(_ query: [String: Any]) -> OSStatus {
            guard let key = Self.key(from: query) else { return errSecParam }
            return storage.withLock { $0.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound }
        }
    }

    static func runRework1Checks(
        sharedKeychainBeforeCoreIntegration: Data?,
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("06C-D Rework 1 #1 (P0): AIOps remediation matches strictly by peerNodeID, never mutable tab title, and reports no connected terminal") {
            let baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-rework1-aiops-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpStore = TerminalCheckpointStore(directory: baseDir.appendingPathComponent("cp", isDirectory: true))
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.rw1.aiops.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()

            let decoyTarget = AirTTYConnectionTarget(serverID: "node-decoy", peerNodeID: "node-decoy", peerService: .peer)
            let subnetTarget = AirTTYConnectionTarget(
                serverID: "subnet-host", host: "10.0.0.50", port: 22, username: "ops",
                peerNodeID: "node-target", peerService: .subnet
            )
            let realTarget = AirTTYConnectionTarget(serverID: "node-target", peerNodeID: "node-target", peerService: .peer)

            // Decoy is placed FIRST and its mutable tab title equals the target card's nodeId!
            let decoy = makeSuiteController(
                title: "node-target", subtitle: "Decoy Host", target: decoyTarget,
                registry: registry, appearance: appearance, checkpoints: cpStore
            )
            let subnet = makeSuiteController(
                title: "LAN Behind Relay", subtitle: "10.0.0.50", target: subnetTarget,
                registry: registry, appearance: appearance, checkpoints: cpStore
            )
            let real = makeSuiteController(
                title: "Production Box", subtitle: "Real Target", target: realTarget,
                registry: registry, appearance: appearance, checkpoints: cpStore
            )
            let peerRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            let directRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())
            try await connectLive(decoy.ctrl, transport: decoy.transport, ptySessionID: "pty-decoy", route: peerRoute)
            try await connectLive(subnet.ctrl, transport: subnet.transport, ptySessionID: nil, route: directRoute)
            try await connectLive(real.ctrl, transport: real.transport, ptySessionID: "pty-real", route: peerRoute)
            defer {
                Task { @MainActor in
                    await decoy.ctrl.detach()
                    await subnet.ctrl.detach()
                    await real.ctrl.detach()
                }
            }

            let card = AIOpsDiagnosticCard(
                id: "aiops-rw1-1", incidentId: "inc-rw1-1", nodeId: "node-target",
                metricKind: "cpu", summaryRedacted: "high cpu",
                confidence: 0.95, createdAtUnixMs: 1_700_000_000_000
            )
            let fix = AIOpsFixSuggestion(command: "systemctl status nginx", riskLevel: .low, rationale: "inspect")
            let orch = CockpitOrchestrationStore()
            let key = Curve25519.Signing.PrivateKey()

            // Matching across [decoy (title == nodeId), subnet (gateway), real (peerNodeID == nodeId)] MUST pick strictly `real`.
            let matched = CockpitOrchestrationStore.matchingConnectedSession(
                forNodeID: card.nodeId,
                in: [decoy.ctrl, subnet.ctrl, real.ctrl]
            )
            guard matched?.id == real.ctrl.id, let targetWrite = matched?.writeTarget else {
                throw TestFailure("Expected exact peerNodeID match 'real', got \(String(describing: matched?.title))")
            }
            let delivered = await orch.signAndPasteAIOpsFix(
                card: card, suggestion: fix, to: matched, writeTarget: targetWrite,
                authBundle: nil, deviceNodeID: "ios-rw1", privateKey: key, stateDirectory: baseDir
            )
            let realBytes = (await real.transport.acceptedWrites).map { String(decoding: $0, as: UTF8.self) }.joined()
            guard delivered,
                  realBytes.contains("systemctl status nginx"),
                  !realBytes.contains("\r"), !realBytes.contains("\n"),
                  (await decoy.transport.acceptedWrites).isEmpty,
                  (await subnet.transport.acceptedWrites).isEmpty else {
                throw TestFailure("AIOps fix must deliver exclusively to exact peerNodeID session: ok=\(delivered) real=\(realBytes.debugDescription)")
            }

            // When only the title-matching decoy exists: matcher returns nil, UI message states no connected terminal,
            // and direct store call with decoy session fails closed with 0 bytes written.
            let unmatched = CockpitOrchestrationStore.matchingConnectedSession(
                forNodeID: card.nodeId,
                in: [decoy.ctrl, subnet.ctrl]
            )
            guard let decoyWrite = decoy.ctrl.writeTarget else {
                throw TestFailure("Expected writable decoy session before AIOps rejection check")
            }
            let decoyRejected = await orch.signAndPasteAIOpsFix(
                card: card, suggestion: fix, to: decoy.ctrl, writeTarget: decoyWrite,
                authBundle: nil, deviceNodeID: "ios-rw1", privateKey: key, stateDirectory: baseDir
            )
            let noTermMsg = CockpitAIOpsDetailSheet.confirmationDialogMessage(for: fix.command, hasConnectedTerminal: false)
            guard unmatched == nil,
                  !decoyRejected,
                  orch.lastError == "该节点没有已连接的终端",
                  CockpitAIOpsDetailSheet.noConnectedTerminalMessage == "该节点没有已连接的终端",
                  noTermMsg.contains("该节点没有已连接的终端"),
                  (await decoy.transport.acceptedWrites).isEmpty else {
                throw TestFailure("Title-only decoy must not match or receive command: unmatched=\(String(describing: unmatched)) rejected=\(decoyRejected) err=\(orch.lastError)")
            }
        }

        await checkAsync("06C-D Rework 1 #2 (P1): View-layer Cmd+W and Close/Forget confirmation buttons deliver forget(.terminating(expecting:)) to Core") {
            guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
                throw TestFailure("No UIWindowScene")
            }
            let baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-rework1-confirm-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpStore = TerminalCheckpointStore(directory: baseDir.appendingPathComponent("cp", isDirectory: true))
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: baseDir.appendingPathComponent("layout", isDirectory: true))
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.rw1.confirm.\(UUID().uuidString)")
            let authBackend = IsolatedMemoryKeychainBackend()
            let model = MobileAppModel(
                autoBootstrap: false,
                terminalAppearanceStore: appearance,
                terminalCheckpointStore: cpStore,
                terminalLayoutStore: layoutStore,
                authKeychainStore: MobileKeychainStore(service: "com.airtty.ios.test.rw1.confirm.auth", backend: authBackend)
            )
            let store = model.terminalStore
            let peerRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())

            // 2a. MobileFullScreenTerminalView Cmd+W shortcut -> view confirmation modifier button -> Core close/forget(.terminating).
            let target1 = AirTTYConnectionTarget(serverID: "peer-rw1-a", peerNodeID: "peer-rw1-a", peerService: .peer)
            let transport1 = FakeTerminalPTYTransport(closeVerdicts: [[.ended(exitCode: 0, error: nil)]])
            let ctrl1 = MobileTerminalSessionController(
                title: "rw1-cmdw", subtitle: "Mac Studio", serverID: nil,
                target: target1, credentialSource: nil,
                transport: transport1, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: model.windowRenderRegistry),
                appearanceStore: appearance, checkpoints: cpStore, checkpointing: nil,
                hostingResolver: MobileHostingResolver(target: target1)
            )
            store.registerSession(ctrl1, select: true, presentWorkspace: true)
            try await connectLive(ctrl1, transport: transport1, ptySessionID: "pty-rw1-cmdw", route: peerRoute)
            guard let expected1 = ctrl1.currentAttachmentIdentity else { throw TestFailure("Missing gen1 identity for ctrl1") }

            let wsPresentation = TerminalWorkspacePresentationState()
            let wsConfirmation = TerminalSessionConfirmationCoordinator()
            let window = UIWindow(windowScene: windowScene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            let host = UIHostingController(
                rootView: MobileFullScreenTerminalView(presentationState: wsPresentation, confirmationCoordinator: wsConfirmation)
                    .environment(model).environment(model.terminalStore).environment(model.authStore)
                    .environment(model.fleetStore).environment(model.alertStore).environment(model.cockpitStore)
                    .environment(model.orchestrationStore).environment(model.ecosystemStore)
                    .environment(\.horizontalSizeClass, .compact)
            )
            window.rootViewController = host; window.makeKeyAndVisible(); defer { window.isHidden = true }
            window.layoutIfNeeded()

            try await MobileTerminalSessionControllerTests.waitUntil(description: "onRequestCloseSession wired by MobileFullScreenTerminalView") {
                store.onRequestCloseSession != nil
            }
            store.session(ctrl1, didTriggerWorkspaceShortcut: .closeTab)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Cmd+W populated bound confirmation") {
                wsConfirmation.pendingConfirmation != nil
            }
            guard let boundCmdW = wsConfirmation.pendingConfirmation, boundCmdW.expectedAttachment == expected1 else {
                throw TestFailure("Cmd+W did not bind expected attachment identity")
            }
            let wsModifier = MobileFullScreenTerminalView.makeConfirmationModifier(
                coordinator: wsConfirmation, presentationState: wsPresentation, terminalStore: store
            )
            wsModifier.confirm(.confirmCloseAndTerminate, for: boundCmdW)
            guard wsConfirmation.pendingConfirmation == nil else {
                throw TestFailure("Modifier button tap must clear pendingConfirmation before invoking callback")
            }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Core closed & forgot ctrl1 via Cmd+W confirmation") {
                store.session(for: ctrl1.id) == nil
            }
            guard (await transport1.calls).contains(.close) else {
                throw TestFailure("Core transport did not receive .close from MobileFullScreenTerminalView Cmd+W confirmation")
            }

            // 2b. TerminalSessionPage Close & Forget Running view action entries -> Core forget(.terminating(expecting:)) & stale rejection.
            let target2 = AirTTYConnectionTarget(serverID: "peer-rw1-b", peerNodeID: "peer-rw1-b", peerService: .peer)
            let transport2 = FakeTerminalPTYTransport(closeVerdicts: [[.ended(exitCode: 0, error: nil)]])
            let ctrl2 = MobileTerminalSessionController(
                title: "rw1-page", subtitle: "Mac mini", serverID: nil, target: target2, credentialSource: nil,
                transport: transport2, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: model.windowRenderRegistry),
                appearanceStore: appearance, checkpoints: cpStore, checkpointing: nil,
                hostingResolver: MobileHostingResolver(target: target2)
            )
            store.registerSession(ctrl2, select: true, presentWorkspace: true)
            try await connectLive(ctrl2, transport: transport2, ptySessionID: "pty-rw1-page", route: peerRoute)
            guard let gen1Identity = ctrl2.currentAttachmentIdentity else { throw TestFailure("Missing gen1 identity for ctrl2") }

            var recordedForgetModes: [TerminalForgetMode] = []
            let pagePresentation = TerminalWorkspacePresentationState()
            let pageConfirmation = TerminalSessionConfirmationCoordinator()
            let pageForgetHandler: @MainActor (TerminalForgetMode) async -> TerminalForgetOutcome = { mode in
                recordedForgetModes.append(mode); return await store.forgetSession(id: ctrl2.id, mode: mode)
            }
            let page = TerminalSessionPage(
                session: ctrl2, isActive: true, isVisible: true,
                presentationState: pagePresentation, confirmationCoordinator: pageConfirmation,
                onFocusRequested: {}, onRequestDetach: { _ = await store.detachSession(id: ctrl2.id) },
                onRequestForget: pageForgetHandler, onRequestReconnectAsNew: { await store.reconnectAsNewSession(from: ctrl2.id) }
            ) { Color.black }
            window.rootViewController = UIHostingController(rootView: page)
            window.layoutIfNeeded()

            page.handleRequestClose()
            guard let staleBound = pageConfirmation.pendingConfirmation, staleBound.expectedAttachment == gen1Identity else {
                throw TestFailure("TerminalSessionPage.handleRequestClose did not capture gen1 identity")
            }
            await transport2.inject(.shellReplaced(generation: 2))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "ctrl2 shell replaced to gen 2") {
                ctrl2.currentAttachmentIdentity?.generation == 2
            }
            let pageModifier = TerminalSessionPage<MobileTerminalSessionController, SwiftUI.Color>.makeConfirmationModifier(
                coordinator: pageConfirmation, presentationState: pagePresentation, onRequestForget: pageForgetHandler
            )
            pageModifier.confirm(.confirmCloseAndTerminate, for: staleBound)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "stale confirmation surfaced targetChanged feedback") {
                pagePresentation.transientFeedback(for: ctrl2.id) == TerminalSessionLifecycleRouter.targetChangedMessage
            }
            guard recordedForgetModes == [.terminating(expecting: gen1Identity)],
                  (await transport2.calls).contains(.close) == false,
                  store.session(for: ctrl2.id) != nil else {
                throw TestFailure("Stale view confirmation must not send close to transport")
            }

            guard let gen2Identity = ctrl2.currentAttachmentIdentity else { throw TestFailure("Missing gen2 identity") }
            page.handleRequestForget()
            guard let freshForget = pageConfirmation.pendingConfirmation, freshForget.expectedAttachment == gen2Identity else {
                throw TestFailure("TerminalSessionPage.handleRequestForget did not capture gen2 identity")
            }
            pageModifier.confirm(.forgetAndTerminate, for: freshForget)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "Core closed & forgot ctrl2 via TerminalSessionPage confirmation") {
                store.session(for: ctrl2.id) == nil
            }
            guard recordedForgetModes == [.terminating(expecting: gen1Identity), .terminating(expecting: gen2Identity)],
                  (await transport2.calls).contains(.close) else {
                throw TestFailure("TerminalSessionPage confirmation button did not deliver forget(.terminating(gen2)) to Core")
            }
        }

        await checkAsync("06C-D Rework 1 #3 (P1): Checkpoint read failure returns .removalFailed(hostExitConfirmed: false), surfaces inline retry, and distinguishes .notFound") {
            let baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-rework1-cpread-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(baseDir) }
            let cpDir = baseDir.appendingPathComponent("cp", isDirectory: true)
            let layoutDir = baseDir.appendingPathComponent("layout", isDirectory: true)
            let cpStore = TerminalCheckpointStore(directory: cpDir)
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: layoutDir)
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.rw1.cp.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()

            let user = MeshUserInfo(id: "u-cpread", username: "cpread", role: "admin", maxNodes: 10, relayKbpsCap: 4096)
            let status = MeshDaemonStatus(
                running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
                signalConnected: true, selfNodeId: "ios-self-cp", user: user
            )
            let bundle = MobileAuthBundle(
                serverUrl: "https://mesh.example.com", accessToken: "tok-cp", refreshToken: "ref-cp",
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
            let target = AirTTYConnectionTarget(serverID: "direct-cp", host: "198.51.100.77", port: 22, username: "ops")
            let rawTransport = FakeTerminalPTYTransport()
            let ctrl = MobileTerminalSessionController(
                title: "direct-cp", subtitle: "ops@198.51.100.77", serverID: nil, target: target, credentialSource: nil,
                transport: rawTransport, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cpStore,
                checkpointing: trust.checkpointContext(for: target, policy: .persist),
                hostingResolver: MobileHostingResolver(target: target)
            )
            store.registerSession(ctrl)
            try await connectLive(ctrl, transport: rawTransport)
            await ctrl.saveCheckpoint()
            _ = await store.detachSession(id: ctrl.id)

            let cpFiles = try FileManager.default.contentsOfDirectory(at: cpDir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "checkpoint" }
            guard let cpFile = cpFiles.first else {
                throw TestFailure("Expected checkpoint file on disk before inducing read error")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cpFile.path)
            var restoredPerms = false
            defer {
                if !restoredPerms && FileManager.default.fileExists(atPath: cpFile.path) {
                    do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cpFile.path) }
                    catch { NSLog("Rework1 test chmod restore failed: %@", error.localizedDescription) }
                }
            }

            let entry = MobileTerminalHistoryEntry(
                id: ctrl.id, hostNodeID: trust.selfNodeID, ptySessionID: nil,
                title: "direct-cp", subtitle: "ops@198.51.100.77",
                savedAt: Date(), hosting: .inProcess,
                isHostExitConfirmed: false, canReconnectAsNew: true
            )

            // 3a. Direct lookup distinguishes `.failed`; forget returns `.removalFailed(hostExitConfirmed: false)` with file intact.
            let lookup = await store.loadCheckpointRead(
                sessionID: entry.id, hostNodeID: entry.hostNodeID, ptySessionID: nil, trust: trust
            )
            guard case .failed = lookup else {
                throw TestFailure("Expected loadCheckpointRead to return .failed on EACCES, got \(lookup)")
            }
            let actions = TerminalRecoveryActionCoordinator()
            actions.requestForgetHistory(entry)
            guard let pendingHistoryForget = actions.pendingConfirmation else {
                throw TestFailure("Expected pending history forget confirmation")
            }
            let recoveryModifier = TerminalLifecycleConfirmationModifier(
                item: Bindable(actions).pendingConfirmation
            ) { action, pending in
                Task { await actions.execute(action, pending: pending, using: store) }
            }
            recoveryModifier.confirm(.forgetEndedHistory, for: pendingHistoryForget)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "recovery forget read failure surfaced retry") {
                actions.pendingConfirmation == nil && actions.pendingRemovalRetry != nil
            }
            guard actions.pendingRemovalRetry?.hostExitConfirmed == false,
                  actions.pendingRemovalRetry?.summaryLabel == "删除失败 · 重试",
                  FileManager.default.fileExists(atPath: cpFile.path) else {
                throw TestFailure("Read failure during forget must surface '删除失败 · 重试' and keep file on disk")
            }

            // 3b. openHistoryEntry & attachActiveEntry both surface read failure cleanly instead of swallowing it.
            let openedOnReadFailure = await store.openHistoryEntry(entry, presentWorkspace: false)
            guard openedOnReadFailure == nil,
                  store.recoverySnapshot.lastErrorMessage?.contains("读取本地终端存档失败") == true else {
                throw TestFailure("openHistoryEntry must report checkpoint read failure")
            }
            let remoteActive = MobileTerminalActiveEntry(
                id: "peer-rw1|pty-live", openSessionID: nil, checkpointSessionID: entry.id,
                hostNodeID: "peer-rw1", ptySessionID: "pty-live", title: "peer", terminalTitle: nil,
                subtitle: "Mac", hosting: .peerDaemon(nodeID: "peer-rw1"), routeSource: .session(nil),
                controlRole: nil, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
                isPeerOffline: false, startedAt: Date(), activity: .idlePrompt
            )
            let attachedOnReadFail = await store.attachActiveEntry(remoteActive, presentWorkspace: false)
            guard let attachedID = attachedOnReadFail,
                  store.recoverySnapshot.lastErrorMessage?.contains("已直接接回远端会话") == true else {
                throw TestFailure("attachActiveEntry must report checkpoint read failure while still attaching")
            }
            _ = await store.detachSession(id: attachedID)

            // 3c. Restore file permissions -> inline retry deletes checkpoint and clears pendingRemovalRetry.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cpFile.path)
            restoredPerms = true
            await actions.retryPendingRemoval(using: store)
            guard actions.pendingRemovalRetry == nil,
                  actions.errorMessage == nil,
                  !FileManager.default.fileExists(atPath: cpFile.path) else {
                throw TestFailure("Retrying removal after read recovery must delete file and clear retry banner")
            }

            // 3d. Confirmed `.notFound` returns `.forgotten`.
            let afterDeleteLookup = await store.loadCheckpointRead(
                sessionID: entry.id, hostNodeID: entry.hostNodeID, ptySessionID: nil, trust: trust
            )
            let secondForget = await store.forgetUnopenedHistoryEntry(entry)
            guard case .notFound = afterDeleteLookup, secondForget == .forgotten else {
                throw TestFailure("Confirmed non-existent checkpoint must return .notFound and .forgotten")
            }
        }

        check("06C-D Rework 1 #4 (P1): AuthStore injectable Keychain namespace isolates writes, cleans up, and leaves shared Keychain untouched") {
            let sharedAfter = MobileKeychainStore.shared.readData(
                account: MobileKeychainStore.defaultAuthSessionAccount
            )
            guard sharedAfter == sharedKeychainBeforeCoreIntegration else {
                throw TestFailure("Core integration tests mutated MobileKeychainStore.shared auth bundle entry")
            }

            let backend = IsolatedMemoryKeychainBackend()
            let prodKeychain = MobileKeychainStore(service: BrandConstants.iosSecretsKeychainService, backend: backend)
            let prodSentinel = Data("{\"sentinel\":\"production-login\"}".utf8)
            try prodKeychain.saveData(prodSentinel, account: MobileKeychainStore.defaultAuthSessionAccount)
            let cpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-rework1-auth-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cpStore = TerminalCheckpointStore(directory: cpDir)
            let service = "com.airtty.ios.test.auth.isolated.\(UUID().uuidString)"
            let account = "mesh.auth.bundle.isolated.\(UUID().uuidString)"
            let isolated = AuthStore.makeIsolated(service: service, account: account, backend: backend)
            guard isolated.service != MobileKeychainStore.shared.service,
                  isolated.account != MobileKeychainStore.defaultAuthSessionAccount else {
                throw TestFailure("Isolated AuthStore must not reuse production Keychain service or account")
            }
            let user = MeshUserInfo(id: "u-iso", username: "iso", role: "admin", maxNodes: 10, relayKbpsCap: 4096)
            let status = MeshDaemonStatus(
                running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
                signalConnected: true, selfNodeId: "ios-iso-node", user: user
            )
            let testBundle = MobileAuthBundle(
                serverUrl: "https://mesh.example.com", accessToken: "iso-tok", refreshToken: "iso-ref",
                expiresAt: Int64(Date().timeIntervalSince1970) + 3600, user: user, status: status
            )
            isolated.store.updateBundle(testBundle)
            guard backend.snapshot(service: service, account: account) != nil,
                  backend.snapshot(service: BrandConstants.iosSecretsKeychainService, account: MobileKeychainStore.defaultAuthSessionAccount) == prodSentinel else {
                throw TestFailure("Isolated AuthStore write must target only its injected namespace and leave production entry untouched")
            }
            let reloaded = AuthStore(keychainStore: MobileKeychainStore(service: service, backend: backend), authBundleAccount: account)
            reloaded.restoreCachedBundle()
            guard reloaded.authBundle?.accessToken == "iso-tok",
                  !reloaded.isSessionLiveVerified,
                  reloaded.makeTerminalTrustContext(store: cpStore) == nil else {
                throw TestFailure("Isolated AuthStore round-trip restore failed or granted trust before live verification")
            }
            isolated.cleanup()
            guard backend.snapshot(service: service, account: account) == nil,
                  backend.snapshot(service: BrandConstants.iosSecretsKeychainService, account: MobileKeychainStore.defaultAuthSessionAccount) == prodSentinel else {
                throw TestFailure("Isolated AuthStore cleanup did not delete test entry or disturbed production entry")
            }
        }
    }
}
#endif
