import Foundation

/// A platform reference has expired even though its configuration revision still matches.
public enum AirTTYCredentialReadError: Error {
    case stale
}

/// Local endpoint material. Only a validated answer can encode individual fields.
public struct AirTTYEndpointCredentials: Hashable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var password: String?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var certificatePEM: String?
    public var externalKeyCertificates: [String: String]?

    public init(
        password: String? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePEM: String? = nil,
        externalKeyCertificates: [String: String]? = nil
    ) {
        self.password = (password?.isEmpty == false) ? password : nil
        self.privateKeyPEM = (privateKeyPEM?.isEmpty == false) ? privateKeyPEM : nil
        self.passphrase = (passphrase?.isEmpty == false) ? passphrase : nil
        self.certificatePEM = (certificatePEM?.isEmpty == false) ? certificatePEM : nil
        let filteredCerts = externalKeyCertificates?.filter { !$0.value.isEmpty }
        self.externalKeyCertificates = (filteredCerts?.isEmpty == false) ? filteredCerts : nil
    }

    public var isEmpty: Bool {
        (password?.isEmpty ?? true)
            && (privateKeyPEM?.isEmpty ?? true)
            && (passphrase?.isEmpty ?? true)
            && (certificatePEM?.isEmpty ?? true)
            && (externalKeyCertificates?.values.allSatisfy(\.isEmpty) ?? true)
    }

    public var normalizedForWire: AirTTYEndpointCredentials? {
        let normalized = AirTTYEndpointCredentials(
            password: password,
            privateKeyPEM: privateKeyPEM,
            passphrase: passphrase,
            certificatePEM: certificatePEM,
            externalKeyCertificates: externalKeyCertificates
        )
        return normalized.isEmpty ? nil : normalized
    }

    public var description: String { "<redacted AirTTYEndpointCredentials>" }
    public var debugDescription: String { description }
}

extension AirTTYEndpointCredentials {
    func answer(_ needs: [AirTTYCredentialPrompt.Need]) -> AirTTYCredentialAnswer.Result {
        var materials: [AirTTYCredentialAnswer.Material] = []
        for need in needs {
            let value: AirTTYCredentialAnswer.Material? = switch need {
            case .password: password.map(AirTTYCredentialAnswer.Material.password)
            case .passphrase: passphrase.map(AirTTYCredentialAnswer.Material.passphrase)
            case .privateKey: privateKeyPEM.map(AirTTYCredentialAnswer.Material.privateKey)
            case .certificatePEM: certificatePEM.map(AirTTYCredentialAnswer.Material.certificatePEM)
            case .externalKeyCertificates: externalKeyCertificates.map(AirTTYCredentialAnswer.Material.externalKeyCertificates)
            }
            guard let value else { return .missing }
            materials.append(value)
        }
        return .available(materials)
    }
}

public protocol AirTTYCredentialSource: Sendable {
    var snapshot: AirTTYAuthSnapshot { get }
    func isCurrent(for target: AirTTYConnectionTarget) -> Bool
    func credentials(for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget,
                     context: AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials?
}

public final class AirTTYBoundCredentialSource: AirTTYCredentialSource {
    public let snapshot: AirTTYAuthSnapshot
    private let registry: AirTTYCredentialBindingRegistry
    private let jumpOnly: Bool
    private let prepare: (@Sendable (AirTTYCredentialIdentityBinding, AirTTYConnectionRequestContext) async throws -> Void)?
    private let read: @Sendable (AirTTYCredentialIdentityBinding, AirTTYCredentialPrompt, AirTTYConnectionRequestContext) throws -> AirTTYEndpointCredentials?

    public init(
        snapshot: AirTTYAuthSnapshot, registry: AirTTYCredentialBindingRegistry, jumpOnly: Bool = false,
        prepare: (@Sendable (AirTTYCredentialIdentityBinding, AirTTYConnectionRequestContext) async throws -> Void)? = nil,
        secretReader: @escaping @Sendable (AirTTYCredentialIdentityBinding, AirTTYCredentialPrompt, AirTTYConnectionRequestContext) throws -> AirTTYEndpointCredentials?
    ) {
        self.snapshot = snapshot
        self.registry = registry
        self.jumpOnly = jumpOnly
        self.prepare = prepare
        self.read = secretReader
    }

    public func isCurrent(for target: AirTTYConnectionTarget) -> Bool {
        registry.isCurrent(snapshot, target: target)
    }

    public func credentials(for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget,
                            context: AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials? {
        guard !jumpOnly || prompt.endpoint.role == "transit", isCurrent(for: target) else { return nil }
        try await prepare?(snapshot.binding, context)
        try Task.checkCancellation()
        let checked = try registry.readVerifiedCredentials(binding: snapshot.binding, target: target, jumpOnly: jumpOnly) {
            // A nil result refuses the read. An empty answer proves a successful lookup.
            try read($0, prompt, context)
        }
        guard case .verified(let credentials?) = checked else { return nil }
        if prompt.need.contains(.password) {
            registry.observePasswordRead(credentials.password?.isEmpty == false, snapshot: snapshot, endpoint: prompt.endpoint)
        }
        return credentials.normalizedForWire
    }
}

/// A single action may need several fields in separate prompts, all in the same attempt.
private struct OneTimeMaterial {
    var value: AirTTYEndpointCredentials?
    var attempt: String?

    mutating func take(_ prompt: AirTTYCredentialPrompt) -> AirTTYEndpointCredentials? {
        guard attempt == nil || attempt == prompt.attemptID, var remaining = value else { return nil }
        attempt = prompt.attemptID
        var selected = AirTTYEndpointCredentials()
        for need in prompt.need {
            switch need {
            case .password: swap(&selected.password, &remaining.password)
            case .passphrase: swap(&selected.passphrase, &remaining.passphrase)
            case .privateKey: swap(&selected.privateKeyPEM, &remaining.privateKeyPEM)
            case .certificatePEM: swap(&selected.certificatePEM, &remaining.certificatePEM)
            case .externalKeyCertificates: swap(&selected.externalKeyCertificates, &remaining.externalKeyCertificates)
            }
        }
        value = remaining.normalizedForWire
        return selected.normalizedForWire
    }
}

public actor AirTTYQuickConnectCredentialSource: AirTTYCredentialSource {
    public nonisolated let snapshot: AirTTYAuthSnapshot
    nonisolated let actionID: String
    nonisolated let requiresPassword: Bool
    private var input: OneTimeMaterial
    private let jumpSource: (any AirTTYCredentialSource)?
    private let registry: AirTTYCredentialBindingRegistry?

    public init(target: AirTTYConnectionTarget, oneTimeTarget: AirTTYEndpointCredentials?,
                jumpSource: (any AirTTYCredentialSource)? = nil, registry: AirTTYCredentialBindingRegistry? = nil) {
        self.registry = registry
        self.jumpSource = jumpSource
        snapshot = registry?.snapshot(for: target, oneTimeOverride: true) ??
            .standalone(for: target, hopRevisions: jumpSource?.snapshot.revisions.hops ?? [:])
        actionID = (snapshot.binding.actionID ?? UUID()).uuidString.lowercased()
        requiresPassword = oneTimeTarget?.normalizedForWire?.password != nil
        input = OneTimeMaterial(value: oneTimeTarget?.normalizedForWire)
    }

    public nonisolated func isCurrent(for target: AirTTYConnectionTarget) -> Bool {
        snapshot.binding.matchesTarget(target) && (registry?.isCurrent(snapshot, target: target) ?? true)
            && (jumpSource?.isCurrent(for: target) ?? true)
    }

    public func credentials(for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget,
                            context: AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials? {
        guard isCurrent(for: target) else { return nil }
        if prompt.endpoint.role == "target" { return input.take(prompt) }
        return try await jumpSource?.credentials(for: prompt, target: target, context: context)
    }

    func releaseInput() { input.value = nil }
}

public actor AirTTYOneTimeOverrideCredentialSource: AirTTYCredentialSource {
    public nonisolated let snapshot: AirTTYAuthSnapshot
    nonisolated let requiresPassword: Bool
    private let validity: @Sendable (AirTTYConnectionTarget) -> Bool
    private var input: OneTimeMaterial
    private let savedResolver: @Sendable (AirTTYConnectionTarget, AirTTYCredentialPrompt, AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials?

    public init(
        snapshot: AirTTYAuthSnapshot,
        validity: @escaping @Sendable (AirTTYConnectionTarget) -> Bool,
        oneTimeTargetOverride: AirTTYEndpointCredentials?,
        savedResolver: @escaping @Sendable (AirTTYConnectionTarget, AirTTYCredentialPrompt, AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials?
    ) {
        self.snapshot = snapshot
        self.validity = validity
        requiresPassword = oneTimeTargetOverride?.normalizedForWire?.password != nil
        self.input = OneTimeMaterial(value: oneTimeTargetOverride?.normalizedForWire)
        self.savedResolver = savedResolver
    }

    public nonisolated func isCurrent(for target: AirTTYConnectionTarget) -> Bool {
        snapshot.binding.matchesTarget(target) && validity(target)
    }

    public func credentials(for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget,
                            context: AirTTYConnectionRequestContext) async throws -> AirTTYEndpointCredentials? {
        guard isCurrent(for: target) else { return nil }
        if prompt.endpoint.role == "target" {
            if let value = input.take(prompt) { return value }
            if requiresPassword && prompt.need.contains(.password) { return nil }
        }
        return try await savedResolver(target, prompt, context)
    }

    func releaseInput() { input.value = nil }
}
