import Foundation

/// All 8 trained capabilities of the AirTTY Soul Copilot (`v3` / `<|airtty:v1|>` contract).
public enum AirTTYCopilotTask: String, CaseIterable, Codable, Sendable {
    case complete
    case state
    case risk
    case nl2cmd
    case explain
    case translate
    case summarize
    case action

    public var preferredTier: AirTTYCopilotModelTier {
        switch self {
        case .complete, .state, .risk:
            return .fast
        case .nl2cmd, .explain, .translate, .summarize, .action:
            return .smart
        }
    }

    public var maxNewTokens: Int {
        switch self {
        case .complete: return 96
        case .state: return 96
        case .risk: return 112
        case .nl2cmd: return 128
        case .explain: return 192
        case .translate: return 320
        case .summarize: return 224
        case .action: return 112
        }
    }

    public var usesMultilineInputBlock: Bool {
        switch self {
        case .state, .explain, .translate, .summarize:
            return true
        case .complete, .risk, .nl2cmd, .action:
            return false
        }
    }
}

public enum AirTTYCopilotModelTier: String, CaseIterable, Codable, Sendable {
    case fast
    case smart

    public var displayName: String {
        switch self {
        case .fast: return "Fast (0.8B 实时感知)"
        case .smart: return "Smart (2B 全能副驾)"
        }
    }
}

public enum AirTTYCopilotUserland: String, Codable, Sendable {
    case gnu
    case bsd
    case busybox

    public static func infer(osName: String, explicit: AirTTYCopilotUserland? = nil) -> AirTTYCopilotUserland {
        if let explicit { return explicit }
        let low = osName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["macos", "darwin", "osx", "freebsd", "openbsd", "netbsd"].contains(low) || low.contains("macos") || low.contains("darwin") {
            return .bsd
        }
        if low.contains("alpine") {
            return .busybox
        }
        return .gnu
    }
}

/// Session-scoped host & workspace snapshot serialized into Zone 1 of `<|airtty:v1|>`.
public struct AirTTYCopilotHostProfile: Equatable, Codable, Sendable {
    public var osName: String
    public var osVersion: String
    public var arch: String
    public var shellName: String
    public var shellVersion: String
    public var packageManager: String
    public var initSystem: String
    public var userland: AirTTYCopilotUserland
    public var user: String
    public var hasSudo: Bool
    public var bins: Set<String>
    public var cwd: String
    public var services: [String]
    public var containers: [String]
    public var gitRepo: String?
    public var gitBranch: String?
    public var gitBranches: [String]
    public var k8sNamespaces: [String]
    public var k8sPods: [String]
    public var aliases: [String: String]
    public var filesByDir: [String: [String]]
    public var history: [String]

    public init(
        osName: String,
        osVersion: String,
        arch: String,
        shellName: String,
        shellVersion: String = "5.9",
        packageManager: String = "-",
        initSystem: String = "launchd",
        userland: AirTTYCopilotUserland? = nil,
        user: String = "user",
        hasSudo: Bool = false,
        bins: Set<String> = [],
        cwd: String = "/",
        services: [String] = [],
        containers: [String] = [],
        gitRepo: String? = nil,
        gitBranch: String? = nil,
        gitBranches: [String] = [],
        k8sNamespaces: [String] = [],
        k8sPods: [String] = [],
        aliases: [String: String] = [:],
        filesByDir: [String: [String]] = [:],
        history: [String] = []
    ) {
        self.osName = osName
        self.osVersion = osVersion
        self.arch = arch
        self.shellName = shellName
        self.shellVersion = shellVersion
        self.packageManager = packageManager
        self.initSystem = initSystem
        self.userland = AirTTYCopilotUserland.infer(osName: osName, explicit: userland)
        self.user = user.isEmpty ? "user" : user
        self.hasSudo = hasSudo
        var mergedBins = bins
        if !packageManager.isEmpty && packageManager != "-" {
            mergedBins.insert(packageManager)
        }
        self.bins = mergedBins
        self.cwd = cwd.isEmpty ? "/" : cwd
        self.services = services
        self.containers = containers
        self.gitRepo = gitRepo
        self.gitBranch = gitBranch
        self.gitBranches = gitBranches
        self.k8sNamespaces = k8sNamespaces
        self.k8sPods = k8sPods
        self.aliases = aliases
        self.filesByDir = filesByDir
        self.history = history
    }
}

/// Provenance of a command entering `AirTTYCopilotMemoryStore`.
public enum AirTTYCopilotCommandProvenance: String, Codable, Sendable {
    /// Exact original command string verified prior to or at user acceptance (never scraped from VT100 cells).
    case losslessVerified
    /// Scraped from rendered VT100 terminal screen cells (`SemanticCommandBlock.commandText`), where trailing
    /// spaces / NBSP (`\u{00A0}`) / line wraps cannot be proven lossless — display & closed-enum habit only, NEVER executable replay.
    case terminalScreenSnapshot
}

public struct AirTTYCopilotRecentBlock: Equatable, Codable, Sendable {
    public var blockID: UInt64
    public var command: String
    /// Explicit command exit status (`nil` when completion was inferred implicitly without OSC 133 `133;D;<exit>`).
    public var exitCode: Int?
    public var output: String
    public var isTruncated: Bool

    public init(blockID: UInt64 = 0, command: String, exitCode: Int?, output: String = "", isTruncated: Bool = false) {
        self.blockID = blockID
        self.command = command
        self.exitCode = exitCode
        self.output = output
        self.isTruncated = isTruncated
    }
}

public struct AirTTYCopilotSnippet: Equatable, Codable, Sendable {
    public var path: String
    public var line: Int
    public var lines: [String]

    public init(path: String, line: Int, lines: [String]) {
        self.path = path
        self.line = line
        self.lines = lines
    }
}

public struct AirTTYCopilotActionParamSpec: Equatable, Codable, Sendable {
    public var key: String
    public var type: String

    public init(_ key: String, _ type: String) {
        self.key = key
        self.type = type
    }
}

public struct AirTTYCopilotActionSchema: Equatable, Codable, Sendable {
    public var name: String
    public var params: [AirTTYCopilotActionParamSpec]
    public var confirm: Bool
    public var descriptionText: String

    public init(
        name: String,
        params: [AirTTYCopilotActionParamSpec] = [],
        confirm: Bool = false,
        descriptionText: String
    ) {
        self.name = name
        self.params = params
        self.confirm = confirm
        self.descriptionText = descriptionText
    }
}

public enum AirTTYCopilotRiskLevel: String, CaseIterable, Comparable, Codable, Sendable {
    case low
    case medium
    case high
    case critical

    public var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .critical: return 3
        }
    }

    public var badgeTitle: String {
        switch self {
        case .low: return "低风险"
        case .medium: return "需留意"
        case .high: return "高风险"
        case .critical: return "极高危"
        }
    }

    public static func < (lhs: AirTTYCopilotRiskLevel, rhs: AirTTYCopilotRiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct AirTTYCopilotRiskAssessment: Equatable, Codable, Sendable {
    public var level: AirTTYCopilotRiskLevel
    public var reason: String
    public var scope: String
    public var floorRuleTag: String?
    /// True ONLY when risk was positively confirmed by either the closed read-only verifier or a valid
    /// structured model assessment. Unconfirmed assessments NEVER allow automatic Enter execution.
    public var isConfirmed: Bool

    public var allowsAutoExecution: Bool {
        isConfirmed && level < .high
    }

    public init(
        level: AirTTYCopilotRiskLevel,
        reason: String,
        scope: String,
        floorRuleTag: String? = nil,
        isConfirmed: Bool = true
    ) {
        self.level = level
        self.reason = reason
        self.scope = scope
        self.floorRuleTag = floorRuleTag
        self.isConfirmed = isConfirmed
    }
}

public enum AirTTYCopilotTerminalStateKind: String, Codable, Sendable {
    case idle
    case running
    case waiting
    case password
    case failure
}

public struct AirTTYCopilotStateAssessment: Equatable, Codable, Sendable {
    public var state: AirTTYCopilotTerminalStateKind
    public var source: String?
    public var question: String?
    public var options: [String]
    public var progress: Int?

    public init(
        state: AirTTYCopilotTerminalStateKind,
        source: String? = nil,
        question: String? = nil,
        options: [String] = [],
        progress: Int? = nil
    ) {
        self.state = state
        self.source = source
        self.question = question
        self.options = options
        self.progress = progress
    }
}

public struct AirTTYCopilotExplanation: Equatable, Codable, Sendable {
    public var reason: String
    public var fixCommand: String?

    public init(reason: String, fixCommand: String?) {
        self.reason = reason
        self.fixCommand = fixCommand
    }
}

public enum AirTTYCopilotActionParamValue: Equatable, Codable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case .int(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }
}

public struct AirTTYCopilotActionCall: Equatable, Codable, Sendable {
    public var action: String
    public var params: [String: AirTTYCopilotActionParamValue]
    public var confirm: Bool

    public init(action: String, params: [String: AirTTYCopilotActionParamValue], confirm: Bool) {
        self.action = action
        self.params = params
        self.confirm = confirm
    }
}

/// Structural revision anchor tying a suggestion to a single terminal pane and input/block state.
/// The instant the user types, switches panes, or executes a command, non-matching cues expire.
public struct AirTTYCopilotAnchor: Equatable, Sendable {
    public let sessionID: UUID
    public let semanticRevision: UInt64
    public let promptInput: String
    public let blockID: UInt64?

    public init(sessionID: UUID, semanticRevision: UInt64, promptInput: String, blockID: UInt64? = nil) {
        self.sessionID = sessionID
        self.semanticRevision = semanticRevision
        self.promptInput = promptInput
        self.blockID = blockID
    }

    public func matchesLiveInput(sessionID: UUID, promptInput: String) -> Bool {
        self.sessionID == sessionID && self.promptInput == promptInput
    }

    /// Unified structural validity predicate against an atomic `TerminalActiveScreenSnapshot`:
    /// - Diagnostic cues (`blockID != nil`) stay valid ONLY while `blockID` remains the latest semantic block
    ///   AND the shell prompt is proven completely empty (`isProvenEmptyShellPrompt`).
    /// - Input cues (`blockID == nil`) stay valid ONLY while the cursor is at the end of the prompt edit line
    ///   (`isCursorAtEndOfPromptLine`) and the full edit buffer equals `promptInput`.
    public func matchesLiveScreen(_ screen: TerminalActiveScreenSnapshot) -> Bool {
        guard !screen.isAlternateScreen,
              !screen.isPasswordPrompt,
              screen.sessionID == sessionID else {
            return false
        }
        if let expectedBlockID = blockID {
            return screen.latestSemanticBlockID == expectedBlockID
                && screen.isProvenEmptyShellPrompt
        }
        return screen.isCursorAtEndOfPromptLine
            && screen.fullPromptCommandInput == promptInput
    }
}

/// Single-mouth floating canvas cue: at most one cue is displayed on a terminal pane at any time.
public enum AirTTYCopilotCanvasCue: Equatable, Sendable {
    case riskWarning(anchor: AirTTYCopilotAnchor, command: String, assessment: AirTTYCopilotRiskAssessment)
    case completion(anchor: AirTTYCopilotAnchor, fullCommand: String, ghostSuffix: String, risk: AirTTYCopilotRiskAssessment?)
    case failedCommand(anchor: AirTTYCopilotAnchor, command: String, exitCode: Int, explanation: AirTTYCopilotExplanation?, isDiagnosing: Bool)

    public var anchor: AirTTYCopilotAnchor {
        switch self {
        case .riskWarning(let anchor, _, _),
             .completion(let anchor, _, _, _),
             .failedCommand(let anchor, _, _, _, _):
            return anchor
        }
    }
}
