import Foundation

/// Single-pass `O(N)` unified `git diff` parser over UTF-8 bytes.
/// Supports C-escaped filenames (spaces/CJK), renames/copies, mode/type changes,
/// binary diffs, CRLF stripping, `\ No newline at end of file`, and fast-skip
/// collapse mode for large diffs.
public enum UnifiedDiffParser {
    private typealias Codec = UnifiedDiffHeaderCodec

    public static func parse(
        _ input: String,
        policy: LargeDiffCollapsePolicy = .default,
        parseCollapsedLines: Bool = true
    ) -> DiffDocument {
        guard !input.isEmpty else { return .empty }
        var copy = input
        return copy.withUTF8 { buffer in
            parseBuffer(buffer, policy: policy, parseCollapsedLines: parseCollapsedLines)
        }
    }

    public static func parse(
        utf8 data: Data,
        policy: LargeDiffCollapsePolicy = .default,
        parseCollapsedLines: Bool = true
    ) -> DiffDocument {
        guard !data.isEmpty else { return .empty }
        return data.withUnsafeBytes { raw in
            parseBuffer(raw.bindMemory(to: UInt8.self), policy: policy, parseCollapsedLines: parseCollapsedLines)
        }
    }

    /// Unquotes a git C-escaped filename (`"a/dir/\344\270\255\346\226\207.txt"`).
    public static func unescapeGitPath(_ raw: String) -> String {
        var copy = raw
        return copy.withUTF8 { Codec.unescapeGitPathBytes($0[0..<$0.count]) }
    }

    private static func parseBuffer(
        _ bytes: UnsafeBufferPointer<UInt8>,
        policy: LargeDiffCollapsePolicy,
        parseCollapsedLines: Bool
    ) -> DiffDocument {
        var files: [DiffFileDocument] = []
        var builder: FileBuilder?
        var idx = 0
        let total = bytes.count

        while idx < total {
            let lineStart = idx
            while idx < total && bytes[idx] != 0x0A { idx += 1 }
            var lineEnd = idx
            if idx < total && bytes[idx] == 0x0A { idx += 1 }
            let rawLineBytes = idx - lineStart
            if lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            let slice = bytes[lineStart..<lineEnd]

            if Codec.hasPrefix(slice, Codec.gitHeaderPrefix) {
                if let finished = builder?.build(fileIndex: files.count, policy: policy) {
                    files.append(finished)
                }
                let (oldP, newP) = Codec.parseGitHeaderPaths(slice.dropFirst(Codec.gitHeaderPrefix.count))
                builder = FileBuilder(fileIndex: files.count, policy: policy, parseCollapsedLines: parseCollapsedLines, oldPath: oldP, newPath: newP, rawByteCount: rawLineBytes)
                continue
            }

            if builder == nil && Codec.hasPrefix(slice, Codec.minusPathPrefix) {
                builder = FileBuilder(fileIndex: files.count, policy: policy, parseCollapsedLines: parseCollapsedLines, oldPath: nil, newPath: nil, rawByteCount: 0)
            }
            builder?.consume(line: slice, rawByteCount: rawLineBytes)
        }

        if let finished = builder?.build(fileIndex: files.count, policy: policy) {
            files.append(finished)
        }
        return DiffDocument(files: files)
    }

    private struct HunkBuilder {
        let id: String
        let header: String
        let sectionHeader: String
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int
        var oldCursor: Int
        var newCursor: Int
        var oldRemaining: Int
        var newRemaining: Int
        var lines: [DiffLine] = []

        mutating func append(kind: DiffLineKind, old: Int?, new: Int?, text: String) {
            lines.append(DiffLine(
                id: "\(id):\(lines.count)",
                kind: kind,
                oldLineNumber: old,
                newLineNumber: new,
                text: text
            ))
        }

        func build() -> DiffHunk {
            DiffHunk(
                id: id, header: header, sectionHeader: sectionHeader,
                oldStart: oldStart, oldCount: oldCount,
                newStart: newStart, newCount: newCount, lines: lines
            )
        }
    }

    private struct FileBuilder {
        let fileIndex: Int
        let policy: LargeDiffCollapsePolicy
        let parseCollapsedLines: Bool

        var oldPath: String?
        var newPath: String?
        var status: DiffFileStatus = .modified
        var oldModeType: String?
        var newModeType: String?
        var additions = 0
        var deletions = 0
        var hunkLineCount = 0
        var rawByteCount: Int
        var isBinary = false
        var inBinaryPatch = false
        var inHunk = false
        var skippingLines = false
        var hunkIndex = 0
        var hunks: [DiffHunk] = []
        var activeHunk: HunkBuilder?

        mutating func consume(line: Slice<UnsafeBufferPointer<UInt8>>, rawByteCount lineBytes: Int) {
            rawByteCount += lineBytes
            if inBinaryPatch { return }

            if Codec.hasPrefix(line, Codec.hunkPrefix), let parsed = Codec.parseHunkHeader(line) {
                flushActiveHunk()
                inHunk = true
                checkFastSkip()
                if !skippingLines {
                    activeHunk = HunkBuilder(
                        id: "f\(fileIndex):h\(hunkIndex)",
                        header: String(decoding: line, as: UTF8.self),
                        sectionHeader: parsed.4,
                        oldStart: parsed.0, oldCount: parsed.1,
                        newStart: parsed.2, newCount: parsed.3,
                        oldCursor: parsed.0, newCursor: parsed.2,
                        oldRemaining: parsed.1, newRemaining: parsed.3
                    )
                }
                hunkIndex += 1
                return
            }

            if !inHunk {
                consumeHeader(line: line)
                return
            }

            guard let first = line.first else {
                if activeHunk.map({ $0.oldRemaining > 0 || $0.newRemaining > 0 }) == true || skippingLines {
                    appendContext(text: "")
                }
                return
            }

            switch first {
            case 0x20: // ' '
                appendContext(text: skippingLines ? "" : String(decoding: line.dropFirst(), as: UTF8.self))
            case 0x2B: // '+'
                additions += 1
                hunkLineCount += 1
                checkFastSkip()
                if !skippingLines, var hunk = activeHunk {
                    hunk.append(kind: .addition, old: nil, new: hunk.newCursor, text: String(decoding: line.dropFirst(), as: UTF8.self))
                    if hunk.newCursor < Int.max { hunk.newCursor += 1 }
                    hunk.newRemaining = max(0, hunk.newRemaining - 1)
                    activeHunk = hunk
                }
            case 0x2D: // '-'
                deletions += 1
                hunkLineCount += 1
                checkFastSkip()
                if !skippingLines, var hunk = activeHunk {
                    hunk.append(kind: .deletion, old: hunk.oldCursor, new: nil, text: String(decoding: line.dropFirst(), as: UTF8.self))
                    if hunk.oldCursor < Int.max { hunk.oldCursor += 1 }
                    hunk.oldRemaining = max(0, hunk.oldRemaining - 1)
                    activeHunk = hunk
                }
            case 0x5C where Codec.hasPrefix(line, Codec.noNewlinePrefix):
                if !skippingLines, var hunk = activeHunk, let last = hunk.lines.popLast() {
                    hunk.lines.append(DiffLine(
                        id: last.id, kind: last.kind,
                        oldLineNumber: last.oldLineNumber, newLineNumber: last.newLineNumber,
                        text: last.text, hasNoTrailingNewline: true
                    ))
                    activeHunk = hunk
                }
            default:
                if !skippingLines, var hunk = activeHunk {
                    hunk.append(kind: .meta, old: nil, new: nil, text: String(decoding: line, as: UTF8.self))
                    activeHunk = hunk
                }
            }
        }

        private mutating func appendContext(text: String) {
            hunkLineCount += 1
            checkFastSkip()
            guard !skippingLines, var hunk = activeHunk else { return }
            hunk.append(kind: .context, old: hunk.oldCursor, new: hunk.newCursor, text: text)
            if hunk.oldCursor < Int.max { hunk.oldCursor += 1 }
            if hunk.newCursor < Int.max { hunk.newCursor += 1 }
            hunk.oldRemaining = max(0, hunk.oldRemaining - 1)
            hunk.newRemaining = max(0, hunk.newRemaining - 1)
            activeHunk = hunk
        }

        private mutating func consumeHeader(line: Slice<UnsafeBufferPointer<UInt8>>) {
            if Codec.hasPrefix(line, Codec.newFileModePrefix) {
                status = .added
            } else if Codec.hasPrefix(line, Codec.deletedFileModePrefix) {
                status = .deleted
            } else if Codec.hasPrefix(line, Codec.oldModePrefix) {
                oldModeType = String(decoding: line.dropFirst(Codec.oldModePrefix.count).prefix(3), as: UTF8.self)
                updateTypeChangedIfNeeded()
            } else if Codec.hasPrefix(line, Codec.newModePrefix) {
                newModeType = String(decoding: line.dropFirst(Codec.newModePrefix.count).prefix(3), as: UTF8.self)
                updateTypeChangedIfNeeded()
            } else if Codec.hasPrefix(line, Codec.renameFromPrefix) {
                status = .renamed
                oldPath = Codec.unescapeGitPathBytes(line.dropFirst(Codec.renameFromPrefix.count))
            } else if Codec.hasPrefix(line, Codec.renameToPrefix) {
                status = .renamed
                newPath = Codec.unescapeGitPathBytes(line.dropFirst(Codec.renameToPrefix.count))
            } else if Codec.hasPrefix(line, Codec.copyFromPrefix) {
                status = .copied
                oldPath = Codec.unescapeGitPathBytes(line.dropFirst(Codec.copyFromPrefix.count))
            } else if Codec.hasPrefix(line, Codec.copyToPrefix) {
                status = .copied
                newPath = Codec.unescapeGitPathBytes(line.dropFirst(Codec.copyToPrefix.count))
            } else if Codec.hasPrefix(line, Codec.binaryFilesPrefix) && Codec.hasSuffix(line, Codec.binaryFilesSuffix) {
                isBinary = true
                checkFastSkip()
            } else if line.elementsEqual(Codec.gitBinaryPatch) {
                isBinary = true
                inBinaryPatch = true
                checkFastSkip()
            } else if Codec.hasPrefix(line, Codec.minusPathPrefix) {
                let p = Codec.parsePatchHeaderPath(line.dropFirst(Codec.minusPathPrefix.count), prefix: "a/")
                if p == "/dev/null" { status = .added } else { oldPath = p }
            } else if Codec.hasPrefix(line, Codec.plusPathPrefix) {
                let p = Codec.parsePatchHeaderPath(line.dropFirst(Codec.plusPathPrefix.count), prefix: "b/")
                if p == "/dev/null" { status = .deleted } else { newPath = p }
            }
        }

        private mutating func updateTypeChangedIfNeeded() {
            if let oldModeType, let newModeType, oldModeType != newModeType, status == .modified {
                status = .typeChanged
            }
        }

        private mutating func checkFastSkip() {
            guard !parseCollapsedLines, !skippingLines else { return }
            if policy.shouldCollapse(lineCount: hunkLineCount, rawByteCount: rawByteCount, isBinary: isBinary) {
                skippingLines = true
                activeHunk = nil
                hunks.removeAll(keepingCapacity: false)
            }
        }

        private mutating func flushActiveHunk() {
            if let hunk = activeHunk {
                hunks.append(hunk.build())
                activeHunk = nil
            }
        }

        mutating func build(fileIndex: Int, policy: LargeDiffCollapsePolicy) -> DiffFileDocument {
            flushActiveHunk()
            let displayPath: String
            let resolvedOldPath: String?
            switch status {
            case .deleted:
                displayPath = oldPath ?? newPath ?? ""
                resolvedOldPath = nil
            case .renamed, .copied:
                displayPath = newPath ?? oldPath ?? ""
                resolvedOldPath = (oldPath != displayPath) ? oldPath : nil
            default:
                displayPath = newPath ?? oldPath ?? ""
                resolvedOldPath = (oldPath != nil && oldPath != displayPath) ? oldPath : nil
            }
            let collapsed = policy.shouldCollapse(lineCount: hunkLineCount, rawByteCount: rawByteCount, isBinary: isBinary)
            let omitted = skippingLines && !isBinary
            let finalHunks = (omitted || (isBinary && !parseCollapsedLines)) ? [] : hunks
            return DiffFileDocument(
                id: "\(fileIndex):\(displayPath)", path: displayPath, oldPath: resolvedOldPath,
                status: status, additions: additions, deletions: deletions,
                isBinary: isBinary, isCollapsedByDefault: collapsed, linesOmittedDueToCollapse: omitted,
                rawByteCount: rawByteCount, hunks: finalHunks, language: DiffLanguage.detect(path: displayPath)
            )
        }
    }
}
