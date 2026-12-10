#if os(macOS)
import Foundation
import SSHMonCore

extension InProcessSSHClient {
    public final class PromptBridge: @unchecked Sendable {
        public let sessionID: String
        private let client: InProcessSSHClient
        private let configuration: SSHConnectionConfiguration
        private let credentialStore: (any CredentialsStoring)?
        private let interaction: SSHInteraction
        private let persistImmediately: Bool
        private let pollTimeoutMs: Int
        private let onCancel: (@Sendable (SSHError) -> Void)?

        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var stopped = false
        private var handledPromptIDs: Set<String> = []
        private var transientSecrets: [String] = []
        private var pendingSaves: [String: String] = [:]
        private var persistenceClosed = false
        private var recordedFailureReason: SSHError?
        private var cancelHandler: (@Sendable (SSHError) -> Void)?

        public init(
            sessionID: String = UUID().uuidString.lowercased(),
            client: InProcessSSHClient,
            configuration: SSHConnectionConfiguration,
            credentialStore: (any CredentialsStoring)? = nil,
            interaction: @escaping SSHInteraction,
            persistImmediately: Bool = false,
            pollTimeoutMs: Int = 2_000,
            onCancel: (@Sendable (SSHError) -> Void)? = nil
        ) {
            self.sessionID = sessionID
            self.client = client
            self.configuration = configuration
            self.credentialStore = credentialStore
            self.interaction = interaction
            self.persistImmediately = persistImmediately
            self.pollTimeoutMs = pollTimeoutMs
            self.onCancel = onCancel
            self.cancelHandler = onCancel
        }

        public func setCancelHandler(_ handler: @escaping @Sendable (SSHError) -> Void) {
            lock.withLock { cancelHandler = handler }
        }

        public var cancellationReason: SSHError? {
            lock.withLock { recordedFailureReason }
        }

        public func start() {
            lock.lock()
            guard !stopped, task == nil else { lock.unlock(); return }
            let pollMs = pollTimeoutMs
            task = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.pollLoop(pollTimeoutMs: pollMs)
            }
            lock.unlock()
        }

        public func stop() {
            lock.lock()
            stopped = true
            let runningTask = task
            task = nil
            pendingSaves.removeAll()
            persistenceClosed = true
            lock.unlock()
            runningTask?.cancel()
        }

        @discardableResult
        public func persistSavedCredentials() -> Bool {
            lock.lock()
            guard !persistenceClosed else { lock.unlock(); return true }
            let toSave = pendingSaves
            pendingSaves.removeAll()
            lock.unlock()
            guard let store = credentialStore else { return true }
            var allSucceeded = true
            for (reference, secret) in toSave {
                do { try store.save(secret, reference: reference) } catch { allSucceeded = false }
            }
            return allSucceeded
        }

        public func redact(_ input: String) -> String {
            let secrets = lock.withLock { transientSecrets }
            return secrets
                .filter { !$0.isEmpty }
                .sorted { $0.count > $1.count }
                .reduce(SSHOutputSanitizer.clean(input)) {
                    $0.replacingOccurrences(of: $1, with: "[凭据已隐藏]")
                }
        }

        private func pollLoop(pollTimeoutMs: Int) async {
            var consecutiveErrors = 0
            while !isStopped && !Task.isCancelled {
                do {
                    let prompts = try await client.pollPrompts(sessionID: sessionID, timeoutMs: pollTimeoutMs)
                    consecutiveErrors = 0
                    for item in prompts {
                        if isStopped || Task.isCancelled { return }
                        guard claimPrompt(item.promptId) else { continue }
                        await handle(item)
                    }
                    if prompts.isEmpty {
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    consecutiveErrors += 1
                    if consecutiveErrors >= 5 { return }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }

        private func handle(_ item: NativeSSHPromptItem) async {
            if item.kind == "externalSign" {
                let keyURI = item.keyRef.isEmpty ? item.instruction : item.keyRef
                do {
                    let sigBase64 = try SecureEnclaveKeyManager.shared.signSSHChallenge(
                        keyURI: keyURI,
                        challengeBase64: item.promptText,
                        allowUserInteraction: configuration.allowsAuthenticationInteraction,
                        credentialStore: credentialStore
                    )
                    try? await client.respondPrompt(
                        promptID: item.promptId,
                        accepted: true,
                        secret: sigBase64,
                        remember: false
                    )
                } catch SecureEnclaveKeyError.interactionDisallowed {
                    recordFailure(.authenticationRequired)
                    try? await client.respondPrompt(promptID: item.promptId, accepted: false, secret: nil, remember: false)
                    notifyCancel(.authenticationRequired)
                } catch {
                    recordFailure(.authenticationFailed)
                    try? await client.respondPrompt(promptID: item.promptId, accepted: false, secret: nil, remember: false)
                }
                return
            }

            let (request, targetConfig) = NativeSSHPromptMapper.convert(item, configuration: configuration)
            let response = await interaction(request)
            guard !isStopped, !Task.isCancelled else { return }

            switch response {
            case .approveHost:
                let allowed = request.kind == .hostTrust && request.fingerprint != nil
                try? await client.respondPrompt(promptID: item.promptId, accepted: allowed, secret: nil, remember: false)
                if !allowed {
                    recordFailure(request.isHostKeyChanged ? .hostKeyChanged : .hostTrustFailed)
                }
            case .provide(let secret, let remember):
                guard request.kind != .hostTrust, isValidSecret(secret) else {
                    try? await client.respondPrompt(promptID: item.promptId, accepted: false, secret: nil, remember: false)
                    return
                }
                rememberTransient(secret)
                let shouldSave = remember && request.canRemember
                if shouldSave {
                    let ref = credentialReference(for: item, requestKind: request.kind, targetConfig: targetConfig)
                    if persistImmediately {
                        try? credentialStore?.save(secret, reference: ref)
                    } else {
                        stagePendingSave(secret, reference: ref)
                    }
                }
                try? await client.respondPrompt(
                    promptID: item.promptId,
                    accepted: true,
                    secret: secret,
                    remember: shouldSave
                )
            case .cancel:
                let reason: SSHError = request.isHostKeyChanged ? .hostKeyChanged : .cancelled
                recordFailure(reason)
                try? await client.respondPrompt(promptID: item.promptId, accepted: false, secret: nil, remember: false)
                notifyCancel(reason)
            case .requireUserInteraction:
                recordFailure(.authenticationRequired)
                try? await client.respondPrompt(promptID: item.promptId, accepted: false, secret: nil, remember: false)
                notifyCancel(.authenticationRequired)
            }
        }

        private func stagePendingSave(_ secret: String, reference: String) {
            lock.withLock {
                if !persistenceClosed { pendingSaves[reference] = secret }
            }
        }

        private func notifyCancel(_ reason: SSHError) {
            let handler = lock.withLock { cancelHandler ?? onCancel }
            handler?(reason)
        }

        private func credentialReference(
            for item: NativeSSHPromptItem,
            requestKind: SSHAuthenticationRequest.Kind,
            targetConfig: SSHConnectionConfiguration
        ) -> String {
            if let identityID = targetConfig.identityID {
                switch requestKind {
                case .password:
                    return CredentialsStore.identityPasswordReference(for: identityID)
                case .privateKeyPassphrase:
                    return CredentialsStore.identityPassphraseReference(for: identityID)
                default:
                    break
                }
            }
            switch requestKind {
            case .password:
                return SSHCredentialReference.make(targetConfig, prompt: AirTTYConnectionCredentials.canonicalPasswordPrompt(for: targetConfig))
            case .privateKeyPassphrase:
                return SSHCredentialReference.make(targetConfig, prompt: AirTTYConnectionCredentials.canonicalPassphrasePrompt(for: targetConfig))
            default:
                return SSHCredentialReference.make(targetConfig, prompt: item.promptText)
            }
        }

        private var isStopped: Bool { lock.withLock { stopped } }

        private func claimPrompt(_ id: String) -> Bool {
            guard !id.isEmpty else { return false }
            return lock.withLock {
                if handledPromptIDs.contains(id) { return false }
                handledPromptIDs.insert(id)
                return true
            }
        }

        private func rememberTransient(_ secret: String) {
            guard !secret.isEmpty else { return }
            lock.withLock {
                if !transientSecrets.contains(secret) { transientSecrets.append(secret) }
            }
        }

        private func recordFailure(_ reason: SSHError) {
            lock.withLock {
                if recordedFailureReason == nil { recordedFailureReason = reason }
            }
        }

        private func isValidSecret(_ value: String) -> Bool {
            value.utf8.count <= 1_023 && !value.contains("\n") && !value.contains("\r") && !value.contains("\0")
        }
    }
}
#endif
