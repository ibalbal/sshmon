import Darwin
import Foundation

/// Symlink-aware canonical POSIX path resolver used by `LocalWorkspaceFileProvider`
/// to enforce worktree root jails across existing files, non-existent leaves, and dangling symlinks.
enum LocalWorkspacePathJail {
    static func isPath(_ candidate: String, insideCanonicalRoot root: String) -> Bool {
        if root == "/" { return candidate.hasPrefix("/") }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    static func posixRealpath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    static func posixStat(_ path: String, followSymlinks: Bool) -> (status: Int32, info: Darwin.stat) {
        var st = Darwin.stat()
        let flags: Int32 = followSymlinks ? 0 : AT_SYMLINK_NOFOLLOW
        let rc = Darwin.fstatat(AT_FDCWD, path, &st, flags)
        return (rc, st)
    }

    static func canonicalizeExistingOrLexical(_ rawPath: String) -> String {
        let normalized = SFTPPath.normalize(rawPath)
        if let real = posixRealpath(normalized) {
            return real
        }
        var current = normalized
        var tail: [String] = []
        while current != "/" {
            let parent = SFTPPath.parent(of: current)
            let leaf = (current as NSString).lastPathComponent
            tail.append(leaf)
            if let realParent = posixRealpath(parent) {
                let suffix = tail.reversed().joined(separator: "/")
                return realParent == "/" ? "/\(suffix)" : "\(realParent)/\(suffix)"
            }
            if parent == current { break }
            current = parent
        }
        return URL(fileURLWithPath: normalized).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func resolve(
        rawPath: String,
        canonicalRoot: String,
        isLockedToRoot: Bool,
        followLeafSymlink: Bool
    ) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\0") else {
            throw WorkspaceFileProviderError.invalidPath("路径包含空字符。")
        }
        let combined: String
        if trimmed.isEmpty || trimmed == "." {
            combined = canonicalRoot
        } else if trimmed.hasPrefix("/") {
            combined = trimmed
        } else {
            combined = canonicalRoot == "/" ? "/\(trimmed)" : "\(canonicalRoot)/\(trimmed)"
        }

        let lexical = SFTPPath.normalize(combined)
        let resolved: String
        if followLeafSymlink {
            resolved = try resolveFollowingSymlinks(combined, lexicalFallback: lexical)
        } else {
            resolved = try resolveParentOnly(combined, lexicalFallback: lexical)
        }

        if isLockedToRoot && !isPath(resolved, insideCanonicalRoot: canonicalRoot) {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: rawPath, root: canonicalRoot)
        }
        return resolved
    }

    private static func resolveFollowingSymlinks(_ rawPath: String, lexicalFallback: String) throws -> String {
        if let real = posixRealpath(rawPath) {
            return real
        }
        let lstatRes = posixStat(rawPath, followSymlinks: false)
        if lstatRes.status == 0, (lstatRes.info.st_mode & S_IFMT) == S_IFLNK {
            return try resolveSymlinkChain(at: rawPath, maxHops: 32)
        }
        return try resolveDeepestExistingAncestor(of: rawPath, lexicalFallback: lexicalFallback)
    }

    private static func resolveParentOnly(_ rawPath: String, lexicalFallback: String) throws -> String {
        let cleaned = rawPath.count > 1 && rawPath.hasSuffix("/")
            ? String(rawPath.dropLast())
            : rawPath
        if cleaned == "/" { return "/" }
        let ns = cleaned as NSString
        let leaf = ns.lastPathComponent
        let parentRaw = ns.deletingLastPathComponent
        if leaf == "." || leaf == ".." || leaf.isEmpty {
            return try resolveFollowingSymlinks(cleaned, lexicalFallback: lexicalFallback)
        }
        let parentBase = parentRaw.isEmpty ? "/" : parentRaw
        let resolvedParent = try resolveFollowingSymlinks(parentBase, lexicalFallback: SFTPPath.normalize(parentBase))
        return resolvedParent == "/" ? "/\(leaf)" : "\(resolvedParent)/\(leaf)"
    }

    private static func resolveDeepestExistingAncestor(of rawPath: String, lexicalFallback: String) throws -> String {
        var segments: [String] = []
        var probe = rawPath.count > 1 && rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
        while probe != "/" && !probe.isEmpty {
            if let real = posixRealpath(probe) {
                return applyRelativeSegments(segments.reversed(), onto: real)
            }
            let lstatRes = posixStat(probe, followSymlinks: false)
            if lstatRes.status == 0, (lstatRes.info.st_mode & S_IFMT) == S_IFLNK {
                let target = try resolveSymlinkChain(at: probe, maxHops: 32)
                return applyRelativeSegments(segments.reversed(), onto: target)
            }
            let ns = probe as NSString
            let leaf = ns.lastPathComponent
            let parent = ns.deletingLastPathComponent
            if leaf == ".." {
                return canonicalizeExistingOrLexical(lexicalFallback)
            }
            if !leaf.isEmpty && leaf != "." {
                segments.append(leaf)
            }
            if parent == probe { break }
            probe = parent.isEmpty ? "/" : parent
        }
        return applyRelativeSegments(segments.reversed(), onto: "/")
    }

    private static func resolveSymlinkChain(at symlinkPath: String, maxHops: Int) throws -> String {
        var current = symlinkPath
        var remaining = maxHops
        while remaining > 0 {
            remaining -= 1
            if let real = posixRealpath(current) {
                return real
            }
            let lstatRes = posixStat(current, followSymlinks: false)
            guard lstatRes.status == 0, (lstatRes.info.st_mode & S_IFMT) == S_IFLNK else {
                return canonicalizeExistingOrLexical(current)
            }
            guard let linkTarget = readLinkTarget(at: current) else {
                throw WorkspaceFileProviderError.ioFailure("无法解析符号链接：\(current)")
            }
            if linkTarget.hasPrefix("/") {
                current = linkTarget
            } else {
                let parent = (current as NSString).deletingLastPathComponent
                let parentBase = parent.isEmpty ? "/" : parent
                let resolvedParent = posixRealpath(parentBase) ?? canonicalizeExistingOrLexical(parentBase)
                current = resolvedParent == "/" ? "/\(linkTarget)" : "\(resolvedParent)/\(linkTarget)"
            }
        }
        throw WorkspaceFileProviderError.invalidPath("符号链接层级过深或存在循环。")
    }

    private static func readLinkTarget(at path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = Darwin.readlink(path, &buf, Int(PATH_MAX))
        guard len > 0 else { return nil }
        buf[len] = 0
        return String(decoding: buf.prefix(len).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func applyRelativeSegments<S: Sequence>(
        _ segments: S,
        onto base: String
    ) -> String where S.Element == String {
        var parts = base == "/" ? [] : base.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for seg in segments {
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(seg)
            }
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }
}
