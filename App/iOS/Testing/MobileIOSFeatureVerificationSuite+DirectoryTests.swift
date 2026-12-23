#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import UIKit

extension MobileIOSFeatureVerificationSuite {
    @MainActor
    final class DirectoryFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = FakeConnectionService(defaultRoute: .init(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
        let registry = MobileTerminalWindowRenderRegistry()
        let appearance = TerminalAppearanceStore.makeIsolated(suiteName: UUID().uuidString)
        let trust: MobileTerminalTrustContext
        let checkpoints: TerminalCheckpointStore
        var peers = [MeshPeerRuntimeStatus]()
        lazy var store = TerminalStore(
            appearanceStore: appearance, windowRenderProvider: registry,
            checkpoints: checkpoints, layoutStore: .init(directoryURL: root.appendingPathComponent("layout")),
            connectionServiceProvider: { [service] in service },
            peerListProvider: { [unowned self] in peers }
        )

        init() throws {
            checkpoints = TerminalCheckpointStore(directory: root.appendingPathComponent("cp"))
            trust = try makeVerifiedTrust(accountUserID: "directory", checkpoints: checkpoints).trust
        }

        func peer(_ node: String, online: Bool) -> MeshPeerRuntimeStatus {
            .init(node: MeshNodeInfo(id: node, name: "Mac Studio", online: online, allowHostPTY: true))
        }

        func host(_ pty: String, node: String = "mac", guest: Bool = false) async throws {
            let route = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date())
            let payload: [String: Any] = [
                "ptySessionId": pty, "shellGeneration": 1, "name": pty, "nameIsDefault": false,
                "opener": ["kind": guest ? "share" : "ownDevice", "deviceName": "iPad", "shareId": "share"],
                "route": try JSONSerialization.jsonObject(with: JSONEncoder().encode(route)),
                "attachments": [], "cols": 80, "rows": 24, "baseOffset": 0, "currentOffset": 0,
                "exited": false, "createdAt": Date().timeIntervalSinceReferenceDate - 600,
                "lastActivityAt": Date().timeIntervalSinceReferenceDate
            ]
            let info = try JSONDecoder().decode(AirTTYPTYSessionInfo.self, from: JSONSerialization.data(withJSONObject: payload))
            await service.fakePTYSessions.insert(info, peerNodeID: node)
        }

        func seed(_ pty: String?, server: UUID = UUID(),
                  transport: FakeTerminalPTYTransport = FakeTerminalPTYTransport()) async throws -> MobileTerminalSessionController {
            let target = pty == nil
                ? AirTTYConnectionTarget(serverID: server.uuidString, host: "198.51.100.1", port: 22, username: "ops")
                : AirTTYConnectionTarget(serverID: server.uuidString, peerNodeID: "mac", peerService: .peer)
            let controller = MobileTerminalSessionController(
                title: pty ?? "直连", subtitle: "Mac Studio", serverID: server, target: target, credentialSource: nil,
                transport: transport, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: checkpoints, checkpointing: store.trustContext?.checkpointContext(for: target),
                hostingResolver: MobileHostingResolver(target: target)
            )
            store.registerSession(controller)
            try await connectLive(controller, transport: transport, ptySessionID: pty,
                route: pty == nil ? nil : .init(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()))
            await controller.saveCheckpoint()
            return controller
        }
    }

    static func runDirectoryChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await runDirectoryReworkChecks(checkAsync: checkAsync)
        await checkAsync("06D Q2 unopened terminate deletes checkpoint") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let ctrl = try await f.seed("build")
            await f.store.detachSession(id: ctrl.id)
            await f.store.refreshRecoveryEntries()
            guard let entry = f.store.recoverySnapshot.activeEntries.first,
                  let target = f.store.managementTarget(entry),
                  await f.store.manage(.terminate, target: target) == .forgotten,
                  try await f.service.ptySessions.list(peerNodeID: "mac").isEmpty,
                  try await f.checkpoints.all(for: f.trust.login).isEmpty else {
                throw TestFailure("host and local history must both be removed")
            }
        }
        await checkAsync("06D offline history resumes in the same pane and Core") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: false)]
            await f.store.activateVerifiedAccount(f.trust)
            let ctrl = try await f.seed("build")
            await f.store.detachSession(id: ctrl.id)
            await f.store.refreshRecoveryEntries()
            guard let entry = f.store.recoverySnapshot.activeEntries.first,
                  let id = await f.store.recover(entry.id, presentWorkspace: false),
                  let opened = f.store.session(for: id) else { throw TestFailure("missing history") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "offline history ready") {
                opened.state.isHistoryOnly
            }
            guard f.service.openedPTYRequests.isEmpty else { throw TestFailure("offline transport started") }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.refreshRecoveryEntries()
            guard let live = f.store.recoverySnapshot.activeEntries.first,
                  await f.store.recover(live.id, presentWorkspace: false) == id,
                  f.store.sessions.count == 1, f.store.session(for: id)?.core === opened.core,
                  !opened.state.isHistoryOnly else { throw TestFailure("original pane is still history-only") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "original PTY attached") {
                if case .attached = opened.state.link { return true }
                return false
            }
            guard f.service.openedPTYRequests.map({ $0.resume?.ptySessionID }) == ["build"],
                  f.service.openedPTYRequests.first?.resume?.attachIntent == .observe else {
                throw TestFailure("Expected exactly one observe, no new shell")
            }
        }
        await checkAsync("06D unverified node is absent, direct host ownership persisted") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            await f.store.activateVerifiedAccount(f.trust)
            let ctrl = try await f.seed("private")
            await f.store.detachSession(id: ctrl.id)
            await f.store.refreshRecoveryEntries()
            guard f.store.recoverySnapshot.activeEntries.isEmpty else { throw TestFailure("unknown node exposed") }
            let direct = try await f.seed(nil)
            guard try await f.checkpoints.all(for: f.trust.login).contains(where: {
                $0.checkpoint?.sessionID == direct.id && $0.checkpoint?.serverID == direct.serverID?.uuidString
            }) else { throw TestFailure("missing serverID") }
        }
        await checkAsync("06D unique verified deep link, search and host rename") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true), f.peer("lab", online: true)]
            try await f.host("deploy")
            try await f.host("deploy", node: "lab")
            try await f.host("visitor", guest: true)
            await f.store.activateVerifiedAccount(f.trust)
            guard f.store.uniqueEntry(sessionID: "deploy", nodeID: nil) == nil,
                  f.store.uniqueEntry(sessionID: nil, nodeID: "mac") == nil,
                  f.store.uniqueEntry(sessionID: "deploy", nodeID: "other") == nil,
                  f.store.uniqueEntry(sessionID: "visitor", nodeID: "mac") == nil,
                  f.service.openedPTYRequests.isEmpty,
                  let row = f.store.uniqueEntry(sessionID: "deploy", nodeID: "mac"),
                  let visitor = f.store.recoverySnapshot.activeEntries.first(where: { $0.isShareGuest }),
                  visitor.row.actions == [.terminate], await f.store.recover(visitor.id) == nil else {
                throw TestFailure("Ambiguous, visitor or wrong-host navigation was allowed")
            }
            try await f.store.rename(row.id, to: "release")
            guard f.store.entry(for: row.id)?.title == "release",
                  try await f.service.ptySessions.list(peerNodeID: "lab").first?.name == "deploy",
                  let target = f.store.managementTarget(visitor),
                  await f.store.manage(.terminate, target: target) == .forgotten,
                  try await f.service.ptySessions.list(peerNodeID: "mac").map(\.name) == ["release"] else {
                throw TestFailure("Wrong PTY or node changed")
            }
        }
        await checkAsync("06D C8 C15 Q2 open and unopened forget, host purge and layout isolation") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            for pty in ["open", "unopened", "running"] { try await f.host(pty) }
            await f.store.activateVerifiedAccount(f.trust)
            let direct = try await f.seed(nil)
            guard direct.directoryActions == [.focus, .closeDisplay] else { throw TestFailure("Live direct management") }
            for pty in ["open", "unopened"] {
                let ctrl = try await f.seed(pty)
                if pty == "unopened" { await f.store.detachSession(id: ctrl.id) }
                await f.store.refreshRecoveryEntries()
                guard let row = f.store.uniqueEntry(sessionID: pty, nodeID: "mac"),
                      let target = f.store.managementTarget(row),
                      await f.store.manage(.forgetHistory, target: target) == .forgotten,
                      f.store.session(for: ctrl.id) == nil, f.store.entry(for: row.id)?.row.checkpoint == nil,
                      f.store.entry(for: row.id)?.row.actions.contains(.attach) == true else {
                    throw TestFailure("Forget failed to preserve only the process for \(pty)")
                }
            }
            let id = UUID()
            let running = try await f.seed("running", server: id)
            try await f.store.removeHost(id)
            guard f.store.session(for: direct.id) === direct, f.store.session(for: running.id) == nil,
                  try await f.checkpoints.all(for: f.trust.login).compactMap({ $0.checkpoint?.sessionID }) == [direct.id],
                  try f.store.layoutStore.load(for: f.trust.accountID)?.sessionHints.contains(where: { $0.serverID == id }) == false,
                  try await f.service.ptySessions.list(peerNodeID: "mac").count == 3 else {
                throw TestFailure("Purge leaked layout, deleted another host or ended PTY")
            }
        }
        await checkAsync("06D guest tab only, no rename or revoke, guest termination") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [.init(node: .init(id: "mac", name: "Shared", online: true, allowHostPTY: true, isSharedWithMe: true))]
            try await f.host("mine", guest: true)
            await f.store.activateVerifiedAccount(f.trust)
            guard f.store.recoverySnapshot.entries.isEmpty else { throw TestFailure("Unopened guest leaked") }
            let tab = try await f.seed("mine")
            guard let row = f.store.uniqueEntry(sessionID: "mine", nodeID: "mac"),
                  tab.directoryActions == [.focus, .detach, .terminate, .forgetHistory],
                  let target = f.store.managementTarget(row),
                  await f.store.manage(.terminate, target: target) == .forgotten,
                  try await f.service.ptySessions.list(peerNodeID: "mac").isEmpty else {
                throw TestFailure("Guest permission mismatch")
            }
        }
        await checkAsync("06D missing link prompts without creating a session") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: f.appearance,
                terminalCheckpointStore: f.checkpoints, terminalLayoutStore: f.store.layoutStore,
                authKeychainStore: MobileKeychainStore(service: "directory-links", backend: IsolatedMemoryKeychainBackend()))
            await model.terminalStore.activateVerifiedAccount(f.trust)
            guard let terminal = URL(string: "\(BrandConstants.urlScheme)://terminal"),
                  model.handleCockpitURL(terminal), model.selectedTab == .terminal else {
                throw TestFailure("Bare terminal URL must navigate to the tab")
            }
            model.selectedTab = .inbox
            model.openTerminalFromIdentifier(sessionID: "missing", nodeID: "mac")
            try await MobileTerminalSessionControllerTests.waitUntil(description: "missing session prompt") {
                model.terminalStore.directory.missingSession
            }
            guard model.selectedTab == .terminal, !model.isPresentingTerminal, model.terminalStore.sessions.isEmpty else {
                throw TestFailure("Missing link opened a terminal")
            }
        }
        await checkAsync("06D rejected termination keeps history, authoritative absence has no exit code") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let tab = try await f.seed("build")
            await f.store.refreshRecoveryEntries()
            guard let row = f.store.recoverySnapshot.activeEntries.first, let target = f.store.managementTarget(row)
                else { throw TestFailure("missing hosted tab") }
            try await f.service.ptySessions.terminate(ptySessionID: "build", peerNodeID: "mac")
            guard case .denied = await f.store.manage(.terminate, target: target),
                  let history = f.store.recoverySnapshot.historyEntries.first,
                  history.openSessionID == tab.id, history.row.lastDenial != nil,
                  history.row.liveness == .ended(exitCode: nil), history.row.actions.contains(.reconnectNew),
                  try await f.checkpoints.all(for: f.trust.login).count == 1 else {
                throw TestFailure("Termination rejection lost history or fabricated an exit code")
            }
        }
        await checkAsync("06D new attachment invalidates earlier empty host list") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            await f.store.activateVerifiedAccount(f.trust)
            try await f.host("created")
            let tab = try await f.seed("created")
            try await MobileTerminalSessionControllerTests.waitUntil(description: "new host listing after attach") {
                f.store.recoverySnapshot.activeEntries.first?.row.hostInfo?.ptySessionID == "created"
            }
            guard tab.directoryActions.contains(.terminate) else { throw TestFailure("New process appeared ended") }
        }
        await checkAsync("06D transport EOF with live owner listing reattaches in place") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let transport = FakeTerminalPTYTransport()
            let tab = try await f.seed("build", transport: transport)
            await transport.inject(.ended(exitCode: nil, error: nil))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "connection EOF") {
                if case .ended = tab.state.link { return true }
                return false
            }
            await f.store.refreshRecoveryEntries()
            guard let row = f.store.recoverySnapshot.activeEntries.first, row.row.actions.contains(.attach),
                  await f.store.recover(row.id, presentWorkspace: false) == tab.id,
                  f.store.sessions.count == 1 else { throw TestFailure("Reattach rejected the disconnected pane") }
            guard let resumed = f.store.session(for: tab.id) else { throw TestFailure("Lost original pane") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "existing PTY resumed") {
                switch resumed.state.link {
                case .attached, .ended: return true
                default: return false
                }
            }
            guard case .attached = resumed.state.link,
                  f.service.openedPTYRequests.map({ $0.resume?.ptySessionID }) == ["build"] else {
                throw TestFailure("Expected a single PTY restore, got \(resumed.state.link)")
            }
        }
        await checkAsync("06D open termination retries local deletion without killing replacement") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let tab = try await f.seed("build")
            await f.store.refreshRecoveryEntries()
            guard let entry = f.store.recoverySnapshot.activeEntries.first,
                  let target = f.store.managementTarget(entry) else { throw TestFailure("Missing open target") }
            let dir = f.root.appendingPathComponent("cp").path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
            let outcome = await f.store.manage(.terminate, target: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            guard outcome == .removalFailed(hostExitConfirmed: true), f.store.session(for: tab.id) == nil,
                  let retry = f.store.entry(for: entry.id), retry.row.actions == [.retryRemoval],
                  let next = f.store.managementTarget(retry) else { throw TestFailure("Lost open deletion failure") }
            try await f.host("build")
            guard await f.store.manage(.retryRemoval, target: next) == .forgotten,
                  try await f.checkpoints.all(for: f.trust.login).isEmpty,
                  try await f.service.ptySessions.list(peerNodeID: "mac").count == 1 else {
                throw TestFailure("Retry must only delete local history")
            }
        }
        await checkAsync("06D R1 unreadable checkpoint blocks attach until original UUID can be restored") {
            let f = try DirectoryFixture()
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(f.root) }
            f.peers = [f.peer("mac", online: true)]
            try await f.host("build")
            await f.store.activateVerifiedAccount(f.trust)
            let tab = try await f.seed("build")
            await f.store.detachSession(id: tab.id)
            guard let row = f.store.recoverySnapshot.activeEntries.first,
                  let file = try FileManager.default.contentsOfDirectory(at: f.root.appendingPathComponent("cp"),
                    includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "checkpoint" }) else {
                throw TestFailure("Missing checkpoint")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            let opened = await f.store.recover(row.id, presentWorkspace: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            guard opened == nil, f.store.directory.error?.contains("重试") == true,
                  f.store.sessions.isEmpty, f.service.openedPTYRequests.isEmpty else {
                throw TestFailure("Unreadable history must not create another pane or start a transport")
            }
            await f.store.refreshRecoveryEntries()
            guard await f.store.recover(row.id, presentWorkspace: false) == tab.id,
                  let restored = f.store.session(for: tab.id) else { throw TestFailure("Lost original UUID") }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "restore original PTY") {
                if case .attached = restored.state.link { return true }
                return false
            }
            guard f.service.openedPTYRequests.map({ $0.resume?.ptySessionID }) == ["build"],
                  let current = f.store.entry(for: row.id), let target = f.store.managementTarget(current),
                  await f.store.manage(.forgetHistory, target: target) == .forgotten,
                  try await f.checkpoints.all(for: f.trust.login).isEmpty,
                  try await f.service.ptySessions.list(peerNodeID: "mac").count == 1 else {
                throw TestFailure("Forget after recovery left an orphan or killed the PTY")
            }
        }
        await checkAsync("06D forget has no combined terminate action") {
            guard TerminalLifecycleConfirmationSpec.forgetHistoryOnly(title: "build").actions.map(\.kind)
                == [.forgetHistoryOnly, .cancel] else { throw TestFailure("unexpected destructive alternative") }
        }
    }
}
#endif
