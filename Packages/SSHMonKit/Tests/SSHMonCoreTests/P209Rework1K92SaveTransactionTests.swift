import Foundation
import XCTest
@testable import SSHMonCore

/// P2-09 返工 1 · 检查点 2 · B.21 K9-2 (one-time password save transaction, window 4), K9-6 material owners and
/// K9-8 (prompt bound to the issuing operation's snapshot). Unit coverage of the new APIs; the behavioural RED for
/// the App callers lives in `P209Rework1MacMaterialTests` / `P209Rework1PromptBindingTests` (macOS App tests).
final class P209Rework1K92SaveTransactionTests: XCTestCase {
    private let jump = SSHJumpChannel(name: "bastion", host: "198.51.100.10", port: 2222, username: "jump", authentication: .password)

    private func fixture(identity: UUID? = nil) throws -> (AirTTYCredentialBindingRegistry, ServerDefinition, AirTTYConnectionTarget) {
        var server = ServerDefinition(
            name: "app", host: "192.0.2.10", port: 22, username: "ops", authentication: .password,
            usesSSHConfig: false, jumpChannelID: jump.id
        )
        server.identityID = identity
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [jump])
        let target = try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        return (registry, server, target)
    }

    // MARK: K9-2

    func testK92_TransactionSavesOnceOnConfirmationAndDestroysOtherwise() throws {
        let (registry, server, target) = try fixture()
        let snapshot = registry.snapshot(for: target)
        var stored: [AirTTYCredentialRef: String] = [:]
        func save(_ tx: AirTTYPasswordSaveTransaction) -> (String) -> AirTTYVerifiedCredentialWrite {
            { password in
                registry.writeConfirmedPassword(snapshot: tx.snapshot, target: tx.target, reference: tx.reference) {
                    stored[tx.reference] = password
                }
            }
        }
        XCTAssertNil(AirTTYPasswordSaveTransaction(
            password: "pw", reference: .server(server.id), target: target, jumpHop: nil, snapshot: nil
        ), "no originating snapshot → nothing may be held")
        XCTAssertNil(AirTTYPasswordSaveTransaction(
            password: "", reference: .server(server.id), target: target, jumpHop: nil, snapshot: snapshot
        ))

        let waiting = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "pw-1", reference: .server(server.id), target: target, jumpHop: nil, snapshot: snapshot
        ))
        XCTAssertNil(waiting.resolve(.waiting, save: save(waiting)))
        XCTAssertTrue(waiting.isPending)
        XCTAssertEqual(waiting.resolve(.discard, save: save(waiting)), .discarded)
        XCTAssertFalse(waiting.isPending, "a discard destroys the candidate")
        XCTAssertEqual(waiting.resolve(.confirmed, save: save(waiting)), .discarded, "a destroyed candidate is never saved")
        XCTAssertNil(stored[.server(server.id)])

        let confirmed = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "pw-2", reference: .server(server.id), target: target, jumpHop: nil, snapshot: snapshot
        ))
        XCTAssertEqual(confirmed.resolve(.confirmed, save: save(confirmed)), .saved)
        XCTAssertEqual(stored[.server(server.id)], "pw-2")
        XCTAssertFalse(confirmed.isPending)
        XCTAssertEqual(confirmed.resolve(.confirmed, save: save(confirmed)), .discarded, "saved at most once")
        XCTAssertFalse(registry.isCurrent(snapshot, target: target), "the confirmed save is itself a material write (K9-6)")
    }

    /// Window 4: any material write between the answer and the confirmation discards the candidate.
    func testFirstPersistenceChangesStorageOnlyAndReplacementRotatesAuthentication() async throws {
        let (registry, server, target) = try fixture()
        let original = registry.snapshot(for: target)
        let source = AirTTYBoundCredentialSource(snapshot: original, registry: registry) { _, _, _ in .init() }
        let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from:
            fixtureJSON("p2-09/events.prompt.credential.json", replacing: [
                "serverId": target.serverID, "credentialRevision": try XCTUnwrap(original.revisions.target),
                "endpoint": ["index": 1, "role": "target", "recordId": target.serverID,
                             "host": target.host, "port": target.port, "username": target.username] as [String: Any]
            ]))
        let missing = try await source.credentials(for: prompt, target: target, context: .init(source: .foreground))
        XCTAssertNil(missing)
        XCTAssertEqual(registry.writeConfirmedPassword(snapshot: original, target: target, reference: .server(server.id)) {}, .written)
        let saved = registry.snapshot(for: target)
        XCTAssertEqual(saved.revisions, original.revisions)
        XCTAssertNotEqual(saved.binding.targetMutationRevision, original.binding.targetMutationRevision)
        XCTAssertEqual(registry.writeConfirmedPassword(snapshot: original, target: target, reference: .server(server.id)) {
            XCTFail("stale write")
        }, .discarded)
        XCTAssertEqual(registry.writeConfirmedPassword(snapshot: saved, target: target, reference: .server(server.id)) {}, .written)
        XCTAssertNotEqual(registry.snapshot(for: target).revisions.target, saved.revisions.target)
    }

    func testK92_Window4_MaterialWriteBeforeConfirmationDiscards() throws {
        let (registry, server, target) = try fixture()
        let snapshot = registry.snapshot(for: target)
        let tx = try XCTUnwrap(AirTTYPasswordSaveTransaction(
            password: "late", reference: .server(server.id), target: target, jumpHop: nil, snapshot: snapshot
        ))
        var stored: [AirTTYCredentialRef: String] = [.server(server.id): "edited"]
        registry.performMaterialWrite([.server(server.id)]) { stored[.server(server.id)] = "edited-2" }
        XCTAssertFalse(registry.verifiesConfirmation(snapshot: snapshot, target: target, reference: .server(server.id)))
        let outcome = tx.resolve(.confirmed) { password in
            registry.writeConfirmedPassword(snapshot: tx.snapshot, target: tx.target, reference: tx.reference) {
                stored[tx.reference] = password
            }
        }
        XCTAssertEqual(outcome, .discarded)
        XCTAssertEqual(stored[.server(server.id)], "edited-2")
    }

    // MARK: K9-6 owners

    func testK96_IdentityProfileAndJumpOwnersRetireEveryBoundRecord() throws {
        let profile = UUID()
        let (registry, server, target) = try fixture(identity: profile)
        let before = registry.snapshot(for: target)
        registry.performMaterialWrite([.identityProfile(profile)]) {}
        XCTAssertFalse(registry.isCurrent(before, target: target), "a profile key/password write retires its records")
        XCTAssertNotEqual(registry.snapshot(for: target).revisions.target, before.revisions.target)

        let mid = registry.snapshot(for: target)
        registry.performMaterialWrite([.jump(jump.id)]) {}
        XCTAssertFalse(registry.isCurrent(mid, target: target), "a jump write retires the servers behind it")

        let last = registry.snapshot(for: target)
        registry.performMaterialWrite([.identityProfile(UUID())]) {}
        XCTAssertTrue(registry.isCurrent(last, target: target), "an unrelated owner retires nothing")
        _ = server
    }

    // MARK: K9-8

    func testK98_PromptCarriesTheIssuingOperationSnapshot() async throws {
        let (registry, _, target) = try fixture()
        let snapshot = registry.snapshot(for: target)
        let store = ConnectionEventStore()
        await store.updateLink(.up(epoch: "k98"))
        await store.registerPromptRequest("s-1", target: target, snapshot: snapshot, context: .init(source: .foreground))
        await store.apply(.prompt(AirTTYPrompt(
            promptID: "p-1", sessionID: "s-1", kind: .password, host: target.host, port: target.port,
            username: target.username, title: "Password", promptText: "Password:"
        )))
        var presenter = AirTTYPromptPresenter()
        presenter.update(await store.current)
        // A later registry change does not alter what the prompt is bound to.
        registry.performMaterialWrite([.jump(jump.id)]) {}
        XCTAssertEqual(presenter.presentation.current?.snapshot, snapshot)
        XCTAssertFalse(registry.isCurrent(try XCTUnwrap(presenter.presentation.current?.snapshot), target: target))
    }
}
