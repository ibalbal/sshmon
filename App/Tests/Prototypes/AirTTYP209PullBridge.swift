import Foundation
import SSHMonCore

/// One authentication per process. Neither a warm transport nor an in-memory credential
/// can satisfy the next launch. Only record IDs and revisions cross the process boundary here.
@main @MainActor
struct AirTTYP209PullBridge {
    enum Failure: Error {
        case environment, records, revisions, leakedOverride, unexpectedFiles
    }

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            let env = ProcessInfo.processInfo.environment
            guard let run = env["PULL_RUN"].flatMap(UUID.init(uuidString:)),
                  let phase = env["PULL_PHASE"], let key = env["PULL_HOST_KEY"],
                  let port = env["PULL_PORT"].flatMap(Int.init) else { throw Failure.environment }
            try await verify(run: run, phase: phase, port: port, key: key)
            print("PULL PASS \(phase)")
            exit(0)
        } catch {
            print("PULL FAIL \(error)")
            exit(1)
        }
    }

    static func verify(run: UUID, phase: String, port: Int, key: String) async throws {
        let directory = URL.documentsDirectory.appending(path: run.uuidString)
        let marker = directory.appending(path: "expected.json")
        let keychain = MobileKeychainStore(service: "com.airtty.p209.pull.\(run.uuidString)")
        let store = FleetConfigurationStore(directory: directory, keychain: keychain)
        try store.loadLocalConfigurations()
        let password = "loopback-fixture-password"
        if phase == "save" {
            for useKey in [false, true] {
                let server = ServerDefinition(
                    id: UUID(), name: useKey ? "key" : "password", host: "127.0.0.1", port: port,
                    username: "fixture", authentication: useKey ? .privateKey : .password, usesSSHConfig: false
                )
                try store.upsertServer(
                    server, basis: .unsaved, password: useKey ? nil : password,
                    privateKeyPEM: useKey ? P209R2KeyFixtures.rsaAES128PEM : "",
                    passphrase: useKey ? P209R2KeyFixtures.passphrase : ""
                )
            }
        }
        let revisions = store.localServers.compactMap { server in
            server.credentialRevision.map { server.id.uuidString + "/" + $0 }
        }.sorted()
        guard revisions.count == 2 else { throw Failure.records }
        if phase == "save" {
            try JSONEncoder().encode(revisions).write(to: marker, options: .atomic)
        } else if try JSONDecoder().decode([String].self, from: Data(contentsOf: marker)) != revisions {
            throw Failure.revisions
        }

        let override = phase == "override"
        guard let server = store.localServers.first(where: { $0.authentication == (override ? .privateKey : .password) })
        else { throw Failure.records }
        let basis = store.editor(for: server)
        let action = try store.editorTarget(
            for: server, basis: basis, enteredPassword: nil, privateKeyPEM: basis.material.privateKeyPEM,
            passphrase: basis.material.passphrase, overridePassword: override ? password : nil
        )
        let service = try AirTTYInProcessRuntime.start(stateDirectory: directory.appending(path: phase)).connectionClient
        try await service.trust.accept(host: server.host, port: port, publicKey: key, replace: false)
        let handle = try await service.openSFTP(
            action.target, credentialSource: action.credentialSource, requestContext: .init(source: .foreground)
        )
        let files = SFTPStreamClient(handle: handle)
        defer { files.close() }
        try await files.performHandshake()
        let root = try await files.realPath(".")
        guard try await files.listDirectory(root).isEmpty else { throw Failure.unexpectedFiles }
        if override {
            try store.loadLocalConfigurations()
            guard let saved = try store.credentialVault.currentMaterial(for: .server(server.id)),
                  saved.password.isEmpty, saved.privateKeyPEM == P209R2KeyFixtures.rsaAES128PEM,
                  saved.passphrase == P209R2KeyFixtures.passphrase,
                  store.localServers.first(where: { $0.id == server.id })?.credentialRevision == server.credentialRevision
            else { throw Failure.leakedOverride }
            for account in try keychain.allAccounts() { keychain.delete(account: account) }
        }
    }
}
