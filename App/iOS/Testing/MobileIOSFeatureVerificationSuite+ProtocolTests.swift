#if DEBUG
import Foundation
import SSHMonCore
import SwiftTerm

extension MobileIOSFeatureVerificationSuite {
    static func runProtocolAndLifecycleChecks(check: (String, () throws -> Void) -> Void) {
        check("8. Terminal Activity Detection & On-Demand Mesh Hibernation") {
            guard let approvalProbe = TerminalScreenActivityProbe.analyzeViewport(
                text: "Vite ready at http://localhost:5173/\nDo you want to proceed?\n❯ 1. Yes\n  2. No"
            ), approvalProbe.activity.isWaitingApproval, approvalProbe.detectedLocalhostPort == 5173 else {
                throw TestFailure("AI approval / localhost port detection failed")
            }

            let idlePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 0,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            let activePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 1,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            guard idlePolicy.shouldHibernate && !activePolicy.shouldHibernate && activePolicy.requiresAwakeMesh else {
                throw TestFailure("On-demand Mesh hibernation policy mismatch")
            }
        }
    }

    static func runRoutingAndFleetChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("New subnet session requires an exit node and forwards it to the SSH target") {
            @MainActor func draft(_ exitID: String, mode: MeshPeerRouteMode? = .subnet) throws -> ServerDefinition {
                try NewTerminalSessionSheet.makeSSHServer(
                    name: "", host: "db.internal", port: 2222, username: "ops", authentication: .password,
                    jumpChannelID: nil, peerMode: mode, peerID: exitID
                )
            }
            for missing in ["", " \n "] {
                do { _ = try draft(missing); throw TestFailure("Missing exit node accepted") }
                catch MobileBridgeError.message(let message)
                    where message == String(localized: "请选择作为内网穿透出口的组网节点。") {}
            }
            guard try draft("exit-01", mode: nil).peerNodeID == nil else {
                throw TestFailure("Direct SSH inherited a previously selected exit node")
            }
            let server = try draft(" exit-01 ")
            let target = try FleetStore(dataRoot: .memory()).configuration.connectionTarget(for: server, hasInlinePrivateKey: false)
            guard server.validationMessage == nil, server.peerRouteMode == .subnet,
                  server.peerNodeID == "exit-01", target.peerNodeID == "exit-01", target.peerService == .subnet,
                  target.host == "db.internal", target.port == 2222,
                  MobileHostingResolver.resolveTargetHosting(for: target) == .inProcess else {
                throw TestFailure("Expected subnet SSH via exit-01 to db.internal:2222 with .inProcess hosting")
            }
        }

        check("Route summaries share the badge language for pending, disconnected and reconnecting states") {
            let cases: [(AirTTYRouteBadgeState, String, String)] = [
                (.observing, "等待路由", "Waiting for route"),
                (.disconnected, "已断开", "Disconnected"),
                (.reconnecting(waitedSeconds: 3), "正在重新连接…", "Reconnecting…"),
            ]
            for (state, zh, en) in cases {
                let source = AirTTYRouteBadgeSource(route: nil, state: state)
                guard source.summary(languageCode: "ZH-Hant-TW") == zh,
                      source.summary(languageCode: "fr-FR") == en else {
                    throw TestFailure("Unexpected language for \(state)")
                }
            }
        }

        check("Saved SSH routes require a supported configured jump channel and strict hosting classification") {
            let parent = SSHJumpChannel(host: "bastion.example.invalid", username: "ops")
            let child = SSHJumpChannel(host: "nested.example.invalid", username: "ops", parentJumpChannelID: parent.id)
            let direct = ServerDefinition(host: "direct.example.invalid", username: "ops")
            let singleHop = ServerDefinition(host: "internal.example.invalid", username: "ops", jumpChannelID: parent.id)
            let missing = ServerDefinition(host: "missing.example.invalid", username: "ops", jumpChannelID: UUID())
            let nested = ServerDefinition(host: "nested-target.example.invalid", username: "ops", jumpChannelID: child.id)
            let mixed = ServerDefinition(host: "mesh-target.example.invalid", username: "ops", jumpChannelID: parent.id, peerNodeID: "test-mesh-peer")
            let native = ServerDefinition(name: "node", peerNodeID: "test-peer", isPeerSelfHost: true)
            let hostSSH = ServerDefinition(host: ServerDefinition.hostSSHPlaceholderHost, username: "ops", peerNodeID: "test-host-ssh", peerRouteMode: .hostSSH)
            let store = FleetStore(dataRoot: .memory())
            store.configureForPreview(
                localServers: [direct, singleHop, missing, nested, mixed, native, hostSSH],
                jumpChannels: [parent, child], isDemoMode: store.isDemoMode
            )
            let daemon = MeshDaemonStatus()
            guard let ssh = store.resolveConnectionTarget(for: direct.id, daemonStatus: daemon)?.connectionTarget,
                  MobileHostingResolver.resolveTargetHosting(for: ssh) == .inProcess,
                  let peer = store.resolveConnectionTarget(for: native.id, daemonStatus: daemon)?.connectionTarget,
                  MobileHostingResolver.resolveTargetHosting(for: peer) == .peerDaemon(nodeID: "test-peer"),
                  let user = store.resolveConnectionTarget(for: hostSSH.id, daemonStatus: daemon)?.connectionTarget,
                  MobileHostingResolver.resolveTargetHosting(for: user) == .inProcess,
                  let jump = store.resolveConnectionTarget(for: singleHop.id, daemonStatus: daemon),
                  jump.connectionTarget.jumpChain?.last?.id == parent.id.uuidString.lowercased() else {
                throw TestFailure("Expected direct, single-hop, native and host SSH targets to resolve")
            }
            for server in [missing, nested, mixed] {
                guard store.resolveConnectionTarget(for: server.id, daemonStatus: daemon) == nil,
                      store.connectionConfigurationError(for: server.id) != nil else {
                    throw TestFailure("Expected route diagnostic for unsupported jump configuration")
                }
            }
        }

        await checkAsync("Fleet identifies hosts and uses only active session and Q52 observations") {
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
            model.authStore.configureForPreview(serverURL: nil)
            let node = MeshNodeInfo(id: "peer-a", name: "Workstation")
            let ssh = ServerDefinition(name: node.name, host: "workstation.local", username: "ops")
            let native = ServerDefinition(name: node.name, peerNodeID: node.id, isPeerSelfHost: true)
            let subnet = ServerDefinition(host: "192.168.1.7", username: "ops", peerNodeID: node.id)
            let observed = AirTTYRoute(kind: .meshRelay, engine: .netd, peerService: .peer, observedAt: .now)
            let peer = MeshPeerRuntimeStatus(node: node, route: observed)
            model.fleetStore.configureForPreview(localServers: [ssh, native, subnet])
            model.authStore.applyDaemonStatus(.init(peers: [peer]))
            guard model.routeSource(for: ssh.id).state == .hidden,
                  model.routeSource(for: subnet.id).state == .hidden,
                  model.routeSource(for: native.id).route == observed,
                  model.routeSource(for: peer).summary(languageCode: "zh") == "Mesh 中继" else {
                throw TestFailure("Idle SSH hosts must not inherit a route from a peer or an endpoint")
            }
            let target = AirTTYConnectionTarget(serverID: native.id.uuidString, peerNodeID: node.id, peerService: .peer)
            let tr = FakeTerminalPTYTransport()
            let terminal = MobileTerminalSessionController(
                title: node.name, subtitle: node.id, serverID: native.id, target: target,
                credentialSource: nil, transport: tr, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: model.windowRenderRegistry),
                appearanceStore: model.terminalAppearanceStore, checkpoints: model.terminalCheckpointStore,
                checkpointing: nil, hostingResolver: MobileHostingResolver(target: target)
            )
            terminal.start()
            model.terminalStore.registerSession(terminal)
            guard model.routeSource(for: peer).summary(languageCode: "zh") == "等待路由" else {
                throw TestFailure("An active terminal must not fall back to Q52")
            }
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 0, peerService: .peer, observedAt: .now)
            let service = FakeConnectionService()
            await service.emitRouteUpdate(route, forSession: "terminal")
            terminal.sessionSnapshot = await service.events.current.sessions["terminal"]
            guard model.routeSource(for: peer).route == route, model.routeSource(for: ssh.id).state == .hidden else {
                throw TestFailure("Only the matching node may inherit the terminal route")
            }
            let streamID = UUID()
            let transfer = AirTTYRoute(kind: .meshDirect, engine: .netd, peerService: .peer, observedAt: .distantPast)
            await service.emitRouteUpdate(transfer, forSession: "sftp")
            let snapshot = await service.events.current.sessions["sftp"]
            model.fleetStore.activeStreams[streamID] = .init(hostID: nil, peerID: node.id, snapshot: snapshot)
            guard model.routeSource(for: native.id).route == transfer else {
                throw TestFailure("The last received route must win across terminal and SFTP streams")
            }
            await service.emitRouteUpdate(route, forSession: "terminal")
            terminal.sessionSnapshot = await service.events.current.sessions["terminal"]
            guard model.routeSource(for: native.id).route == route else {
                throw TestFailure("A repeat observation must refresh the host even if the terminal route did not change")
            }
            await tr.inject(.ended(exitCode: 0, error: nil))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "terminal ended") {
                if case .ended = terminal.state.link { return true }
                return false
            }
            guard model.routeSource(for: native.id).route == transfer else {
                throw TestFailure("The remaining stream must supply the host route after the terminal closes")
            }
            model.fleetStore.activeStreams.removeValue(forKey: streamID)
            model.authStore.applyDaemonStatus(.init())
            guard model.routeSource(for: native.id).summary(languageCode: "zh") == "已断开" else {
                throw TestFailure("Ended terminals must release their node's route")
            }
        }

        check("SSH jump deletion protects saved host and upstream references") {
            let referenced = SSHJumpChannel(host: "referenced.example.invalid", username: "ops")
            let upstream = SSHJumpChannel(host: "upstream.example.invalid", username: "ops")
            let child = SSHJumpChannel(host: "child.example.invalid", username: "ops", parentJumpChannelID: upstream.id)
            let server = ServerDefinition(host: "internal.example.invalid", username: "ops", jumpChannelID: referenced.id)
            let store = FleetStore(dataRoot: .memory())
            store.configureForPreview(localServers: [server], jumpChannels: [referenced, upstream, child], isDemoMode: store.isDemoMode)
            guard store.jumpChannelDeletionError(for: referenced.id) != nil,
                  store.jumpChannelDeletionError(for: upstream.id) != nil,
                  store.jumpChannelDeletionError(for: child.id) == nil else {
                throw TestFailure("Expected deletion to check saved host and upstream references")
            }
        }
    }
}
#endif
