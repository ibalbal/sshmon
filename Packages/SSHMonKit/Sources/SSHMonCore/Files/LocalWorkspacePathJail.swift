import Darwin
import Foundation

/// Symlink-aware canonical POSIX path walker used by `LocalWorkspaceFileProvider`
/// to enforce worktree root jails across existing files, non-existent leaves,
/// chained dangling symlinks, and `..` traversal after dangling symlinks.
enum LocalWorkspacePathJail {
    static let maxSymlinkHops = 32

    struct PosixStatResult: Sendable {
        let status: Int32
        let errNo: Int32
        let info: Darwin.stat
    }

    static func isPath(_ candidate: String, insideCanonicalRoot root: String) -> Bool {
        if root == "/" { return candidate.hasPrefix("/") }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    static func posixRealpath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    static func posixStat(_ path: String, followSymlinks: Bool) -> PosixStatResult {
        var st = Darwin.stat()
        let flags: Int32 = followSymlinks ? 0 : AT_SYMLINK_NOFOLLOW
        let rc = Darwin.fstatat(AT_FDCWD, path, &st, flags)
        let err: Int32 = rc == 0 ? 0 : errno
        return PosixStatResult(status: rc, errNo: err, info: st)
    }

    static func canonicalizeExistingOrLexical(_ rawPath: String) -> String {
        let absolute: String
        if rawPath.hasPrefix("/") {
            absolute = rawPath
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            absolute = cwd == "/" ? "/\(rawPath)" : "\(cwd)/\(rawPath)"
        }
        if let walked = try? walkCanonicalComponents(absolutePath: absolute, followLeafSymlink: true) {
            return walked
        }
        return URL(fileURLWithPath: SFTPPath.normalize(absolute))
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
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

        let resolved = try walkCanonicalComponents(
            absolutePath: combined,
            followLeafSymlink: followLeafSymlink
        )
        if isLockedToRoot && !isPath(resolved, insideCanonicalRoot: canonicalRoot) {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: rawPath, root: canonicalRoot)
        }
        return resolved
    }

    /// Left-to-right POSIX path resolution expanding every symlink component (including dangling
    /// symlink targets via `readlink`) with a shared `maxSymlinkHops` budget so `hop -> escape/sub`
    /// and `dangling_escape/..` never bypass the root jail.
    private static func walkCanonicalComponents(
        absolutePath: String,
        followLeafSymlink: Bool
    ) throws -> String {
        var resolved: [String] = []
        // Store pending components in reversed order so popLast() is O(1).
        var pending: [String] = absolutePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .reversed()
        var remainingHops = maxSymlinkHops

        while let segment = pending.popLast() {
            if segment.isEmpty || segment == "." {
                continue
            }
            if segment == ".." {
                if !resolved.isEmpty {
                    resolved.removeLast()
                }
                continue
            }

            let isLeaf = pending.isEmpty
            let candidate = "/" + (resolved + [segment]).joined(separator: "/")
            if !isLeaf || followLeafSymlink {
                let st = posixStat(candidate, followSymlinks: false)
                if st.status == 0 {
                    if (st.info.st_mode & S_IFMT) == S_IFLNK {
                        remainingHops -= 1
                        guard remainingHops >= 0 else {
                            throw WorkspaceFileProviderError.invalidPath("符号链接层级过深或存在循环。")
                        }
                        guard let linkTarget = readLinkTarget(at: candidate) else {
                            throw WorkspaceFileProviderError.ioFailure("无法解析符号链接：\(candidate)")
                        }
                        if linkTarget.hasPrefix("/") {
                            resolved.removeAll(keepingCapacity: true)
                        }
                        let targetSegments = linkTarget
                            .split(separator: "/", omittingEmptySubsequences: true)
                            .map(String.init)
                        for part in targetSegments.reversed() {
                            pending.append(part)
                        }
                        continue
                    }
                } else if st.errNo != ENOENT && st.errNo != ENOTDIR {
                    throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(st.errNo)))
                }
            }
            resolved.append(segment)
        }

        return resolved.isEmpty ? "/" : "/" + resolved.joined(separator: "/")
    }

    private static func readLinkTarget(at path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = Darwin.readlink(path, &buf, Int(PATH_MAX))
        guard len > 0 else { return nil }
        buf[len] = 0
        return String(decoding: buf.prefix(len).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
