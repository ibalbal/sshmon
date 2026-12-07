import Foundation

public extension SandboxPlanRequest {
    private static let maxSymlinkHops = 16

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

    /// Validates all invariants; when `resolveSymlinks` is `true`, resolves existing local ancestor
    /// symlinks (including chained/dangling symlinks) so escapes to blocked roots fail closed.
    func validated(resolveSymlinks: Bool) throws -> SandboxPlanRequest {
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

        if resolveSymlinks, let resolved = try Self.resolveExistingPrefixSymlinks(
            lexicalNormalized, original: workspacePath
        ) {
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

    private static func resolveExistingPrefixSymlinks(
        _ normalizedAbsolutePath: String,
        original: String
    ) throws -> String? {
        let fm = FileManager.default
        var candidate = normalizedAbsolutePath
        for _ in 0..<maxSymlinkHops {
            var current = candidate
            var trailing: [String] = []
            var hopped = false
            while current != "/" {
                let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: current)) != nil
                if fm.fileExists(atPath: current) || isSymlink {
                    if let resolvedPtr = realpath(current, nil) {
                        defer { free(resolvedPtr) }
                        let base = String(cString: resolvedPtr)
                        return appendTrailing(trailing, to: base)
                    }
                    if let target = try? fm.destinationOfSymbolicLink(atPath: current) {
                        let expanded: String
                        if target.hasPrefix("/") {
                            expanded = target
                        } else {
                            let parent = (current as NSString).deletingLastPathComponent
                            expanded = (parent as NSString).appendingPathComponent(target)
                        }
                        let combined = appendTrailing(trailing, to: expanded)
                        candidate = URL(fileURLWithPath: combined).standardizedFileURL.path
                        hopped = true
                        break
                    }
                    return nil
                }
                trailing.append((current as NSString).lastPathComponent)
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent.isEmpty ? "/" : parent
            }
            if !hopped { return candidate }
        }
        throw SandboxValidationError.dangerousWorkspacePath(original)
    }

    private static func appendTrailing(_ reversedParts: [String], to base: String) -> String {
        guard !reversedParts.isEmpty else { return normalizeLexicalAbsolutePath(base) }
        let joined = reversedParts.reversed().reduce(base) { acc, part in
            acc == "/" ? "/\(part)" : "\(acc)/\(part)"
        }
        return normalizeLexicalAbsolutePath(joined)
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
        if raw.hasPrefix("/") || raw.hasSuffix("/") || raw.hasPrefix(":") || raw.hasSuffix(":")
            || raw.contains("..") || raw.contains("//") {
            throw SandboxValidationError.invalidImage(raw)
        }
    }
}
