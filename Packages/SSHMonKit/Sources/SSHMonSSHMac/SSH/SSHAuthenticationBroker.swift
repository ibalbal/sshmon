#if os(macOS)
import CryptoKit
import Foundation
import SSHMonCore

final class SSHAuthenticationBroker: @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let store: any CredentialsStoring
    private let interaction: SSHInteraction
    private let lock = NSLock()
    private let persistenceLock = NSLock()
    private var persistenceClosed = false
    private var cancelled = false
    private var secrets: [String] = []
    private var usedStoredReferences: Set<String> = []
    private var pendingSaves: [String: String] = [:]
    private var cancellationHandler: (@Sendable (SSHError) -> Void)?

    init(configuration: SSHConnectionConfiguration, store: any CredentialsStoring, interaction: @escaping SSHInteraction) {
        self.configuration = configuration; self.store = store; self.interaction = interaction
    }

    func stop() { lock.lock(); cancelled = true; lock.unlock() }
    func setCancellationHandler(_ handler: @escaping @Sendable (SSHError) -> Void) {
        lock.lock(); cancellationHandler = handler; lock.unlock()
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func handle(_ wire: SSHAskpassRequest) -> SSHAskpassReply {
        if isCancelled || wire.hint == "none" { return SSHAskpassReply(value: nil) }
        // OpenSSH may use HostKeyAlias in authentication prompts. Keep the
        // trust namespace internal while displaying/matching the real endpoint.
        let displayPrompt = SSHArguments.hostKeyAlias(configuration).map {
            wire.prompt.replacingOccurrences(of: $0, with: configuration.host)
        } ?? wire.prompt
        let parsed = HostTrust.request(prompt: displayPrompt, hint: wire.hint)
        let request = SSHAuthenticationRequest(id: parsed.id, kind: parsed.kind, prompt: clean(displayPrompt),
                                               fingerprint: parsed.fingerprint,
                                               target: (configuration.identifier.hasPrefix("jump:") ? "跳板 · " : "") + (configuration.username.map { "\($0)@\(configuration.host)" } ?? configuration.host), isJumpHost: configuration.identifier.hasPrefix("jump:"))
        // Unknown host confirmation without a SHA256 fingerprint is never approved.
        if request.kind == .hostTrust && request.fingerprint == nil { return SSHAskpassReply(value: nil) }
        let reference = SSHCredentialReference.make(configuration, prompt: wire.prompt)
        let identityRef: String? = {
            guard let identityID = configuration.identityID else { return nil }
            switch request.kind {
            case .password:
                return CredentialsStore.identityPasswordReference(for: identityID)
            case .privateKeyPassphrase:
                return CredentialsStore.identityPassphraseReference(for: identityID)
            default:
                return nil
            }
        }()
        if request.canRemember && configuration.useSavedCredentials {
            if let identityRef {
                lock.lock()
                let alreadyUsedIdentity = usedStoredReferences.contains(identityRef)
                usedStoredReferences.insert(identityRef)
                lock.unlock()
                if !alreadyUsedIdentity, let saved = try? store.read(reference: identityRef), validSecret(saved) {
                    rememberTransient(saved)
                    return SSHAskpassReply(value: saved)
                }
            }
            lock.lock(); let alreadyUsed = usedStoredReferences.contains(reference)
            usedStoredReferences.insert(reference); lock.unlock()
            if !alreadyUsed, let saved = try? store.read(reference: reference), validSecret(saved) {
                rememberTransient(saved)
                return SSHAskpassReply(value: saved)
            }
        }
        let responseBox = SSHResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task { [interaction] in
            let response = await interaction(request)
            responseBox.set(response); semaphore.signal()
        }
        let limit = Date().addingTimeInterval(120)
        while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
            if isCancelled || Date() > limit { task.cancel(); return SSHAskpassReply(value: nil) }
        }
        guard !isCancelled else { return SSHAskpassReply(value: nil) }
        switch responseBox.value {
        case .approveHost:
            return SSHAskpassReply(value: request.kind == .hostTrust && request.fingerprint != nil ? "yes" : nil)
        case .provide(let secret, let remember):
            guard request.kind != .hostTrust, validSecret(secret) else { return SSHAskpassReply(value: nil) }
            rememberTransient(secret)
            if remember && request.canRemember {
                let saveKey = identityRef ?? reference
                lock.lock(); pendingSaves[saveKey] = secret; lock.unlock()
            }
            return SSHAskpassReply(value: secret)
        case .cancel, .requireUserInteraction:
            lock.lock(); cancelled = true; let handler = cancellationHandler; lock.unlock()
            let reason: SSHError = if case .requireUserInteraction = responseBox.value { .authenticationRequired } else { .cancelled }
            handler?(reason)
            return SSHAskpassReply(value: nil)
        }
    }

    func redact(_ input: String) -> String {
        lock.lock(); let current = secrets; lock.unlock()
        return current.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(clean(input)) {
            $0.replacingOccurrences(of: $1, with: "[凭据已隐藏]")
        }
    }

    func persistAfterAuthentication() -> Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard !persistenceClosed else { return true }
        lock.lock(); let saves = pendingSaves; pendingSaves.removeAll(); lock.unlock()
        var succeeded = true
        for (reference, secret) in saves {
            do { try store.save(secret, reference: reference) } catch { succeeded = false }
        }
        return succeeded
    }

    /// Completion fence: callers awaiting run()/monitor() may safely delete a
    /// credential after return without a late reader re-saving it afterwards.
    func finishPersistence() {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        persistenceClosed = true
        lock.lock(); pendingSaves.removeAll(); lock.unlock()
    }

    func clearTransientSecrets() {
        lock.lock()
        secrets.removeAll()
        lock.unlock()
    }

    private func validSecret(_ value: String) -> Bool {
        value.utf8.count <= 1_023 && !value.contains("\n") && !value.contains("\r") && !value.contains("\0")
    }

    private func rememberTransient(_ value: String) {
        guard !value.isEmpty else { return }
        lock.lock(); if !secrets.contains(value) { secrets.append(value) }; lock.unlock()
    }
    private func clean(_ input: String) -> String { SSHOutputSanitizer.clean(input) }
}

enum SSHCredentialReference {
    static func prefix(_ configuration: SSHConnectionConfiguration) -> String {
        serverPrefix(configuration) + contextPrefix(configuration)
    }

    static func serverPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        let scope: String
        if let peerNodeID = configuration.peerNodeID {
            let tag = configuration.usesPeerHostSSH ? "\0host-ssh:" : "\0peer:"
            scope = configuration.identifier + tag + peerNodeID
        } else {
            scope = configuration.identifier
        }
        return "v2:" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    private static func contextPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        var context = [configuration.identifier, configuration.host, configuration.username ?? "",
                     String(configuration.port ?? 22), configuration.authentication.rawValue,
                     configuration.identityFile ?? "", String(configuration.usesSSHConfig)]
        if let jump = configuration.jumpHost {
            context += [jump.id.uuidString, jump.host, String(jump.port), jump.username, jump.authentication.rawValue, jump.identityFile]
        }
        if let peerNodeID = configuration.peerNodeID {
            context += [(configuration.usesPeerHostSSH ? "host-ssh:" : "peer:") + peerNodeID]
        }
        let value = context.joined(separator: "\0")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    static func make(_ configuration: SSHConnectionConfiguration, prompt: String) -> String {
        prefix(configuration) + SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private final class SSHResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: SSHAuthenticationResponse = .cancel
    func set(_ value: SSHAuthenticationResponse) { lock.lock(); response = value; lock.unlock() }
    var value: SSHAuthenticationResponse { lock.lock(); defer { lock.unlock() }; return response }
}
#endif
