#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit

extension MobileTerminalSessionControllerTests {
    // MARK: - Test 4: Shared Activity State, Localhost Port Hint & Replay Suppression

    static func testSharedActivityPortHintAndReplaySuppression() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "act")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "act")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.60", port: 22,
            username: "dev", peerNodeID: "peer-act", peerService: .peer
        )
        let host = FakeHostView()
        let transport = FakeTerminalPTYTransport()
        let adapter = SpyPlatformAdapter()
        let ctrl = MobileTerminalSessionController(
            title: "dev", subtitle: "dev@peer-act", serverID: nil,
            target: target, credentialSource: nil,
            transport: transport, connectionEvents: nil,
            hostView: host, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: adapter
        )
        ctrl.start()

        let replayText = "Local: http://localhost:5173/\r\n\u{0007}\u{001B}]9;ReplayNotice\u{0007}Do you want to proceed? (y/n)\r\n"
        let replayData = Data(replayText.utf8)
        let replayEnd = UInt64(replayData.count)
        await transport.inject(.attached(.init(
            sessionID: "conn-act", ptySessionID: "pty-act", route: makePeerRoute(), resumed: true,
            replayFrom: 0, replayUntil: replayEnd, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        await transport.inject(.output(.init(
            bytes: replayData, kind: .replay, offsets: 0..<replayEnd, shellGeneration: 1
        )))
        await transport.inject(.replayEnded(at: replayEnd))

        try await waitUntil(description: "replay parsed") {
            ctrl.core.metrics.parsedOffset >= replayEnd
        }
        guard ctrl.state.detectedLocalhostPort == nil,
              ctrl.state.bellCount == 0,
              adapter.notifications.isEmpty else {
            throw Failure("Replay must not trigger localhost port hint (\(String(describing: ctrl.state.detectedLocalhostPort))), bell (\(ctrl.state.bellCount)), or notifications (\(adapter.notifications.count))")
        }

        // Live output with a fresh port (3000) triggers localhost port hint while replay baseline 5173
        // stayed suppressed; live bell and OSC 9 notification also fire.
        let liveText = "Vite ready at http://localhost:3000/\r\n\u{0007}\u{001B}]9;BuildReady\u{0007}"
        let liveData = Data(liveText.utf8)
        await transport.inject(.output(.init(
            bytes: liveData, kind: .live, offsets: replayEnd..<(replayEnd + UInt64(liveData.count)), shellGeneration: 1
        )))
        try await waitUntil(description: "live port hint, bell, and notification") {
            ctrl.state.detectedLocalhostPort == 3000
                && ctrl.state.bellCount == 1
                && adapter.notifications.contains(where: { $0.body == "BuildReady" })
        }

        // shellReplaced revokes previous detectedLocalhostPort.
        await transport.inject(.shellReplaced(generation: 2))
        try await waitUntil(description: "shellReplaced clears localhost port") {
            ctrl.state.shellReplacedNotice && ctrl.state.detectedLocalhostPort == nil
        }

        await ctrl.detach()
    }

    // MARK: - Test 5: Deferred Attach, Control Claim, Forget/Detach & Trust/Hosting

    static func testDeferredAttachControlClaimForgetAndTrust() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "trust")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "trust")
        defer { removeTempDirectory(dir) }

        // 5a. Hosting resolver & trust context matrix (§13.9.1).
        let peerTarget = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "mac.local", port: 22,
            username: "y", peerNodeID: "peer-mac-studio", peerService: .peer
        )
        let directTarget = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.70", port: 22, username: "ops"
        )
        let hostSSHTarget = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.71", port: 22,
            username: "ops", peerNodeID: "peer-mac-studio", peerService: .hostSSH
        )
        let badLocalTarget = AirTTYConnectionTarget(serverID: UUID().uuidString, local: true)

        guard MobileHostingResolver.resolveTargetHosting(for: peerTarget) == .peerDaemon(nodeID: "peer-mac-studio"),
              MobileHostingResolver.resolveTargetHosting(for: directTarget) == .inProcess,
              MobileHostingResolver.resolveTargetHosting(for: hostSSHTarget) == .inProcess,
              MobileHostingResolver.resolveTargetHosting(for: badLocalTarget) == .unknown else {
            throw Failure("MobileHostingResolver target matrix failed")
        }

        // Unlogged-in -> trustContext == nil (Q5 / §13.9.1).
        let unloggedTrust = MobileTerminalTrustContext.make(
            authBundle: nil, daemonStatus: nil, isLiveVerified: false, store: checkpoints
        )
        guard unloggedTrust == nil else { throw Failure("Unlogged-in state must produce nil trust context") }

        let user = MeshUserInfo(id: "user-42", username: "y", role: "admin", maxNodes: 10, relayKbpsCap: 4096)
        let cachedLoggedInStatus = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
            signalConnected: true, selfNodeId: "ios-self-1", user: user
        )
        let authBundle = MobileAuthBundle(
            serverUrl: "https://Mesh.Example.com:443/api",
            accessToken: "tok", refreshToken: "ref", expiresAt: Int64(Date().timeIntervalSince1970) + 3600,
            user: user, status: cachedLoggedInStatus
        )

        // 06C-B P0: Keychain-cached bundle with cached loggedIn == true status MUST fail closed when isLiveVerified == false!
        guard MobileTerminalTrustContext.make(
            authBundle: authBundle, daemonStatus: cachedLoggedInStatus, isLiveVerified: false, store: checkpoints
        ) == nil else {
            throw Failure("Cached bundle with loggedIn==true status must return nil when isLiveVerified == false (06C-B P0)")
        }

        // P0-1 fail-closed matrix: cached bundle / default unlogged-in daemonStatus / mismatched account or server / missing selfNodeId must ALL return nil.
        let defaultUnloggedStatus = MeshDaemonStatus(running: true, signalConnected: true, selfNodeId: "ios-self-1")
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: defaultUnloggedStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Default unlogged-in daemonStatus must return nil trust context")
        }
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: nil, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Nil live daemonStatus must not fall back to cached authBundle.status")
        }
        let stoppedStatus = MeshDaemonStatus(
            running: false, loggedIn: true, serverUrl: "https://mesh.example.com",
            selfNodeId: "ios-self-1", user: user
        )
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: stoppedStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Non-running daemonStatus must return nil")
        }
        let wrongServerStatus = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://evil.example.com",
            selfNodeId: "ios-self-1", user: user
        )
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: wrongServerStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Mismatched server origin between bundle and daemonStatus must return nil")
        }
        let wrongUserStatus = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
            selfNodeId: "ios-self-1",
            user: MeshUserInfo(id: "user-99", username: "other", role: "member", maxNodes: 5, relayKbpsCap: 1024)
        )
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: wrongUserStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Mismatched user ID between bundle and daemonStatus must return nil")
        }
        let missingNodeStatus = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://mesh.example.com",
            selfNodeId: "", user: user
        )
        guard MobileTerminalTrustContext.make(authBundle: authBundle, daemonStatus: missingNodeStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Missing selfNodeId must return nil without falling back to stale disk identity")
        }
        let emptyTokenBundle = MobileAuthBundle(
            serverUrl: authBundle.serverUrl, accessToken: "   ", refreshToken: "ref",
            expiresAt: authBundle.expiresAt, user: user
        )
        guard MobileTerminalTrustContext.make(authBundle: emptyTokenBundle, daemonStatus: cachedLoggedInStatus, isLiveVerified: true, store: checkpoints) == nil else {
            throw Failure("Empty accessToken bundle must return nil")
        }
        guard MobileTerminalTrustContext.make(
            authBundle: authBundle, daemonStatus: cachedLoggedInStatus, isLiveVerified: true, isAuthenticating: true, store: checkpoints
        ) == nil else {
            throw Failure("Account switch (isAuthenticating == true) must return nil")
        }

        // Only a fully verified live logged-in status matching bundle account + server + verified selfNodeId succeeds.
        guard let trust = MobileTerminalTrustContext.make(
            authBundle: authBundle, daemonStatus: cachedLoggedInStatus, isLiveVerified: true, store: checkpoints
        ) else {
            throw Failure("Verified logged-in bundle + matching live daemonStatus must produce MobileTerminalTrustContext")
        }
        guard trust.accountID == "https://mesh.example.com|user-42",
              trust.selfNodeID == "ios-self-1",
              trust.checkpointContext(for: peerTarget)?.hostNodeID == "peer-mac-studio",
              trust.checkpointContext(for: directTarget)?.hostNodeID == "ios-self-1",
              trust.checkpointContext(for: badLocalTarget) == nil else {
            throw Failure("Trust context canonical accountID or hostNodeID mismatch: \(trust.accountID)")
        }

        // 5b. Save a real managed checkpoint, then cold-restore in .deferredAttach mode.
        let sessionID = UUID()
        let firstTransport = FakeTerminalPTYTransport()
        let firstCtx = trust.checkpointContext(for: peerTarget, policy: .persist)
        let firstCtrl = MobileTerminalSessionController(
            id: sessionID, title: "mac", subtitle: "y@peer-mac-studio", serverID: nil,
            target: peerTarget, credentialSource: nil,
            transport: firstTransport, connectionEvents: nil,
            hostView: FakeHostView(), appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: firstCtx,
            hostingResolver: MobileHostingResolver(target: peerTarget),
            platformAdapter: SpyPlatformAdapter()
        )
        firstCtrl.start()
        let ptyID = "pty-managed-99"
        await firstTransport.inject(.attached(.init(
            sessionID: "conn-save-1", ptySessionID: ptyID, route: makePeerRoute(), resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await firstTransport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        let savedText = Data("persisted-line-1\r\n".utf8)
        await firstTransport.inject(.output(.init(
            bytes: savedText, kind: .live, offsets: 0..<UInt64(savedText.count), shellGeneration: 1
        )))
        try await waitUntil(description: "first session attached & parsed") {
            firstCtrl.ptySessionID == ptyID && firstCtrl.core.metrics.parsedOffset >= UInt64(savedText.count)
        }
        await firstCtrl.detach()

        let reads = try await checkpoints.all(for: trust.login)
        guard let read = reads.first(where: { $0.checkpoint?.sessionID == sessionID }) else {
            throw Failure("Expected saved checkpoint after detach")
        }

        // P0-2: Checkpoint from Node A paired with Node B target MUST be rejected (both via target-derived
        // context and even if a caller passes Node A's context manually against Node B's target).
        let peerBTarget = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "mac-b.local", port: 22,
            username: "y", peerNodeID: "peer-mac-other", peerService: .peer
        )
        for mismatchCase in [
            ("targetB-derived", peerBTarget, trust.checkpointContext(for: peerBTarget, policy: .persist)),
            ("forged-nodeA-ctx-on-targetB", peerBTarget, trust.checkpointContext(for: peerTarget, policy: .persist)),
            ("peerA-cp-on-direct-inProcess", directTarget, trust.checkpointContext(for: directTarget, policy: .persist)),
        ] {
            let mismatchTransport = FakeTerminalPTYTransport()
            let mismatchCtrl = MobileTerminalSessionController(
                id: sessionID, title: "wrong-host", subtitle: "mismatch", serverID: nil,
                target: mismatchCase.1, credentialSource: nil,
                transport: mismatchTransport, connectionEvents: nil,
                hostView: FakeHostView(), appearanceStore: appearance,
                checkpoints: checkpoints, checkpointing: mismatchCase.2,
                hostingResolver: MobileHostingResolver(target: mismatchCase.1),
                restoring: read, restorationMode: .deferredAttach,
                platformAdapter: SpyPlatformAdapter()
            )
            mismatchCtrl.start()
            try await waitUntil(description: "P0-2 mismatch rejected (\(mismatchCase.0))") {
                if case .ended(_, let err) = mismatchCtrl.state.link { return err?.code == .policyDenied }
                return false
            }
            guard !mismatchCtrl.isAwaitingDeferredAttach,
                  mismatchCtrl.ptySessionID == nil,
                  (await mismatchTransport.calls).isEmpty else {
                throw Failure("P0-2 (\(mismatchCase.0)): mismatched checkpoint/target must be rejected with 0 transport calls")
            }
        }

        // Restore in .deferredAttach using the single target-derived context path: displays local checkpoint without launching transport until attachIfDeferred().
        let deferredTransport = FakeTerminalPTYTransport()
        let deferredCtrl = MobileTerminalSessionController(
            id: sessionID, title: "mac", subtitle: "y@peer-mac-studio", serverID: nil,
            target: peerTarget, credentialSource: nil,
            transport: deferredTransport, connectionEvents: nil,
            hostView: FakeHostView(), appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: trust.checkpointContext(for: peerTarget, policy: .persist),
            hostingResolver: MobileHostingResolver(target: peerTarget),
            restoring: read, restorationMode: .deferredAttach,
            platformAdapter: SpyPlatformAdapter()
        )
        deferredCtrl.start()
        try await waitUntil(description: "deferred restored published") {
            if case .restored = deferredCtrl.state.link { return deferredCtrl.isAwaitingDeferredAttach }
            return false
        }
        guard deferredCtrl.isAwaitingDeferredAttach,
              !deferredCtrl.hasLiveOrConnectingTransport,
              deferredCtrl.ptySessionID == ptyID,
              (await deferredTransport.calls).isEmpty else {
            throw Failure("Deferred restore must project isAwaitingDeferredAttach & ptySessionID with 0 transport calls")
        }

        // Launch deferred attach -> observer -> explicit requestControl() -> controller!
        let startRes = await deferredCtrl.attachIfDeferred()
        guard startRes == .started, !deferredCtrl.isAwaitingDeferredAttach else {
            throw Failure("attachIfDeferred expected .started, got \(startRes)")
        }
        let startCalls = await deferredTransport.calls
        guard case .start(.restore(let resume)) = startCalls.first,
              resume.ptySessionID == ptyID,
              resume.attachIntent == .observe,
              resume.controlLease == nil else {
            throw Failure("Deferred attach must restore with .observe and nil lease, got \(startCalls)")
        }
        await deferredTransport.inject(.attached(.init(
            sessionID: "conn-resumed-2", ptySessionID: ptyID, route: makePeerRoute(), resumed: true,
            replayFrom: UInt64(savedText.count), replayUntil: UInt64(savedText.count),
            shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await deferredTransport.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac")))
        try await waitUntil(description: "resumed as observer") {
            deferredCtrl.isConnectedAndControlConfirmed && deferredCtrl.state.controlRole == .observer
        }
        let claimRes = await deferredCtrl.requestControl()
        guard claimRes == .submitted, deferredCtrl.isRequestingControl else {
            throw Failure("requestControl expected .submitted + isRequestingControl == true, got \(claimRes)")
        }
        await deferredTransport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await waitUntil(description: "promoted to controller") {
            deferredCtrl.state.canWrite && !deferredCtrl.isRequestingControl
        }

        // 5c. forget(.terminating(expecting:)): denied retains checkpoint; confirmedHostExit deletes checkpoint!
        guard let targetIdentity = deferredCtrl.currentAttachmentIdentity else {
            throw Failure("Expected live currentAttachmentIdentity before terminating forget")
        }
        await deferredTransport.enqueueCloseVerdict([.controlDenied(reason: "owner busy", kind: .close)])
        let deniedForget = await deferredCtrl.forget(.terminating(expecting: targetIdentity))
        guard deniedForget == .denied(reason: "owner busy"),
              !(try await checkpoints.all(for: trust.login)).isEmpty else {
            throw Failure("Denied forget must preserve session and checkpoint, got \(deniedForget)")
        }

        await deferredTransport.enqueueCloseVerdict([.ended(exitCode: 0, error: nil)])
        let confirmedForget = await deferredCtrl.forget(.terminating(expecting: targetIdentity))
        guard confirmedForget == .forgotten,
              (try await checkpoints.all(for: trust.login)).isEmpty else {
            throw Failure("Confirmed host exit must delete checkpoint and return .forgotten, got \(confirmedForget)")
        }

        // 5d. P1-1: Unlogged-in direct SSH session (checkpointing == nil) confirms host exit -> .forgotten & unbinds host.
        let unloggedDirectHost = FakeHostView()
        let unloggedDirectTransport = FakeTerminalPTYTransport(closeVerdicts: [[.ended(exitCode: 0, error: nil)]])
        let unloggedDirectCtrl = MobileTerminalSessionController(
            title: "direct", subtitle: "ops@198.51.100.70", serverID: nil,
            target: directTarget, credentialSource: nil,
            transport: unloggedDirectTransport, connectionEvents: nil,
            hostView: unloggedDirectHost, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: directTarget),
            platformAdapter: SpyPlatformAdapter()
        )
        unloggedDirectCtrl.start()
        let directRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 7, observedAt: Date())
        await unloggedDirectTransport.inject(.attached(.init(
            sessionID: "conn-unlogged-direct", ptySessionID: nil, route: directRoute, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await unloggedDirectTransport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await waitUntil(description: "unlogged direct connected") {
            unloggedDirectCtrl.isConnectedAndControlConfirmed
        }
        guard let directIdentity = unloggedDirectCtrl.currentAttachmentIdentity else {
            throw Failure("Expected live currentAttachmentIdentity for direct session")
        }
        let unloggedForget = await unloggedDirectCtrl.forget(.terminating(expecting: directIdentity))
        guard unloggedForget == .forgotten,
              unloggedDirectCtrl.pendingRemovalRetry == nil,
              unloggedDirectHost.unbindCount == 1 else {
            throw Failure("P1-1: unlogged-in direct session confirmed exit must return .forgotten and unbind host, got \(unloggedForget)")
        }
    }

    // MARK: - Test 6: Host View Bridge Contract

    static func testHostBridgeInteractions() async throws {
        let (appearance, suite, defaults) = try makeIsolatedAppearance(tag: "bridge")
        defer { defaults.removePersistentDomain(forName: suite) }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "bridge")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.80", port: 22, username: "ops")
        let host = FakeHostView()
        let transport = FakeTerminalPTYTransport()
        let adapter = SpyPlatformAdapter()
        let workspace = SpyWorkspaceDelegate()
        let ctrl = MobileTerminalSessionController(
            title: "bridge", subtitle: "ops@198.51.100.80", serverID: nil,
            target: target, credentialSource: nil,
            transport: transport, connectionEvents: nil,
            hostView: host, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: adapter
        )
        ctrl.workspaceDelegate = workspace
        ctrl.start()

        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: Date())
        await transport.inject(.attached(.init(
            sessionID: "conn-br", ptySessionID: nil, route: route, resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        let lines = (1...80).map { "log-entry-\($0) match-token" }.joined(separator: "\r\n") + "\r\n"
        let bytes = Data(lines.utf8)
        await transport.inject(.output(.init(
            bytes: bytes, kind: .live, offsets: 0..<UInt64(bytes.count), shellGeneration: 1
        )))
        try await waitUntil(description: "bridge scrollback populated") {
            ctrl.isConnectedAndControlConfirmed && ctrl.state.scroll.bottomLine > 0
        }

        // Scroll + subrow offset updates transform without bumping layoutRevision.
        let layoutRevBeforeScroll = host.presentations.last?.layout.layoutRevision ?? 0
        host.eventReceiver?.hostView(host, didRequestScroll: .lines(-5), subrowOffsetPoints: 4.5)
        guard ctrl.state.scroll.isUserScrolling,
              host.presentations.last?.transform.subrowOffset == 4.5,
              host.presentations.last?.layout.layoutRevision == layoutRevBeforeScroll else {
            throw Failure("Scroll + subrow must update Core scroll & transform without bumping layoutRevision")
        }

        // scrollToBottom atomically cancels inertia, clears subrowOffset, and returns to live bottom.
        let cancelsBefore = host.cancelScrollInertiaCount
        ctrl.scrollToBottom()
        guard !ctrl.state.scroll.isUserScrolling,
              host.cancelScrollInertiaCount == cancelsBefore + 1,
              host.presentations.last?.transform.subrowOffset == 0 else {
            throw Failure("scrollToBottom must cancel inertia, zero subrowOffset, and jump to bottom")
        }

        // IME composition updates presentation only without writing to transport or bumping layoutRevision.
        let writesBeforeIME = (await transport.acceptedWrites).count
        let comp = TerminalIMEComposition(text: "nihao", selectedUTF16Range: 0..<5)
        host.eventReceiver?.hostView(host, didUpdateIMEComposition: comp)
        guard host.presentations.last?.interaction.ime == comp,
              host.presentations.last?.layout.layoutRevision == layoutRevBeforeScroll,
              (await transport.acceptedWrites).count == writesBeforeIME else {
            throw Failure("IME composition must stay presentation-only")
        }

        // Single-owner search generation shared with ⌘G / ⇧⌘G shortcuts.
        let found = await ctrl.search(TerminalSearchQuery(text: "match-token"))
        guard found.status == .ready, found.matchCount == 80, ctrl.searchSummary == found else {
            throw Failure("Expected 80 search matches, got \(found)")
        }
        let nextHit = await ctrl.moveSearch(.next)
        guard nextHit.generation == found.generation,
              nextHit.currentIndex != found.currentIndex,
              ctrl.searchSummary == nextHit else {
            throw Failure("moveSearch must reuse single owned generation")
        }

        // B -> C presentation events & workspace shortcuts & snippets.
        host.eventReceiver?.hostView(host, didTriggerShortcut: .toggleSearch)
        guard let ev = ctrl.pendingPresentationEvent, ev.kind == .toggleSearch else {
            throw Failure("Expected .toggleSearch presentation event")
        }
        ctrl.consumePresentationEvent(id: ev.id &+ 1)
        guard ctrl.pendingPresentationEvent == ev else { throw Failure("Wrong ID cleared presentation event") }
        ctrl.consumePresentationEvent(id: ev.id)
        guard ctrl.pendingPresentationEvent == nil else { throw Failure("Matching ID did not clear presentation event") }

        host.eventReceiver?.hostView(host, didTriggerShortcut: .focusSplitNeighbor(.right))
        guard workspace.shortcuts == [.focusSplitNeighbor(.right)] else {
            throw Failure("Workspace shortcut not forwarded")
        }

        let paramSnip = TerminalSnippet(title: "Logs", commandTemplate: "tail -f {{file:/var/log/a}}", autoExecute: true)
        let plainSnip = TerminalSnippet(title: "Uptime", commandTemplate: "uptime", autoExecute: false)
        ctrl.syncCustomSnippets([paramSnip, plainSnip])
        guard host.customSnippets.count == 2 else { throw Failure("Custom snippets not pushed to host view") }
        host.eventReceiver?.hostView(host, didSelectCustomSnippet: host.customSnippets[0])
        guard ctrl.pendingPresentationEvent?.kind == .openSnippets(parameterSnippet: paramSnip) else {
            throw Failure("Parameterized snippet did not emit .openSnippets")
        }

        // Localhost link -> .openPortForward; external link -> platformAdapter.openExternalURL.
        let localURL = URL(string: "http://127.0.0.1:8080/health")!
        host.eventReceiver?.hostView(host, didActivateLink: localURL)
        guard ctrl.pendingPresentationEvent?.kind == .openPortForward(port: 8080) else {
            throw Failure("Localhost link must emit .openPortForward(port: 8080)")
        }
        let extURL = URL(string: "https://example.com")!
        host.eventReceiver?.hostView(host, didActivateLink: extURL)
        guard adapter.openedURLs == [extURL] else { throw Failure("External URL not opened via platform adapter") }

        // Async text snapshot captures scrollback off main thread.
        let snapshot = await ctrl.captureTextSnapshot(maxScrollbackLines: 100)
        guard snapshot.scrollbackText.contains("log-entry-80") else {
            throw Failure("captureTextSnapshot missing recent output")
        }

        // Loss of write permission clears uncommitted IME composition (§6).
        let imeClearsBefore = host.clearIMECount
        await transport.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive")))
        try await waitUntil(description: "observer loss of write clears IME") {
            !ctrl.state.canWrite && host.clearIMECount > imeClearsBefore
        }

        await ctrl.detach()
    }
}
#endif
