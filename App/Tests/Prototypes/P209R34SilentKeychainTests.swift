#if os(iOS)
import LocalAuthentication
import Security
import XCTest
@testable import SSHMonCore

final class P209R34SilentKeychainTests: XCTestCase, @unchecked Sendable {
    private final class Backend: MobileKeychainBackend, @unchecked Sendable {
        let failure: OSStatus
        private let lock = NSLock()
        private var queries: [Bool?] = []
        var interactionsBlocked: [Bool?] { lock.withLock { queries } }

        init(_ failure: OSStatus) { self.failure = failure }

        func copyMatching(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
            let context = query[kSecUseAuthenticationContext as String] as? LAContext
            lock.withLock { queries.append(context?.interactionNotAllowed) }
            if context?.interactionNotAllowed == true { return failure }
            result?.pointee = Data("foreground".utf8) as CFData
            return errSecSuccess
        }

        func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { XCTFail(); return errSecParam }
        func add(_ query: [String: Any]) -> OSStatus { XCTFail(); return errSecParam }
        func delete(_ query: [String: Any]) -> OSStatus { XCTFail(); return errSecParam }
    }

    func testProviderRecoveryCannotPromptOrRetryInteractively() async throws {
        for status in [errSecInteractionNotAllowed, errSecAuthFailed] {
            let backend = Backend(status)
            let store = MobileKeychainStore(service: "r34", backend: backend)
            let id = UUID()
            let revision = UUID().uuidString.lowercased()
            var server = ServerDefinition(id: id, name: "r34", host: "r34.invalid", port: 22, username: "ops",
                                          authentication: .password, usesSSHConfig: false)
            server.credentialRevision = revision
            let target = AirTTYConnectionTarget(serverID: id.uuidString, host: server.host, port: 22, username: "ops",
                                                authMethod: "password", credentialRef: .server(id))
            let registry = AirTTYCredentialBindingRegistry()
            registry.syncSnapshot(servers: [server], jumps: [])
            let key = FleetConfigurationManifest.recordKey(.server(id))
            let context = FleetCredentialVault.ReadContext(
                keychain: store, scope: "r34",
                materials: [key: .init(revision: revision, fields: [.password])], legacyRecords: []
            )
            let source = FleetCredentialVault.boundSource(for: target, registry: registry, context: { context })
            let operation = AirTTYProviderOperation(target: target, source: source, enabled: true)
            let prompt = AirTTYCredentialPrompt(
                kind: .credential, promptID: "p", flightID: "f", attemptID: "a", requestIDs: ["r"],
                serverID: target.serverID, endpoint: .init(index: 0, role: "target", recordID: target.serverID,
                    host: target.host, port: target.port, username: target.username),
                credentialRevision: revision, need: [.password]
            )
            let foreground = operation.request(epoch: "e", snapshot: source.snapshot, interactive: true,
                                               context: .init(source: .foreground))
            let background = operation.request(epoch: "e", snapshot: source.snapshot, interactive: true,
                                               context: .init(source: .background))
            let silent = operation.request(epoch: "e", snapshot: source.snapshot, interactive: false,
                                           context: .init(source: .foreground))
            for (request, recovery) in [(foreground, true), (background, false), (silent, false)] {
                guard case .unavailable = await request.read(prompt, recovering: recovery) else {
                    return XCTFail("User presence must be reported as unavailable")
                }
            }
            guard case .available(let values) = await foreground.read(prompt, recovering: false),
                  case .password("foreground") = values.first else { return XCTFail("Explicit read failed") }
            XCTAssertEqual(backend.interactionsBlocked, [true, true, true, nil])
        }
    }

    func testAuthRequiredStopsRestoreUntilExplicitAction() async {
        let service = FakeConnectionService()
        let required = AirTTYConnError.authRequired(.credentialsRequired, message: "User presence required")
        service.enqueueError(required, for: .openPTY)
        let resume = AirTTYPTYResume(ptySessionID: "retained", resumeOffset: 0)
        let attachment = AirTTYTerminalAttachment(
            service: service,
            target: .init(serverID: UUID().uuidString, host: "r34.invalid", port: 22, username: "ops", authMethod: "password"),
            size: .init(cols: 80, rows: 24), term: "xterm", requestContext: .init(source: .background)
        )
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.restore(resume))
        guard case .ended(_, let error)? = await events.next() else { return XCTFail("Expected authRequired") }
        XCTAssertEqual(error, required)
        let next = await events.next()
        XCTAssertNil(next)
        XCTAssertEqual(service.openedPTYRequests.map(\.resume), [resume])
        XCTAssertEqual(service.openedPTYRequestContexts.map(\.source), [.background])
    }

    func testLegacyAndRawUnattendedReadsBlockInteraction() throws {
        let backend = Backend(errSecInteractionNotAllowed)
        let store = MobileKeychainStore(service: "r34", backend: backend)
        XCTAssertNil(store.readData(account: "raw"))
        let ref = AirTTYCredentialRef.server(UUID())
        let context = FleetCredentialVault.ReadContext(keychain: store, scope: "r34", materials: [:],
            legacyRecords: [FleetConfigurationManifest.recordKey(ref)])
        XCTAssertThrowsError(try FleetCredentialVault.readMaterial(context, reference: ref, revision: nil,
                                                                   fields: [.password], silent: true)) {
            XCTAssertEqual($0 as? MobileKeychainStore.RevisionError, .unavailable(errSecInteractionNotAllowed))
        }
        XCTAssertEqual(backend.interactionsBlocked, [true, true])
    }
}
#endif
