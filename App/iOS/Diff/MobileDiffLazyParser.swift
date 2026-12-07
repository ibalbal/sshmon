import Foundation
import SSHMonCore

/// Selects the requested raw file before fully parsing it, preserving the original parser identities.
enum MobileDiffLazyParser {
    static func expand(fileID: String, in patch: String) -> DiffFileDocument? {
        let expectedIndex = Int(fileID.prefix { $0 != ":" }) ?? 0
        // Splitting is performed off the main actor and bounded by maxPatchBytes.
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        var fileIndex = -1
        var selected: [Substring] = []
        for line in lines {
            if line.hasPrefix("diff --git ") { fileIndex += 1 }
            if fileIndex == -1, line.hasPrefix("--- ") { fileIndex = 0 }
            if fileIndex == expectedIndex { selected.append(line) }
            if fileIndex > expectedIndex { break }
        }
        guard let parsed = UnifiedDiffParser.parse(selected.joined(separator: "\n")).files.first else { return nil }
        let hunks = parsed.hunks.enumerated().map { hunkIndex, hunk in
            let hunkID = "f\(expectedIndex):h\(hunkIndex)"
            return DiffHunk(
                id: hunkID, header: hunk.header, sectionHeader: hunk.sectionHeader,
                oldStart: hunk.oldStart, oldCount: hunk.oldCount,
                newStart: hunk.newStart, newCount: hunk.newCount,
                lines: hunk.lines.enumerated().map { index, line in
                    DiffLine(id: "\(hunkID):\(index)", kind: line.kind, oldLineNumber: line.oldLineNumber,
                             newLineNumber: line.newLineNumber, text: line.text, hasNoTrailingNewline: line.hasNoTrailingNewline)
                }
            )
        }
        return DiffFileDocument(
            id: fileID, path: parsed.path, oldPath: parsed.oldPath, status: parsed.status,
            additions: parsed.additions, deletions: parsed.deletions, isBinary: parsed.isBinary,
            isCollapsedByDefault: parsed.isCollapsedByDefault, linesOmittedDueToCollapse: false,
            rawByteCount: parsed.rawByteCount, hunks: hunks, language: parsed.language
        )
    }
}
