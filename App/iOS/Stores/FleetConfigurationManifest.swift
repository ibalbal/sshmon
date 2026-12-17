import Darwin
import Foundation
import SSHMonCore

/// Non-secret descriptor of one immutable credential revision referenced by the root manifest.
public struct FleetCredentialMaterial: Codable, Equatable, Sendable {
    /// Immutable Keychain address. Older manifests also used this as the authentication revision.
    public var revision: String
    var acceptedRevision: String?
    var authenticationRevision: String { acceptedRevision ?? revision }
    /// Fields the revision MUST hold. Reads never fall back to another revision or another record.
    public var fields: [MobileKeychainStore.CredentialField]
    /// Non-secret OpenSSH public key metadata derived when the material was written (or migrated).
    public var publicKey: String?
    public var keyType: String?
}

/// The single committed truth for iOS hosts, jump channels and their credential revisions (P2-09 R2 §5.4).
/// Publishing a new manifest file is the only visible commit point.
public struct FleetConfigurationManifest: Codable, Equatable, Sendable {
    public var version: String
    public var accountScope: String
    public var servers: [ServerDefinition]
    public var jumps: [SSHJumpChannel]
    /// Keyed by `FleetConfigurationManifest.recordKey(_:)`.
    public var materials: [String: FleetCredentialMaterial]
    /// Explicitly empty records also need a stable source revision before the first password prompt.
    /// Absent only in manifests written before that distinction existed.
    var emptyRevisions: [String: String]?
    /// Records loaded from pre-revision files whose material still lives at the fixed legacy keys. Only an
    /// authorized authentication or an explicit save migrates them; new records never enter this set.
    public var legacyRecords: Set<String>
    /// Records this account scope once listed in `legacyRecords` and no longer references (migrated or deleted).
    /// Fixed-key legacy items carry no account identifier: only these records' items are proven to be ours and may
    /// be collected; every other legacy item is retained.
    public var retiredLegacyRecords: Set<String>

    public static func recordKey(_ reference: AirTTYCredentialRef) -> String {
        switch reference {
        case .server(let id): "server.\(id.uuidString.lowercased())"
        case .jump(let id): "jump.\(id.uuidString.lowercased())"
        }
    }

    static func empty(scope: String) -> FleetConfigurationManifest {
        FleetConfigurationManifest(
            version: "", accountScope: scope, servers: [], jumps: [], materials: [:], legacyRecords: [],
            retiredLegacyRecords: []
        )
    }

    func material(for reference: AirTTYCredentialRef) -> FleetCredentialMaterial? {
        materials[Self.recordKey(reference)]
    }

    func authenticationRevision(for reference: AirTTYCredentialRef) -> String? {
        material(for: reference)?.authenticationRevision ?? emptyRevisions?[Self.recordKey(reference)]
    }

    func isLegacy(_ reference: AirTTYCredentialRef) -> Bool {
        legacyRecords.contains(Self.recordKey(reference))
    }

    var liveRecordKeys: [String] {
        servers.map { Self.recordKey(.server($0.id)) } + jumps.map { Self.recordKey(.jump($0.id)) }
    }

    /// Why a decoded committed manifest cannot be trusted (`nil` = trusted). Decoding alone never establishes
    /// trust: the account scope, the version and the complete reference structure between records, revisions and
    /// legacy items must hold, otherwise a GC or the next commit would act on a partial picture.
    private func referenceProblem() -> FleetCredentialVault.Block? {
        let live = liveRecordKeys
        let liveSet = Set(live)
        guard liveSet.count == live.count else { return .incomplete("duplicate record ID") }
        let byID = Dictionary(uniqueKeysWithValues: jumps.map { ($0.id, $0) })
        guard servers.compactMap(\.jumpChannelID).allSatisfy({ byID[$0] != nil }) else {
            return .incomplete("missing server jump")
        }
        var checked = Set<UUID>()
        for jump in jumps {
            var chain = Set<UUID>()
            var cursor: UUID? = jump.id
            while let id = cursor, !checked.contains(id) {
                guard let current = byID[id], chain.insert(id).inserted else {
                    return .incomplete("missing or cyclic jump parent")
                }
                cursor = current.parentJumpChannelID
            }
            checked.formUnion(chain)
        }
        return nil
    }

    func trustProblem(scope: String, legacy: Bool = false) -> FleetCredentialVault.Block? {
        guard accountScope == scope else { return .scopeMismatch }
        guard legacy || !version.isEmpty else { return .incomplete("version missing") }
        if let problem = referenceProblem() { return problem }
        let liveSet = Set(liveRecordKeys)
        for (key, descriptor) in materials {
            guard liveSet.contains(key) else { return .incomplete("material without record \(key)") }
            guard AirTTYSourceRevisions.isCanonical(descriptor.revision),
                  AirTTYSourceRevisions.isCanonical(descriptor.authenticationRevision), !descriptor.fields.isEmpty,
                  Set(descriptor.fields).count == descriptor.fields.count else {
                return .incomplete("malformed material \(key)")
            }
        }
        if let emptyRevisions {
            guard Set(emptyRevisions.keys) == liveSet.subtracting(materials.keys).subtracting(legacyRecords),
                  emptyRevisions.values.allSatisfy({ AirTTYSourceRevisions.isCanonical($0) }) else {
                return .incomplete("inconsistent empty sources")
            }
        }
        let declared = servers.map { (Self.recordKey(.server($0.id)), $0.credentialRevision) }
            + jumps.map { (Self.recordKey(.jump($0.id)), $0.credentialRevision) }
        for (key, revision) in declared where (materials[key]?.authenticationRevision ?? emptyRevisions?[key]) != revision {
            return .incomplete("revision missing for \(key)")
        }
        for key in legacyRecords where !liveSet.contains(key) || materials[key] != nil {
            return .incomplete("legacy record \(key)")
        }
        for key in retiredLegacyRecords
        where FleetCredentialVault.reference(forRecordKey: key) == nil || legacyRecords.contains(key) {
            return .incomplete("retired legacy record \(key)")
        }
        return nil
    }
}

/// What the configuration directory holds, classified in one place by `FleetConfigurationDisk.read(scope:)`.
enum FleetConfigurationSnapshot: Equatable {
    /// A committed manifest that passed `trustProblem(scope:)`.
    case committed(FleetConfigurationManifest)
    /// Neither the manifest nor any pre-revision file exists (each confirmed by "no such file").
    case absent
    /// No manifest; pre-revision `servers.json` / `jumps.json` read and decoded completely.
    case legacy(FleetConfigurationManifest)
    /// Unreadable, undecodable or untrusted: nothing may be published, committed or collected on this basis.
    case failed(FleetCredentialVault.Block)
}

/// Atomic on-disk persistence of the root manifest. Every read distinguishes "no such file" from every other
/// failure; only the former may ever mean "never saved".
struct FleetConfigurationDisk: Sendable {
    let directory: URL

    var manifestURL: URL { directory.appendingPathComponent("fleet-manifest.json") }
    private var legacyFiles: [URL] {
        ["servers.json", "jumps.json"].map { directory.appendingPathComponent($0) }
    }

    func read(scope: String) -> FleetConfigurationSnapshot {
        do {
            if let data = try Self.readIfPresent(manifestURL) {
                guard let manifest = try? JSONDecoder().decode(FleetConfigurationManifest.self, from: data) else {
                    return .failed(.corrupt)
                }
                if let problem = manifest.trustProblem(scope: scope) { return .failed(problem) }
                return .committed(manifest)
            }
            let serversData = try Self.readIfPresent(legacyFiles[0])
            let jumpsData = try Self.readIfPresent(legacyFiles[1])
            guard serversData != nil || jumpsData != nil else { return .absent }
            let decoder = JSONDecoder()
            let servers: [ServerDefinition]
            let jumps: [SSHJumpChannel]
            do {
                servers = try serversData.map { try decoder.decode([ServerDefinition].self, from: $0) } ?? []
                jumps = try jumpsData.map { try decoder.decode([SSHJumpChannel].self, from: $0) } ?? []
            } catch {
                return .failed(.corrupt)
            }
            let legacy = Self.legacyManifest(servers: servers, jumps: jumps, scope: scope)
            if let problem = legacy.trustProblem(scope: scope, legacy: true) { return .failed(problem) }
            return .legacy(legacy)
        } catch {
            return .failed(.unreadable(error.localizedDescription))
        }
    }

    /// Atomically replaces the manifest (the visible commit point), then removes the superseded pre-revision files.
    /// Nothing after the atomic write may fail the commit: a pre-revision file left behind is never read again
    /// because the manifest takes precedence in `read(scope:)`.
    func write(_ manifest: FleetConfigurationManifest) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        for legacy in legacyFiles {
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    /// Every record of a pre-revision configuration is a legacy record (its material lives at the fixed keys).
    private static func legacyManifest(
        servers: [ServerDefinition], jumps: [SSHJumpChannel], scope: String
    ) -> FleetConfigurationManifest {
        var manifest = FleetConfigurationManifest.empty(scope: scope)
        manifest.servers = servers.map { var server = $0; server.credentialRevision = nil; return server }
        manifest.jumps = jumps.map { var jump = $0; jump.credentialRevision = nil; return jump }
        manifest.legacyRecords = Set(
            manifest.servers.filter { !$0.isPeerSelfHost }.map { FleetConfigurationManifest.recordKey(.server($0.id)) }
                + manifest.jumps.map { FleetConfigurationManifest.recordKey(.jump($0.id)) }
        )
        return manifest
    }

    /// `nil` ONLY when the file does not exist; a locked, permission-denied or failing read throws.
    private static func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }
}

/// The single write coordination of one configuration directory: a `flock` on a lock file, so it serialises
/// writers across vault instances, threads and processes. A commit holds it from "write new revision" through
/// "publish manifest"; GC holds it for its whole sweep and never waits for it (a write in progress defers GC).
struct FleetConfigurationWriteLock: Sendable {
    enum Failure: Error, LocalizedError {
        case unavailable(Int32)

        var errorDescription: String? {
            switch self {
            case .unavailable(let code): String(localized: "无法取得配置写入锁（errno \(code)），请稍后重试。")
            }
        }
    }

    let directory: URL

    /// Blocks until the coordination is free. Never nest inside another held coordination of the same directory.
    func exclusive<T>(_ body: () throws -> T) throws -> T {
        guard let result = try held(wait: true, body) else { throw Failure.unavailable(EWOULDBLOCK) }
        return result
    }

    /// `nil` without running `body` when another writer holds the coordination.
    func exclusiveIfFree<T>(_ body: () throws -> T) throws -> T? {
        try held(wait: false, body)
    }

    private func held<T>(wait: Bool, _ body: () throws -> T) throws -> T? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(".fleet-manifest.lock").path
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable(errno) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX | (wait ? 0 : LOCK_NB)) != 0 {
            let code = errno
            if code == EINTR { continue }
            if !wait, code == EWOULDBLOCK { return nil }
            throw Failure.unavailable(code)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
