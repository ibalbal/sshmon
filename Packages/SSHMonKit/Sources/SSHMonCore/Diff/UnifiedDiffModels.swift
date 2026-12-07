import Foundation

/// Git change status for a single file inside a unified diff document.
public enum DiffFileStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case added
    case modified
    case deleted
    case renamed
    case copied
    case typeChanged
    case untracked

    public var shortCode: String {
        switch self {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .typeChanged: return "T"
        case .untracked: return "?"
        }
    }
}

/// Semantic kind of a line inside a parsed diff hunk.
public enum DiffLineKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case context
    case addition
    case deletion
    case meta
}

/// Lightweight source language classification used by `DiffSyntaxTokenizer`.
public enum DiffLanguage: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case plain
    case swift
    case go
    case typescript
    case javascript
    case python
    case rust
    case shell
    case json
    case yaml
    case markdown
    case c
    case cpp

    public static func detect(path: String) -> DiffLanguage {
        let filename = (path as NSString).lastPathComponent.lowercased()
        switch filename {
        case "makefile", "dockerfile", "podfile", "gemfile", ".bashrc", ".zshrc", ".profile", ".bash_profile", ".zprofile":
            return .shell
        case "package.resolved":
            return .json
        default:
            break
        }
        let ext = (filename as NSString).pathExtension
        switch ext {
        case "swift": return .swift
        case "go": return .go
        case "ts", "tsx", "mts", "cts": return .typescript
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "py", "pyi", "pyw": return .python
        case "rs": return .rust
        case "sh", "bash", "zsh", "fish", "ksh": return .shell
        case "json", "jsonc", "xcstrings", "geojson": return .json
        case "yaml", "yml": return .yaml
        case "md", "markdown", "mdown": return .markdown
        case "c", "h": return .c
        case "cc", "cpp", "cxx", "hpp", "hh", "hxx", "mm": return .cpp
        default: return .plain
        }
    }
}

/// A single line inside a `DiffHunk` with stable identity for virtualized rendering.
public struct DiffLine: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String
    public let hasNoTrailingNewline: Bool

    public init(
        id: String,
        kind: DiffLineKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        text: String,
        hasNoTrailingNewline: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
        self.hasNoTrailingNewline = hasNoTrailingNewline
    }
}

/// A contiguous `@@ -oldStart,oldCount +newStart,newCount @@` diff hunk.
public struct DiffHunk: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let header: String
    public let sectionHeader: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]

    public init(
        id: String,
        header: String,
        sectionHeader: String = "",
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        lines: [DiffLine]
    ) {
        self.id = id
        self.header = header
        self.sectionHeader = sectionHeader
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

/// Parsed representation of one file's changes inside a unified diff.
public struct DiffFileDocument: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let oldPath: String?
    public let status: DiffFileStatus
    public let additions: Int
    public let deletions: Int
    public let isBinary: Bool
    public let isCollapsedByDefault: Bool
    public let linesOmittedDueToCollapse: Bool
    public let rawByteCount: Int
    public let hunks: [DiffHunk]
    public let language: DiffLanguage

    public var totalChangedLines: Int { additions + deletions }

    public init(
        id: String,
        path: String,
        oldPath: String? = nil,
        status: DiffFileStatus,
        additions: Int,
        deletions: Int,
        isBinary: Bool = false,
        isCollapsedByDefault: Bool = false,
        linesOmittedDueToCollapse: Bool = false,
        rawByteCount: Int,
        hunks: [DiffHunk],
        language: DiffLanguage? = nil
    ) {
        self.id = id
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.isBinary = isBinary
        self.isCollapsedByDefault = isCollapsedByDefault
        self.linesOmittedDueToCollapse = linesOmittedDueToCollapse
        self.rawByteCount = rawByteCount
        self.hunks = hunks
        self.language = language ?? DiffLanguage.detect(path: path)
    }
}

/// Root container returned by `UnifiedDiffParser`.
public struct DiffDocument: Codable, Equatable, Sendable {
    public let files: [DiffFileDocument]
    public let totalAdditions: Int
    public let totalDeletions: Int
    public let totalRawByteCount: Int

    public var isEmpty: Bool { files.isEmpty }

    public static let empty = DiffDocument(files: [])

    public init(files: [DiffFileDocument]) {
        self.files = files
        var adds = 0
        var dels = 0
        var bytes = 0
        for file in files {
            adds += file.additions
            dels += file.deletions
            bytes += file.rawByteCount
        }
        self.totalAdditions = adds
        self.totalDeletions = dels
        self.totalRawByteCount = bytes
    }
}

/// Visual layout mode for native diff viewers.
public enum DiffRenderMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case unified
    case sideBySide = "side_by_side"
}

/// Policy controlling automatic collapse of large or binary files in diff documents.
public struct LargeDiffCollapsePolicy: Codable, Equatable, Hashable, Sendable {
    public static let defaultMaxLinesBeforeCollapse = 800
    public static let defaultMaxBytesBeforeCollapse = 131_072

    public let maxLinesBeforeCollapse: Int
    public let maxBytesBeforeCollapse: Int
    public let collapseBinaryFiles: Bool

    public static let `default` = LargeDiffCollapsePolicy()

    public init(
        maxLinesBeforeCollapse: Int = LargeDiffCollapsePolicy.defaultMaxLinesBeforeCollapse,
        maxBytesBeforeCollapse: Int = LargeDiffCollapsePolicy.defaultMaxBytesBeforeCollapse,
        collapseBinaryFiles: Bool = true
    ) {
        self.maxLinesBeforeCollapse = max(0, maxLinesBeforeCollapse)
        self.maxBytesBeforeCollapse = max(0, maxBytesBeforeCollapse)
        self.collapseBinaryFiles = collapseBinaryFiles
    }

    public func shouldCollapse(lineCount: Int, rawByteCount: Int, isBinary: Bool) -> Bool {
        if isBinary && collapseBinaryFiles {
            return true
        }
        return lineCount > maxLinesBeforeCollapse || rawByteCount > maxBytesBeforeCollapse
    }
}
