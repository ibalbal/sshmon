import Darwin
import Foundation

public extension SandboxPlanRequest {
    private static let maxSymlinkHops = 32

    private static let blockedRootPrefixes: [String] = [
        "/etc",
        "/private/etc",
        "/usr",
        "/system",
        "/var/run",
        "/private/var/run",
        "/run",
    ]
    private static let blockedComponents: Set<String> = [
        "docker.sock",
        ".ssh",
        ".aws",
        ".gnupg",
    ]
    private static let imageAllowedScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:/@-"
    )

    /// Validates all path, image, resource, and network invariants (including local symlink targets).
    func validated() throws -> SandboxPlanRequest {
        try validated(resolveSymlinks: true)
    }

    /// Validates all invariants; when `resolveSymlinks` is `true`, resolves existing local symlinks
    /// component-by-component left-to-right so relative/dangling symlink escapes fail closed.
    /// Pass `resolveSymlinks: false` when planning a workspace path targeting a remote Linux host.
    func validated(resolveSymlinks: Bool) throws -> SandboxPlanRequest {
        try validated(
            resolveSymlinks: resolveSymlinks,
            probeEntry: Self.posixProbeEntry
        )
    }

    internal enum SymlinkProbeOutcome: Equatable {
        case regular
        case symlink(target: String)
        case missing
        case unreadable
    }

    internal func validated(
        resolveSymlinks: Bool,
        probeEntry: (String) -> SymlinkProbeOutcome
    ) throws -> SandboxPlanRequest {
        try Self.rejectControlScalars(workspacePath, field: "workspacePath")
        try Self.rejectControlScalars(image, field: "image")
        try Self.rejectControlScalars(networkMode, field: "networkMode")

        let trimmedWorkspace = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWorkspace.isEmpty else {
            throw SandboxValidationError.emptyWorkspacePath
        }
        guard workspacePath.hasPrefix("/") else {
            throw SandboxValidationError.relativeWorkspacePath(workspacePath)
        }
        let rawSegments = workspacePath.split(separator: "/", omittingEmptySubsequences: false)
        if rawSegments.contains("..") {
            throw SandboxValidationError.traversalSegmentInWorkspacePath(workspacePath)
        }

        let lexicalNormalized = Self.normalizeLexicalAbsolutePath(workspacePath)
        try Self.rejectDangerousPath(lexicalNormalized, original: workspacePath)

        if resolveSymlinks {
            let resolved = try Self.resolveSymlinksLeftToRight(
                lexicalNormalized,
                original: workspacePath,
                probeEntry: probeEntry
            )
            try Self.rejectDangerousPath(resolved, original: workspacePath)
        }

        try Self.validateImage(image)

        guard Self.cpusRange.contains(cpus) else {
            throw SandboxValidationError.cpusOutOfRange(cpus)
        }
        guard Self.memoryMiBRange.contains(memoryMiB) else {
            throw SandboxValidationError.memoryMiBOutOfRange(memoryMiB)
        }
        guard Self.pidsLimitRange.contains(pidsLimit) else {
            throw SandboxValidationError.pidsLimitOutOfRange(pidsLimit)
        }
        guard Self.allowedNetworkModes.contains(networkMode) else {
            throw SandboxValidationError.invalidNetworkMode(networkMode)
        }

        var copy = self
        copy.workspacePath = lexicalNormalized
        return copy
    }

    private static func rejectControlScalars(_ value: String, field: String) throws {
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 {
                throw SandboxValidationError.forbiddenControlCharacter(field: field)
            }
        }
    }

    private static func normalizeLexicalAbsolutePath(_ raw: String) -> String {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    private static func rejectDangerousPath(_ path: String, original: String) throws {
        let lowered = path.lowercased()
        if lowered == "/" {
            throw SandboxValidationError.dangerousWorkspacePath(original)
        }
        for root in blockedRootPrefixes {
            if lowered == root || lowered.hasPrefix(root + "/") {
                throw SandboxValidationError.dangerousWorkspacePath(original)
            }
        }
        for component in lowered.split(separator: "/", omittingEmptySubsequences: true) {
            if blockedComponents.contains(String(component)) {
                throw SandboxValidationError.dangerousWorkspacePath(original)
            }
        }
    }

    /// POSIX-order left-to-right symlink resolver: resolves existing symlink ancestors *before*
    /// collapsing a subsequent `..`, fails closed on `EACCES`/`EPERM`/`ELOOP`/unreadable symlinks,
    /// and preserves macOS's SIP-protected synthetic root `/home -> /System/Volumes/Data/home`
    /// without exempting direct `/System/...` paths or user symlinks pointing there.
    private static func resolveSymlinksLeftToRight(
        _ normalizedAbsolutePath: String,
        original: String,
        probeEntry: (String) -> SymlinkProbeOutcome
    ) throws -> String {
        var resolvedParts: [String] = []
        var pending: [String] = normalizedAbsolutePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .reversed()
            .map(String.init)
        var hops = 0
        var startedAtSyntheticRootHome = false

        while let part = pending.popLast() {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if !resolvedParts.isEmpty {
                    resolvedParts.removeLast()
                }
                continue
            }
            let candidate = resolvedParts.isEmpty
                ? "/\(part)"
                : "/" + resolvedParts.joined(separator: "/") + "/\(part)"

            switch probeEntry(candidate) {
            case .regular, .missing:
                resolvedParts.append(part)
            case .unreadable:
                throw SandboxValidationError.dangerousWorkspacePath(original)
            case .symlink(let target):
                hops += 1
                guard hops <= maxSymlinkHops else {
                    throw SandboxValidationError.dangerousWorkspacePath(original)
                }
                // Always expand /home -> /System/Volumes/Data/home at full POSIX depth (4) so
                // subsequent '..' components cannot collapse '/System/Library' into '/Library'.
                if hops == 1 && resolvedParts.isEmpty
                    && isMacOSSyntheticRootHome(candidate: candidate, target: target) {
                    startedAtSyntheticRootHome = true
                }
                if target.hasPrefix("/") {
                    resolvedParts.removeAll(keepingCapacity: true)
                }
                let targetParts = target.split(separator: "/", omittingEmptySubsequences: true)
                for seg in targetParts.reversed() {
                    if seg != "." {
                        pending.append(String(seg))
                    }
                }
            }
        }
        if startedAtSyntheticRootHome,
           resolvedParts.count >= 4,
           resolvedParts[0].lowercased() == "system",
           resolvedParts[1].lowercased() == "volumes",
           resolvedParts[2].lowercased() == "data",
           resolvedParts[3].lowercased() == "home" {
            let suffix = resolvedParts.dropFirst(4)
            return suffix.isEmpty ? "/home" : "/home/" + suffix.joined(separator: "/")
        }
        return resolvedParts.isEmpty ? "/" : "/" + resolvedParts.joined(separator: "/")
    }

    private static func isMacOSSyntheticRootHome(candidate: String, target: String) -> Bool {
        guard candidate.lowercased() == "/home" else { return false }
        let trimmedTarget = target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedTarget == "System/Volumes/Data/home"
    }

    private static func posixProbeEntry(_ path: String) -> SymlinkProbeOutcome {
        var st = Darwin.stat()
        if Darwin.lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .missing
            }
            return .unreadable
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path),
                  !target.isEmpty else {
                return .unreadable
            }
            return .symlink(target: target)
        }
        return .regular
    }

    private static func validateImage(_ raw: String) throws {
        if raw.isEmpty { return }
        guard raw.utf8.count <= maxImageBytes, !raw.hasPrefix("-") else {
            throw SandboxValidationError.invalidImage(raw)
        }
        if raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            throw SandboxValidationError.invalidImage(raw)
        }
        guard raw.unicodeScalars.allSatisfy({ imageAllowedScalars.contains($0) }) else {
            throw SandboxValidationError.invalidImage(raw)
        }
        if raw.hasPrefix("/") || raw.hasSuffix("/")
            || raw.hasPrefix(":") || raw.hasSuffix(":")
            || raw.hasPrefix("@") || raw.hasSuffix("@")
            || raw.hasPrefix(".") || raw.hasSuffix(".")
            || raw.contains("..") || raw.contains("//") || raw.contains("@@") {
            throw SandboxValidationError.invalidImage(raw)
        }
    }
}
