import Foundation
import SSHMonSSHMac
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class P209PullMacTests: XCTestCase {
    private let suite = "P209PullMacTests.\(UUID())"
    private let store = RW1MacSecretStore()
    private let service = FakeConnectionService()

    private func load(_ server: ServerDefinition? = nil, jump: SSHJumpChannel? = nil) throws -> AppModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if let server {
            defaults.set(try JSONEncoder().encode([server]), forKey: "servers.v1")
            if let jump { defaults.set(try JSONEncoder().encode([jump]), forKey: "ssh.jump-channels.v1") }
            let name = suite
            addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        }
        return AppModel(isDemo: false, autoLaunchMeshDaemon: false, customDefaults: defaults,
                        connectionService: service, sshMaterialStorage: .init(interactive: store, silent: store))
    }

    private func revisions(_ model: AppModel) throws -> AirTTYSourceRevisions {
        let server = try XCTUnwrap(model.servers.first)
        let target = try server.sshConfiguration().connectionTarget { _ in .init() }
        return model.credentialBindingRegistry.snapshot(for: target).revisions
    }

    private func waitForSave(_ model: AppModel) async {
        guard model.isUpdatingServers else { return }
        await withCheckedContinuation { done in
            withObservationTracking { _ = model.isUpdatingServers } onChange: { done.resume() }
        }
    }

    func testJumpStagingDoesNotExposeReplacementOnInterruptedPublish() throws {
        var jump = SSHJumpChannel(host: "a.test", username: "ops", authentication: .password)
        var host = ServerDefinition(host: "target.test", username: "ops")
        host.jumpChannelID = jump.id
        let model = try load(host, jump: jump)
        try model.saveJumpChannel(jump, password: "A", passphrase: nil)
        let before = try revisions(model)
        let config = try XCTUnwrap(model.jumpChannels.first).configuration(useSavedCredentials: true)
        let store = self.store
        let reads = RW1Box<[String?]>([])
        store.afterSave = { value in
            guard value == "B" else { return }
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                let answer = AirTTYMacCredentials.resolveEndpointCredentials(for: config, credentialStore: store)
                reads.mutate { $0.append(answer?.password) }
            }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { store.afterSave = nil }
        jump.host = "b.test"
        XCTAssertThrowsError(try model.saveJumpChannel(jump, password: "B", passphrase: nil))
        XCTAssertEqual(reads.value, Array(repeating: "A", count: 16))
        let restarted = try load()
        XCTAssertEqual(try revisions(restarted), before)
        let saved = try XCTUnwrap(restarted.jumpChannels.first)
        XCTAssertEqual(saved.host, "a.test")
        XCTAssertEqual(AirTTYMacCredentials.resolveEndpointCredentials(
            for: saved.configuration(useSavedCredentials: true), credentialStore: store)?.password, "A")
    }

    func testPublishedJumpRetainsOnlyPinnedOldMaterial() throws {
        var jump = SSHJumpChannel(host: "a.test", username: "ops", authentication: .password)
        var host = ServerDefinition(host: "target.test", username: "ops")
        host.jumpChannelID = jump.id
        let model = try load(host, jump: jump)
        try model.saveJumpChannel(jump, password: "A", passphrase: nil)
        let a = try XCTUnwrap(model.jumpChannels.first)
        let field = AirTTYCredentialRef.jump(jump.id).passwordAccount
        let key = try XCTUnwrap(CredentialRevisionStore.account(field, revision: try XCTUnwrap(a.credentialRevision)))
        let config = try XCTUnwrap(model.servers.first).sshConfiguration(jumpChain: [a])
        let target = try config.connectionTarget(credentialStore: store)
        var pin: AirTTYAuthSnapshot? = model.credentialBindingRegistry.snapshot(for: target)
        var source: (any AirTTYCredentialSource)? = config.credentialSource(
            target: target, registry: model.credentialBindingRegistry, credentialStore: store)
        XCTAssertTrue(try XCTUnwrap(source).isCurrent(for: target))
        jump.host = "b.test"
        try model.saveJumpChannel(jump, password: "B", passphrase: nil)
        XCTAssertFalse(try XCTUnwrap(source).isCurrent(for: target))
        XCTAssertEqual(try store.read(reference: key), "A")
        XCTAssertNil(try store.read(reference: field))
        let b = try XCTUnwrap(load().jumpChannels.first)
        XCTAssertEqual(b.host, "b.test")
        XCTAssertEqual(AirTTYMacCredentials.resolveEndpointCredentials(for: b.configuration(), credentialStore: store)?.password, "B")
        source = nil
        XCTAssertEqual(try store.read(reference: key), "A")
        XCTAssertFalse(model.credentialBindingRegistry.isCurrent(try XCTUnwrap(pin), target: target))
        pin = nil
        XCTAssertNil(try store.read(reference: key))
    }

    func testLegacyColdStartAndReplacement() throws {
        let jump = SSHJumpChannel(host: "jump.test", username: "ops", authentication: .password)
        var host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        host.jumpChannelID = jump.id
        let model = try load(host, jump: jump)
        let before = try revisions(model)
        XCTAssertEqual(before.hops.count, 1)
        XCTAssertEqual(try revisions(load()), before)
        try model.saveJumpChannel(jump, password: "B", passphrase: nil)
        let after = try revisions(model)
        XCTAssertNotEqual(before.hops, after.hops)
        XCTAssertEqual(before.target, after.target)
        XCTAssertEqual(try revisions(load()), after)
        try model.writeSSHMaterial(for: .server(host.id)) { try $0.save(password: "new", for: .server(host.id)) }
        let changed = try revisions(model)
        XCTAssertNotEqual(changed.target, after.target)
        XCTAssertEqual(try revisions(load()), changed)
    }

    func testEditsKeepTerminalAndPublishFreshConfiguration() async throws {
        var jump = SSHJumpChannel(host: "jump.test", username: "ops", authentication: .password)
        var host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        host.jumpChannelID = jump.id
        let model = try load(host, jump: jump)
        let terminal = try XCTUnwrap(model.terminalSession(for: host.id))
        let original = try revisions(model)
        jump.host = "other.test"
        await withCheckedContinuation { done in
            model.saveJumpChannel(jump) { done.resume() }
        }
        XCTAssertTrue(model.existingTerminalSession(for: host.id) === terminal)
        let edited = try revisions(model)
        XCTAssertNotEqual(edited.hops, original.hops)
        XCTAssertEqual(edited.target, original.target)
        XCTAssertEqual(try revisions(load()), edited)
        host.host = "new.test"
        model.save(server: host)
        await waitForSave(model)
        XCTAssertTrue(model.existingTerminalSession(for: host.id) === terminal)
        XCTAssertTrue(service.recordedEvictServerIDs.isEmpty)
        XCTAssertNotEqual(try revisions(model).target, original.target)
        XCTAssertEqual(try revisions(load()), try revisions(model))
        let fresh = try XCTUnwrap(model.createAdditionalTerminalSession(for: host.id))
        XCTAssertEqual(try fresh.connectionTarget().host, "new.test")
    }

    func testFirstPersistenceEnablesRecoveryWithoutChangingAuthentication() async throws {
        let host = ServerDefinition(host: "target.test", username: "ops", authentication: .password, usesSSHConfig: false)
        let model = try load(host)
        let config = try XCTUnwrap(model.servers.first).sshConfiguration()
        let target = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: target, registry: model.credentialBindingRegistry, credentialStore: store)
        let snapshot = source.snapshot
        let prompt = AirTTYCredentialPrompt(
            kind: .credential, promptID: "p", flightID: "f", attemptID: "a", requestIDs: ["r"], serverID: target.serverID,
            endpoint: .init(index: 0, role: "target", recordID: target.serverID, host: target.host, port: 22, username: "ops"),
            credentialRevision: try XCTUnwrap(snapshot.revisions.target), need: [.password])
        let empty = try await source.credentials(for: prompt, target: target, context: .init(source: .foreground))
        XCTAssertNil(empty)
        let tx = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "A", reference: .server(host.id), target: target, jumpHop: nil, snapshot: snapshot))
        XCTAssertEqual(try model.commitConfirmedPassword("A", transaction: tx), .written)
        XCTAssertEqual(try revisions(model), snapshot.revisions)
        XCTAssertTrue(source.isCurrent(for: target))
        let recovered = try await source.credentials(for: prompt, target: target, context: .init(source: .background))
        XCTAssertEqual(recovered?.password, "A")
    }

    func testConfirmedCandidateRevisionSurvivesRestartAndLateSave() throws {
        let host = ServerDefinition(name: "test", host: "target.test", username: "ops",
                                    authentication: .password, usesSSHConfig: false)
        let model = try load(host)
        let target = try host.sshConfiguration().connectionTarget { _ in .init() }
        func transaction(_ password: String) throws -> AirTTYPasswordSaveTransaction {
            let snapshot = model.credentialBindingRegistry.snapshot(for: target, oneTimeOverride: true)
            return try XCTUnwrap(AirTTYPasswordSaveTransaction(
                password: password, reference: .server(host.id), target: target, jumpHop: nil, snapshot: snapshot
            ))
        }
        let first = try transaction("A")
        let late = try transaction("late")
        XCTAssertEqual(try model.commitConfirmedPassword("A", transaction: first), .written)
        XCTAssertEqual(try revisions(load()).target, first.snapshot.revisions.target)
        XCTAssertEqual(try model.commitConfirmedPassword("late", transaction: late), .discarded)
        XCTAssertEqual(try CredentialRevisionStore(store, fields: model.materialFields(.server(host.id))).readPassword(for: .server(host.id)), "A")
        let next = try transaction("B")
        XCTAssertEqual(try model.commitConfirmedPassword("B", transaction: next), .written)
        XCTAssertNotEqual(try revisions(load()).target, first.snapshot.revisions.target)
    }

    func testLocalAccountSwitchRejectsOldProviderAndSave() throws {
        let host = ServerDefinition(name: "test", host: "target.test", username: "ops",
                                    authentication: .password, usesSSHConfig: false)
        let model = try load(host)
        let target = try host.sshConfiguration().connectionTarget { _ in .init() }
        let registry = model.credentialBindingRegistry
        let snapshot = registry.snapshot(for: target)
        XCTAssertEqual(snapshot.binding.accountScope, "local")
        let save = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "late", reference: .server(host.id), target: target, jumpHop: nil, snapshot: snapshot
        ))
        var loggedIn = model.meshController.status
        loggedIn.loggedIn = true
        loggedIn.user = MeshUserInfo(id: "user-test", username: "test")
        model.meshController.status = loggedIn
        XCTAssertFalse(registry.isCurrent(snapshot, target: target))
        let signedIn = registry.snapshot(for: target)
        XCTAssertEqual(signedIn.binding.accountScope, "user-test")
        model.meshController.status.loggedIn = false
        XCTAssertFalse(registry.isCurrent(signedIn, target: target))
        XCTAssertFalse(registry.isCurrent(snapshot, target: target))
        XCTAssertEqual(registry.snapshot(for: target).binding.accountScope, "local")
        XCTAssertEqual(try model.commitConfirmedPassword("late", transaction: save), .discarded)
        XCTAssertNil(try store.readPassword(for: .server(host.id)))
    }

    func testForwardPlanningFailureRevokesAdmissionAndDisplaysError() async throws {
        var leaf = SSHJumpChannel(host: "leaf.test", username: "ops")
        var host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        host.jumpChannelID = leaf.id
        host.portForwards = [.init(enabled: true, label: "test", kind: .local, bindHost: "127.0.0.1",
                                   bindPort: 18080, targetHost: "127.0.0.1", targetPort: 8080)]
        let model = try load(host, jump: leaf)
        _ = try await model.syncPortForwards(for: host, source: .foreground)
        let initial = try XCTUnwrap(service.recordedForwardSyncs.last)
        XCTAssertNotNil(initial.target)
        var parents = [SSHJumpChannel]()
        for index in 0..<SSHJumpChannel.maximumChainDepth {
            parents.append(SSHJumpChannel(host: "hop-\(index).test", username: "ops", parentJumpChannelID: parents.last?.id))
        }
        leaf.parentJumpChannelID = parents.last?.id
        model.jumpChannels = parents + [leaf]
        service.enqueueError(AirTTYConnError(code: .invalidRequest, message: "missing target"), for: .syncForwards)
        await model.refreshEditedForwards(for: host)
        let revoked = try XCTUnwrap(service.recordedForwardSyncs.last)
        XCTAssertNil(revoked.target)
        XCTAssertEqual(revoked.rules, initial.rules)
        XCTAssertFalse(revoked.interactive)
        XCTAssertEqual(model.portForwardStatuses(for: host.id).first?.state, .error)
        XCTAssertTrue(model.portForwards.errors[host.id]?.contains("16") == true)
    }

    func testForwardDraftAndLiveListenerFollowEdit() async throws {
        var host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        let model = try load(host)
        host.portForwards = [.init(enabled: true, label: "test", kind: .local, bindHost: "127.0.0.1",
                                   bindPort: 18080, targetHost: "127.0.0.1", targetPort: 8080)]
        _ = try await model.syncPortForwards(for: host, source: .foreground)
        XCTAssertEqual(service.recordedForwardSyncs.last?.rules.count, 1)
        host.host = "edited.test"
        model.save(server: host)
        await waitForSave(model)
        let newTarget = try XCTUnwrap(service.recordedForwardSyncs.last?.target)
        XCTAssertEqual(newTarget.host, host.host)
        XCTAssertEqual(newTarget.credentialRevision, try revisions(model).target)
        XCTAssertTrue(service.recordedEvictServerIDs.isEmpty)
    }

    func testDetachKeepsRecordWhileExplicitStopEndsPanes() async throws {
        let host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        let model = try load(host)
        let terminal = try XCTUnwrap(model.terminalSession(for: host.id))
        terminal.status = .daemonRestarting
        let other = try load()
        await other.connections[host.id]?.shutdown(evict: false)
        XCTAssertTrue(service.recordedEvictServerIDs.isEmpty)
        model.stop(host.id)
        XCTAssertNotEqual(terminal.status, .daemonRestarting)
    }

    func testAliasWithoutExplicitUsernamePlansManualMonitor() async throws {
        let host = ServerDefinition(name: "alias", host: "prod", username: "", authentication: .password, usesSSHConfig: true)
        let model = try load(host)
        var resolved = try host.sshConfiguration().connectionTarget { _ in .init() }
        resolved.host = "192.0.2.9"
        resolved.port = 2222
        resolved.username = "from-config"
        service.scriptPlans([.success(.init(target: resolved, candidates: [], reason: "alias"))])
        service.enqueueError(AirTTYConnError(code: .authFailed, message: "stop"), for: .openMonitor)
        model.connections[host.id]?.connect(password: PasswordSubmission(
            host: host.host, username: host.passwordSubmissionUser, password: "manual", remember: false
        ))
        await model.states[host.id]?.connectionTask?.value
        XCTAssertEqual(service.plannedTargets.map(\.sshConfigAlias), [host.host])
    }

    func testDisconnectEvictsAllKeysByRecord() async throws {
        let host = ServerDefinition(name: "target", host: "target.test", username: "ops", usesSSHConfig: false)
        let model = try load(host)
        let task = try XCTUnwrap(model.connections[host.id]?.disconnect())
        _ = await task.result
        XCTAssertEqual(service.recordedEvictServerIDs, [host.id.uuidString])
    }
}
