#if os(macOS)
import Foundation
import SSHMonCore
import SSHMonShared

/// Explicit build-track sandbox policy injected from the App target (`#if SSHMON_MAS` lives in `SSHMonApp`,
/// never inside `SSHMonKit` package targets where `SSHMON_MAS` is not defined).
public enum AirTTYCopilotSandboxPolicy: Equatable, Sendable {
    case directSubprocessAllowed
    case appStoreSandboxRestricted
}

public struct AirTTYCopilotDiscoveredModel: Equatable, Sendable {
    public let tier: AirTTYCopilotModelTier
    public let url: URL
    public let fileName: String
    public let quantization: String
    public let sizeBytes: UInt64

    public init(
        tier: AirTTYCopilotModelTier,
        url: URL,
        fileName: String,
        quantization: String,
        sizeBytes: UInt64
    ) {
        self.tier = tier
        self.url = url
        self.fileName = fileName
        self.quantization = quantization
        self.sizeBytes = sizeBytes
    }

    public var formattedSize: String {
        if sizeBytes >= 1_000_000_000 {
            return String(format: "%.2f GB", Double(sizeBytes) / 1_073_741_824.0)
        }
        return String(format: "%.0f MB", Double(sizeBytes) / 1_048_576.0)
    }
}

public enum AirTTYCopilotRuntimeAvailability: Equatable, Sendable {
    case ready
    case masSandboxRestricted
    case missingLlamaServer
    case missingModels(searchedDirectories: [String])

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var statusDescription: String {
        switch self {
        case .ready:
            return "本地推理引擎就绪"
        case .masSandboxRestricted:
            return "App Store 沙盒版仅启用内置确定性安全预检与候选补全"
        case .missingLlamaServer:
            return "未检测到 llama-server（可通过 brew install llama.cpp 安装或在下方指定路径）"
        case .missingModels:
            return "未检测到本地 GGUF 模型权重（请选择包含 fast/smart .gguf 的模型目录）"
        }
    }
}

public struct AirTTYCopilotRuntimeInventory: Equatable, Sendable {
    public let availability: AirTTYCopilotRuntimeAvailability
    public let serverBinaryURL: URL?
    public let fastModel: AirTTYCopilotDiscoveredModel?
    public let smartModel: AirTTYCopilotDiscoveredModel?
    public let searchedDirectories: [String]

    public init(
        availability: AirTTYCopilotRuntimeAvailability,
        serverBinaryURL: URL?,
        fastModel: AirTTYCopilotDiscoveredModel?,
        smartModel: AirTTYCopilotDiscoveredModel?,
        searchedDirectories: [String]
    ) {
        self.availability = availability
        self.serverBinaryURL = serverBinaryURL
        self.fastModel = fastModel
        self.smartModel = smartModel
        self.searchedDirectories = searchedDirectories
    }

    public func resolvedModel(for tier: AirTTYCopilotModelTier) -> AirTTYCopilotDiscoveredModel? {
        switch tier {
        case .fast: return fastModel ?? smartModel
        case .smart: return smartModel ?? fastModel
        }
    }
}

/// Discovers validated GGUF model weights (`GGUF` magic header + size floor) and `llama-server` binary.
public enum AirTTYCopilotModelLocator {
    public static let defaultLocalModelDirectory = "/Users/y/data/cub-model/copilpt/v3"
    private static let minimumValidGGUFBytes: UInt64 = 16 * 1_048_576
    private static let ggufMagic = Data([0x47, 0x47, 0x55, 0x46]) // "GGUF"

    public static func discover(
        dataRoot: AirTTYDataRoot,
        sandboxPolicy: AirTTYCopilotSandboxPolicy,
        customModelDirectory: String = "",
        customServerPath: String = ""
    ) -> AirTTYCopilotRuntimeInventory {
        guard sandboxPolicy == .directSubprocessAllowed else {
            return AirTTYCopilotRuntimeInventory(
                availability: .masSandboxRestricted,
                serverBinaryURL: nil,
                fastModel: nil,
                smartModel: nil,
                searchedDirectories: []
            )
        }
        let candidateDirs = candidateModelDirectories(dataRoot: dataRoot, customModelDirectory: customModelDirectory)
        let (fast, smart) = scanModels(in: candidateDirs)
        let serverURL = resolveServerBinary(customServerPath: customServerPath)
        let availability: AirTTYCopilotRuntimeAvailability
        if serverURL == nil {
            availability = .missingLlamaServer
        } else if fast == nil && smart == nil {
            availability = .missingModels(searchedDirectories: candidateDirs.map(\.path))
        } else {
            availability = .ready
        }
        return AirTTYCopilotRuntimeInventory(
            availability: availability,
            serverBinaryURL: serverURL,
            fastModel: fast,
            smartModel: smart,
            searchedDirectories: candidateDirs.map(\.path)
        )
    }

    public static func isValidGGUFFile(at url: URL) -> (valid: Bool, sizeBytes: UInt64) {
        let fm = FileManager.default
        let path = url.path
        guard path.lowercased().hasSuffix(".gguf"),
              let attrs = try? fm.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular || fileType == .typeSymbolicLink,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size >= minimumValidGGUFBytes,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return (false, 0)
        }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic == ggufMagic else {
            return (false, 0)
        }
        return (true, size)
    }

    private static func candidateModelDirectories(
        dataRoot: AirTTYDataRoot,
        customModelDirectory: String
    ) -> [URL] {
        var dirs: [URL] = []
        var seen = Set<String>()
        func appendDir(_ rawPath: String) {
            let expanded = (rawPath as NSString).expandingTildeInPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expanded.isEmpty else { return }
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            if seen.insert(url.path).inserted {
                dirs.append(url)
            }
        }

        if !customModelDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendDir(customModelDirectory)
        }
        if let persist = dataRoot.persistenceDirectory {
            appendDir(persist.appendingPathComponent("copilot/models", isDirectory: true).path)
        }
        if !dataRoot.paths.isOverridden {
            appendDir(defaultLocalModelDirectory)
        }
        return dirs
    }

    private static func scanModels(
        in directories: [URL]
    ) -> (fast: AirTTYCopilotDiscoveredModel?, smart: AirTTYCopilotDiscoveredModel?) {
        let fm = FileManager.default
        var fastCandidates: [(score: Int, model: AirTTYCopilotDiscoveredModel)] = []
        var smartCandidates: [(score: Int, model: AirTTYCopilotDiscoveredModel)] = []

        for (dirRank, dir) in directories.enumerated() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            let dirBonus = max(0, (10 - dirRank) * 100)
            for item in items where item.pathExtension.lowercased() == "gguf" {
                let check = isValidGGUFFile(at: item)
                guard check.valid else { continue }
                let name = item.lastPathComponent
                let low = name.lowercased()
                let quant = inferQuantization(from: name)
                if low.contains("fast") || low.contains("0.8b") {
                    var score = dirBonus
                    if low.contains("v3") { score += 40 }
                    if low.contains("r006") { score += 20 }
                    if quant == "Q4_K_M" { score += 15 } else if quant == "Q8_0" { score += 10 }
                    fastCandidates.append((score, AirTTYCopilotDiscoveredModel(
                        tier: .fast, url: item, fileName: name, quantization: quant, sizeBytes: check.sizeBytes
                    )))
                } else if low.contains("smart") || low.contains("2b") {
                    var score = dirBonus
                    if low.contains("v3") { score += 40 }
                    if low.contains("r006") { score += 20 }
                    if quant == "Q8_0" { score += 15 } else if quant == "Q4_K_M" { score += 10 }
                    smartCandidates.append((score, AirTTYCopilotDiscoveredModel(
                        tier: .smart, url: item, fileName: name, quantization: quant, sizeBytes: check.sizeBytes
                    )))
                }
            }
        }
        let bestFast = fastCandidates.max(by: { $0.score < $1.score })?.model
        let bestSmart = smartCandidates.max(by: { $0.score < $1.score })?.model
        return (bestFast, bestSmart)
    }

    private static func inferQuantization(from fileName: String) -> String {
        let upper = fileName.uppercased()
        for tag in ["Q4_K_M", "Q4_K_S", "Q5_K_M", "Q6_K", "Q8_0", "F16", "BF16"] where upper.contains(tag) {
            return tag
        }
        return "GGUF"
    }

    private static func resolveServerBinary(customServerPath: String) -> URL? {
        let fm = FileManager.default
        var paths: [String] = []
        let trimmedCustom = (customServerPath as NSString).expandingTildeInPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            paths.append(trimmedCustom)
        }
        if let bundleExec = Bundle.main.executableURL {
            paths.append(bundleExec.deletingLastPathComponent().appendingPathComponent("llama-server").path)
        }
        paths.append(contentsOf: [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
        ])
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                paths.append("\(dir)/llama-server")
            }
        }
        for path in paths where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }
}
#endif
