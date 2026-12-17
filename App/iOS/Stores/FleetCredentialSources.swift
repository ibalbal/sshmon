import Foundation
import SSHMonCore

/// Registry-bound credential sources over the committed revision manifest (P2-09 R2 §5.3 / §5.4). Every read
/// names the exact revision captured in the immutable snapshot binding; nothing falls back to another revision,
/// another record or the legacy keys of a migrated record.
extension FleetCredentialVault {
    /// The registry verifies the whole live chain before opening the current immutable Keychain revision.
    public static func boundSource(
        for target: AirTTYConnectionTarget,
        registry: AirTTYCredentialBindingRegistry,
        context: @escaping @Sendable () -> ReadContext?,
        jumpOnly: Bool = false,
        prepare: (@Sendable (AirTTYAuthSnapshot, AirTTYConnectionRequestContext) async throws -> Void)? = nil
    ) -> any AirTTYCredentialSource {
        let snapshot = registry.snapshot(for: target)
        return AirTTYBoundCredentialSource(
            snapshot: snapshot, registry: registry, jumpOnly: jumpOnly,
            prepare: { _, request in try await prepare?(snapshot, request) }
        ) { binding, prompt, request in
            guard let context = context() else { return nil }
            return try readRevisionedCredentials(
                binding: binding, prompt: prompt, jumpOnly: jumpOnly, context: context, silent: request.source == .background
            )
        }
    }

    private static func readRevisionedCredentials(
        binding: AirTTYCredentialIdentityBinding, prompt: AirTTYCredentialPrompt,
        jumpOnly: Bool, context: ReadContext, silent: Bool
    ) throws -> AirTTYEndpointCredentials? {
        guard !binding.local, binding.peerService != .peer else { return nil }
        let reference: AirTTYCredentialRef
        let revision: String?
        let hasKey: Bool
        switch prompt.endpoint.role {
        case "target":
            guard !jumpOnly, let ref = binding.credentialRef else { return nil }
            reference = ref
            revision = binding.targetCredentialRevision
            hasKey = binding.declaration.inlineIdentity?.kind == .privateKey
        case "transit":
            guard binding.jumpHops.indices.contains(prompt.endpoint.index) else { return nil }
            let hop = binding.jumpHops[prompt.endpoint.index]
            guard hop.id == prompt.endpoint.recordID, let ref = hop.credentialRef else { return nil }
            reference = ref
            revision = binding.hopCredentialRevisions[hop.id]
            hasKey = hop.declaration.inlineIdentity?.kind == .privateKey
        default: return nil
        }
        var fields = Set<MobileKeychainStore.CredentialField>()
        for need in prompt.need {
            switch need {
            case .password: fields.insert(.password)
            case .privateKey where hasKey: fields.insert(.privateKey)
            case .passphrase where hasKey: fields.insert(.passphrase)
            default: return nil
            }
        }
        guard !fields.isEmpty,
              let secrets = try readMaterial(context, reference: reference, revision: revision, fields: fields, silent: silent)
        else { return nil }
        return AirTTYEndpointCredentials(
            password: secrets.password, privateKeyPEM: secrets.privateKeyPEM, passphrase: secrets.passphrase
        )
    }

    /// Late "remember password" confirmation: commits only when the confirming snapshot names exactly the
    /// committed revision of `reference` (a newer revision, identity edit or deletion discards it).
    public func commitConfirmedPassword(
        _ password: String,
        reference: AirTTYCredentialRef,
        binding: AirTTYCredentialIdentityBinding,
        jumpHop: Int?
    ) throws -> AirTTYVerifiedCredentialWrite {
        let revision: String?
        if let jumpHop {
            guard binding.jumpHops.indices.contains(jumpHop),
                  binding.jumpHops[jumpHop].credentialRef == reference else { return .discarded }
            revision = binding.hopCredentialRevisions[binding.jumpHops[jumpHop].id]
        } else {
            guard binding.credentialRef == reference else { return .discarded }
            revision = binding.targetCredentialRevision
        }
        guard let revision, revision == manifest.authenticationRevision(for: reference) else { return .discarded }
        try commitAcceptedPassword(password, reference: reference, revision: revision)
        return .written
    }
}

/// Lock-protected read context of the last published commit, readable off the main actor by bound sources.
public final class FleetReadContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var context: FleetCredentialVault.ReadContext?
    public init() {}
    public var value: FleetCredentialVault.ReadContext? { lock.withLock { context } }
    func publish(_ next: FleetCredentialVault.ReadContext) { lock.withLock { context = next } }
}
