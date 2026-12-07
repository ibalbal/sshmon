import Foundation

/// Opt-in hardened isolation backend identifiers supported by `mesh/sandbox`.
public enum SandboxBackendKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case docker = "docker"
    case devcontainer = "devcontainer"
    case appleVZ = "apple_vz"
}

/// Probe result for a single sandbox backend (`GET /v1/sandbox/backends`).
public struct SandboxBackendStatus: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var kind: SandboxBackendKind
    public var displayName: String
    public var available: Bool
    public var binaryPath: String
    public var version: String
    public var reason: String

    public var id: String { kind.rawValue }

    public init(
        kind: SandboxBackendKind,
        displayName: String = "",
        available: Bool = false,
        binaryPath: String = "",
        version: String = "",
        reason: String = ""
    ) {
        self.kind = kind
        self.displayName = displayName
        self.available = available
        self.binaryPath = binaryPath
        self.version = version
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case kind, displayName, available, binaryPath, version, reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(SandboxBackendKind.self, forKey: .kind)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        binaryPath = try c.decodeIfPresent(String.self, forKey: .binaryPath) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
    }
}

/// Fail-closed pre-flight validation errors raised by `SandboxPlanRequest.validated()`.
public enum SandboxValidationError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case emptyWorkspacePath
    case relativeWorkspacePath(String)
    case forbiddenControlCharacter(field: String)
    case traversalSegmentInWorkspacePath(String)
    case dangerousWorkspacePath(String)
    case invalidImage(String)
    case cpusOutOfRange(Int)
    case memoryMiBOutOfRange(Int)
    case pidsLimitOutOfRange(Int)
    case invalidNetworkMode(String)

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspacePath:
            return "Workspace path must not be empty."
        case .relativeWorkspacePath(let path):
            return "Workspace path must be absolute: \(path)"
        case .forbiddenControlCharacter(let field):
            return "Field '\(field)' contains forbidden control or NUL characters."
        case .traversalSegmentInWorkspacePath(let path):
            return "Workspace path must not contain '..' traversal segments: \(path)"
        case .dangerousWorkspacePath(let path):
            return "Workspace path targets a blocked system or credential location: \(path)"
        case .invalidImage(let image):
            return "Sandbox image reference is invalid: \(image)"
        case .cpusOutOfRange(let cpus):
            return "Sandbox CPU limit must be within \(SandboxPlanRequest.cpusRange), got \(cpus)."
        case .memoryMiBOutOfRange(let mem):
            return "Sandbox memoryMiB must be within \(SandboxPlanRequest.memoryMiBRange), got \(mem)."
        case .pidsLimitOutOfRange(let pids):
            return "Sandbox pidsLimit must be within \(SandboxPlanRequest.pidsLimitRange), got \(pids)."
        case .invalidNetworkMode(let mode):
            return "Sandbox networkMode must be 'bridge' or 'none', got '\(mode)'."
        }
    }
}

/// Request payload for `POST /v1/sandbox/plan` with strict client-side pre-flight validation.
public struct SandboxPlanRequest: Codable, Equatable, Hashable, Sendable {
    public static let cpusRange = 1...64
    public static let memoryMiBRange = 256...131_072
    public static let pidsLimitRange = 32...4_096
    public static let allowedNetworkModes: Set<String> = ["bridge", "none"]
    public static let maxImageBytes = 256

    public var backend: SandboxBackendKind
    public var workspacePath: String
    public var image: String
    public var cpus: Int
    public var memoryMiB: Int
    public var pidsLimit: Int
    public var readOnlyRoot: Bool
    public var networkMode: String

    public init(
        backend: SandboxBackendKind = .docker,
        workspacePath: String,
        image: String = "",
        cpus: Int = 2,
        memoryMiB: Int = 2_048,
        pidsLimit: Int = 256,
        readOnlyRoot: Bool = true,
        networkMode: String = "none"
    ) {
        self.backend = backend
        self.workspacePath = workspacePath
        self.image = image
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.pidsLimit = pidsLimit
        self.readOnlyRoot = readOnlyRoot
        self.networkMode = networkMode
    }
}

/// Severity of a sandbox isolation guardrail finding.
public enum SandboxGuardrailSeverity: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case info = "info"
    case warn = "warn"
    case block = "block"
}

/// Single policy/hardening finding emitted during `POST /v1/sandbox/plan`.
public struct SandboxGuardrailFinding: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var severity: SandboxGuardrailSeverity
    public var code: String
    public var message: String

    public var id: String { "\(severity.rawValue):\(code):\(message)" }

    public init(severity: SandboxGuardrailSeverity, code: String, message: String) {
        self.severity = severity
        self.code = code
        self.message = message
    }
}

/// Redacted summary of `.devcontainer/devcontainer.json` — stores `envKeys` names only, never values.
public struct DevcontainerSummary: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var image: String
    public var workspaceFolder: String
    public var remoteUser: String
    public var forwardPorts: [Int]
    public var envKeys: [String]

    public init(
        name: String = "",
        image: String = "",
        workspaceFolder: String = "",
        remoteUser: String = "",
        forwardPorts: [Int] = [],
        envKeys: [String] = []
    ) {
        self.name = name
        self.image = image
        self.workspaceFolder = workspaceFolder
        self.remoteUser = remoteUser
        self.forwardPorts = forwardPorts
        self.envKeys = Self.sanitizeEnvKeys(envKeys)
    }

    /// Keeps strict environment variable *key names* only; drops any `KEY=VALUE` pair or unsafe entry.
    public static func sanitizeEnvKeys(_ rawKeys: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawKeys {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("="),
                  trimmed.utf8.count <= 128,
                  trimmed.unicodeScalars.allSatisfy({ s in
                      let v = s.value
                      return (v >= 0x30 && v <= 0x39)
                          || (v >= 0x41 && v <= 0x5A)
                          || (v >= 0x61 && v <= 0x7A)
                          || v == 0x5F
                  }) else {
                continue
            }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case name, image, workspaceFolder, remoteUser, forwardPorts, envKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        workspaceFolder = try c.decodeIfPresent(String.self, forKey: .workspaceFolder) ?? ""
        remoteUser = try c.decodeIfPresent(String.self, forKey: .remoteUser) ?? ""
        forwardPorts = try c.decodeIfPresent([Int].self, forKey: .forwardPorts) ?? []
        envKeys = Self.sanitizeEnvKeys(try c.decodeIfPresent([String].self, forKey: .envKeys) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(image, forKey: .image)
        try c.encode(workspaceFolder, forKey: .workspaceFolder)
        try c.encode(remoteUser, forKey: .remoteUser)
        try c.encode(forwardPorts, forKey: .forwardPorts)
        try c.encode(Self.sanitizeEnvKeys(envKeys), forKey: .envKeys)
    }
}

/// Wire response for `POST /v1/sandbox/plan`.
public struct SandboxPlanReport: Codable, Equatable, Hashable, Sendable {
    public var backend: SandboxBackendKind
    public var allowed: Bool
    public var image: String
    public var workspacePath: String
    public var workspaceMount: String
    public var hardenedArgs: [String]
    public var devcontainer: DevcontainerSummary?
    public var findings: [SandboxGuardrailFinding]

    public var hasBlockingFindings: Bool {
        findings.contains { $0.severity == .block }
    }

    public init(
        backend: SandboxBackendKind,
        allowed: Bool,
        image: String = "",
        workspacePath: String = "",
        workspaceMount: String = "",
        hardenedArgs: [String] = [],
        devcontainer: DevcontainerSummary? = nil,
        findings: [SandboxGuardrailFinding] = []
    ) {
        self.backend = backend
        self.allowed = allowed
        self.image = image
        self.workspacePath = workspacePath
        self.workspaceMount = workspaceMount
        self.hardenedArgs = hardenedArgs
        self.devcontainer = devcontainer
        self.findings = findings
    }

    private enum CodingKeys: String, CodingKey {
        case backend, allowed, image, workspacePath, workspaceMount
        case hardenedArgs, devcontainer, findings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backend = try c.decode(SandboxBackendKind.self, forKey: .backend)
        allowed = try c.decodeIfPresent(Bool.self, forKey: .allowed) ?? false
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        workspacePath = try c.decodeIfPresent(String.self, forKey: .workspacePath) ?? ""
        workspaceMount = try c.decodeIfPresent(String.self, forKey: .workspaceMount) ?? ""
        hardenedArgs = try c.decodeIfPresent([String].self, forKey: .hardenedArgs) ?? []
        devcontainer = try c.decodeIfPresent(DevcontainerSummary.self, forKey: .devcontainer)
        findings = try c.decodeIfPresent([SandboxGuardrailFinding].self, forKey: .findings) ?? []
    }
}

/// Running or stopped sandbox container/VM descriptor returned by `GET /v1/sandbox/instances`.
public struct SandboxInstanceInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var backend: SandboxBackendKind
    public var name: String
    public var image: String
    public var workspacePath: String
    public var status: String
    public var createdAtUnixMs: Int64

    public init(
        id: String,
        backend: SandboxBackendKind,
        name: String = "",
        image: String = "",
        workspacePath: String = "",
        status: String = "",
        createdAtUnixMs: Int64 = 0
    ) {
        self.id = id
        self.backend = backend
        self.name = name
        self.image = image
        self.workspacePath = workspacePath
        self.status = status
        self.createdAtUnixMs = createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, backend, name, image, workspacePath, status, createdAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        backend = try c.decode(SandboxBackendKind.self, forKey: .backend)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        workspacePath = try c.decodeIfPresent(String.self, forKey: .workspacePath) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
    }
}

/// Wire response wrapper for `GET /v1/sandbox/backends`.
public struct SandboxBackendsResponse: Codable, Equatable, Hashable, Sendable {
    public var backends: [SandboxBackendStatus]

    public init(backends: [SandboxBackendStatus] = []) {
        self.backends = backends
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backends = try c.decodeIfPresent([SandboxBackendStatus].self, forKey: .backends) ?? []
    }
}

/// Wire response wrapper for `GET /v1/sandbox/instances`.
public struct SandboxInstancesResponse: Codable, Equatable, Hashable, Sendable {
    public var instances: [SandboxInstanceInfo]

    public init(instances: [SandboxInstanceInfo] = []) {
        self.instances = instances
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        instances = try c.decodeIfPresent([SandboxInstanceInfo].self, forKey: .instances) ?? []
    }
}
