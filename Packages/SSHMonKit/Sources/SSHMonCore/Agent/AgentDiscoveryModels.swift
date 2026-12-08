import Foundation

/// How AirTTY obtains compliant quota / rate-limit telemetry for a given AI CLI engine.
public enum AgentQuotaSupportKind: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case autoLocalLog = "auto_local_log"
    case officialHook = "official_hook"
    case terminalBannerOnly = "terminal_banner_only"
}

/// Static catalog entry describing one of the canonical AI CLI engines supported by AirTTY.
public struct AgentCLIDescriptor: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String { engine }
    public var engine: String
    public var displayName: String
    public var binaryName: String
    public var relativeConfigDir: String
    public var transportMode: String
    public var quotaSupport: AgentQuotaSupportKind
    public var versionArguments: [String]

    public init(
        engine: String,
        displayName: String,
        binaryName: String,
        relativeConfigDir: String,
        transportMode: String,
        quotaSupport: AgentQuotaSupportKind,
        versionArguments: [String] = ["--version"]
    ) {
        self.engine = engine
        self.displayName = displayName
        self.binaryName = binaryName
        self.relativeConfigDir = relativeConfigDir
        self.transportMode = transportMode
        self.quotaSupport = quotaSupport
        self.versionArguments = versionArguments
    }
}

/// Discovery status of a single AI CLI engine on a local or remote node.
public struct DetectedAgentCLI: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String { "\(nodeID)::\(engine)" }
    public var engine: String
    public var displayName: String
    public var binaryName: String
    public var isInstalled: Bool
    public var binaryPath: String?
    public var version: String?
    public var hasConfigDir: Bool
    public var configPath: String?
    public var transportMode: String
    public var quotaSupport: AgentQuotaSupportKind
    public var nodeID: String
    public var probedAtUnixMs: Int64

    public var canonicalAgentKind: CanonicalAgentKind {
        CanonicalAgentKind(rawValue: engine.lowercased()) ?? .other
    }

    public static var catalog: [AgentCLIDescriptor] {
        AgentCLICatalog.all
    }

    public init(
        engine: String,
        displayName: String,
        binaryName: String,
        isInstalled: Bool = false,
        binaryPath: String? = nil,
        version: String? = nil,
        hasConfigDir: Bool = false,
        configPath: String? = nil,
        transportMode: String,
        quotaSupport: AgentQuotaSupportKind,
        nodeID: String = "local",
        probedAtUnixMs: Int64 = 0
    ) {
        self.engine = engine
        self.displayName = displayName
        self.binaryName = binaryName
        self.isInstalled = isInstalled
        self.binaryPath = binaryPath
        self.version = version
        self.hasConfigDir = hasConfigDir
        self.configPath = configPath
        self.transportMode = transportMode
        self.quotaSupport = quotaSupport
        self.nodeID = nodeID
        self.probedAtUnixMs = probedAtUnixMs
    }

    public static func from(
        descriptor: AgentCLIDescriptor,
        nodeID: String,
        isInstalled: Bool = false,
        binaryPath: String? = nil,
        version: String? = nil,
        hasConfigDir: Bool = false,
        configPath: String? = nil,
        probedAtUnixMs: Int64
    ) -> DetectedAgentCLI {
        DetectedAgentCLI(
            engine: descriptor.engine,
            displayName: descriptor.displayName,
            binaryName: descriptor.binaryName,
            isInstalled: isInstalled,
            binaryPath: binaryPath,
            version: version,
            hasConfigDir: hasConfigDir,
            configPath: configPath,
            transportMode: descriptor.transportMode,
            quotaSupport: descriptor.quotaSupport,
            nodeID: nodeID,
            probedAtUnixMs: probedAtUnixMs
        )
    }
}

/// Canonical static descriptor catalog for the 5 supported AI CLI engines.
public enum AgentCLICatalog: Sendable {
    public static let all: [AgentCLIDescriptor] = [
        AgentCLIDescriptor(
            engine: "claude",
            displayName: "Claude Code",
            binaryName: "claude",
            relativeConfigDir: ".claude",
            transportMode: AgentTransportKind.claudeStreamJSON.rawValue,
            quotaSupport: .officialHook
        ),
        AgentCLIDescriptor(
            engine: "codex",
            displayName: "Codex CLI",
            binaryName: "codex",
            relativeConfigDir: ".codex",
            transportMode: AgentTransportKind.codexAppServer.rawValue,
            quotaSupport: .autoLocalLog
        ),
        AgentCLIDescriptor(
            engine: "gemini",
            displayName: "Gemini CLI",
            binaryName: "gemini",
            relativeConfigDir: ".gemini",
            transportMode: AgentTransportKind.acp.rawValue,
            quotaSupport: .terminalBannerOnly
        ),
        AgentCLIDescriptor(
            engine: "agy",
            displayName: "Antigravity CLI",
            binaryName: "agy",
            relativeConfigDir: ".gemini/antigravity-cli",
            transportMode: AgentTransportKind.acp.rawValue,
            quotaSupport: .terminalBannerOnly
        ),
        AgentCLIDescriptor(
            engine: "opencode",
            displayName: "OpenCode",
            binaryName: "opencode",
            relativeConfigDir: ".config/opencode",
            transportMode: AgentTransportKind.acp.rawValue,
            quotaSupport: .terminalBannerOnly
        ),
    ]

    public static func descriptor(for engine: String) -> AgentCLIDescriptor? {
        let key = engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all.first { $0.engine == key }
    }

    /// Extracts a sanitized semantic version token (e.g. `2.1.337`) from `--version`
    /// output in bounded O(n) time, falling back to the cleaned first non-empty line.
    public static func extractVersion(from rawOutput: String, maxFallbackLength: Int = 64) -> String? {
        let bounded = rawOutput.count > 4096 ? String(rawOutput.prefix(4096)) : rawOutput
        let stripped = stripANSIAndControls(bounded)
        let lines = stripped
            .split(whereSeparator: \.isNewline)
            .prefix(16)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let firstLine = lines.first else { return nil }

        for line in lines {
            if let semver = firstSemverToken(in: line) {
                return semver
            }
        }
        if firstLine.count <= maxFallbackLength {
            return firstLine
        }
        return String(firstLine.prefix(maxFallbackLength)).trimmingCharacters(in: .whitespaces)
    }

    private static func stripANSIAndControls(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x1B, i + 1 < bytes.count {
                let next = bytes[i + 1]
                if next == UInt8(ascii: "[") {
                    i += 2
                    while i < bytes.count && !(bytes[i] >= 0x40 && bytes[i] <= 0x7E) { i += 1 }
                    if i < bytes.count { i += 1 }
                    continue
                }
                if next == UInt8(ascii: "]") {
                    i += 2
                    while i < bytes.count {
                        if bytes[i] == 0x07 { i += 1; break }
                        if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "\\") {
                            i += 2; break
                        }
                        i += 1
                    }
                    continue
                }
                if next >= 0x20 && next <= 0x7E {
                    i += 2
                    continue
                }
            }
            if b == 0x0D {
                out.append(0x0A)
                i += (i + 1 < bytes.count && bytes[i + 1] == 0x0A) ? 2 : 1
                continue
            }
            if b == 0x09 {
                out.append(0x20)
                i += 1
                continue
            }
            if b < 0x20 && b != 0x0A {
                i += 1
                continue
            }
            if b == 0x7F {
                i += 1
                continue
            }
            out.append(b)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func firstSemverToken(in line: String) -> String? {
        let scalars = Array(line.unicodeScalars)
        let n = scalars.count
        var i = 0
        while i < n {
            let start = i
            if scalars[i] == "v" || scalars[i] == "V" {
                let prevIsWord = i > 0 && isIdentifierScalar(scalars[i - 1])
                if !prevIsWord, i + 1 < n, isASCIIDigit(scalars[i + 1]) {
                    i += 1
                } else {
                    i += 1
                    continue
                }
            } else if isASCIIDigit(scalars[i]) {
                if i > 0 && (isIdentifierScalar(scalars[i - 1]) || scalars[i - 1] == ".") {
                    i += 1
                    continue
                }
            } else {
                i += 1
                continue
            }

            let numStart = i
            guard let majorEnd = scanDigits(scalars, from: numStart), majorEnd < n, scalars[majorEnd] == "." else {
                i = start + 1
                continue
            }
            guard let minorEnd = scanDigits(scalars, from: majorEnd + 1) else {
                i = start + 1
                continue
            }
            var end = minorEnd
            var hasPatch = false
            if end < n, scalars[end] == ".", let patchEnd = scanDigits(scalars, from: end + 1) {
                end = patchEnd
                hasPatch = true
            }
            guard hasPatch else {
                i = end
                continue
            }
            if end < n, scalars[end] == "-" {
                var preEnd = end + 1
                while preEnd < n && isPrereleaseScalar(scalars[preEnd]) {
                    preEnd += 1
                }
                while preEnd > end + 1 && scalars[preEnd - 1] == "." {
                    preEnd -= 1
                }
                if preEnd > end + 1 {
                    end = preEnd
                }
            }
            if end < n && (isIdentifierScalar(scalars[end]) || scalars[end] == ".") {
                i = end
                continue
            }
            return String(String.UnicodeScalarView(scalars[numStart..<end]))
        }
        return nil
    }

    private static func scanDigits(_ scalars: [UnicodeScalar], from idx: Int) -> Int? {
        var j = idx
        while j < scalars.count && isASCIIDigit(scalars[j]) { j += 1 }
        return j > idx ? j : nil
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    private static func isIdentifierScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }

    private static func isPrereleaseScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x2D || v == 0x2E
    }
}
