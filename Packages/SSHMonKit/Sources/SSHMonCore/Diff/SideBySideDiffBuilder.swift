import Foundation

/// A single aligned row for virtualized side-by-side (split) diff rendering.
public struct SideBySideDiffRow: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let hunkID: String
    public let left: DiffLine?
    public let right: DiffLine?
    public let isMeta: Bool

    public init(
        id: String,
        hunkID: String,
        left: DiffLine?,
        right: DiffLine?,
        isMeta: Bool = false
    ) {
        self.id = id
        self.hunkID = hunkID
        self.left = left
        self.right = right
        self.isMeta = isMeta
    }
}

/// Deterministically pairs consecutive deletion + addition blocks into aligned split rows.
public enum SideBySideDiffBuilder {
    public static func buildRows(
        for file: DiffFileDocument,
        includeHunkHeaders: Bool = true
    ) -> [SideBySideDiffRow] {
        var rows: [SideBySideDiffRow] = []
        let estimate = file.hunks.reduce(0) { $0 + $1.lines.count + (includeHunkHeaders ? 1 : 0) }
        rows.reserveCapacity(estimate)
        for hunk in file.hunks {
            rows.append(contentsOf: buildRows(for: hunk, includeHeader: includeHunkHeaders))
        }
        return rows
    }

    public static func buildRows(
        for hunk: DiffHunk,
        includeHeader: Bool = false
    ) -> [SideBySideDiffRow] {
        var rows: [SideBySideDiffRow] = []
        rows.reserveCapacity(hunk.lines.count + (includeHeader ? 1 : 0))
        var rowIndex = 0

        if includeHeader {
            let headerLine = DiffLine(
                id: "\(hunk.id):hdr",
                kind: .meta,
                oldLineNumber: nil,
                newLineNumber: nil,
                text: hunk.header
            )
            rows.append(SideBySideDiffRow(
                id: "\(hunk.id):sbs:\(rowIndex)",
                hunkID: hunk.id,
                left: headerLine,
                right: nil,
                isMeta: true
            ))
            rowIndex += 1
        }

        let lines = hunk.lines
        var i = 0
        while i < lines.count {
            let line = lines[i]
            switch line.kind {
            case .context:
                rows.append(SideBySideDiffRow(
                    id: "\(hunk.id):sbs:\(rowIndex)",
                    hunkID: hunk.id,
                    left: line,
                    right: line,
                    isMeta: false
                ))
                rowIndex += 1
                i += 1
            case .meta:
                rows.append(SideBySideDiffRow(
                    id: "\(hunk.id):sbs:\(rowIndex)",
                    hunkID: hunk.id,
                    left: line,
                    right: nil,
                    isMeta: true
                ))
                rowIndex += 1
                i += 1
            case .deletion:
                let delStart = i
                while i < lines.count && lines[i].kind == .deletion { i += 1 }
                let addStart = i
                while i < lines.count && lines[i].kind == .addition { i += 1 }
                let delCount = addStart - delStart
                let addCount = i - addStart
                let pairCount = max(delCount, addCount)
                for offset in 0..<pairCount {
                    let leftLine = offset < delCount ? lines[delStart + offset] : nil
                    let rightLine = offset < addCount ? lines[addStart + offset] : nil
                    rows.append(SideBySideDiffRow(
                        id: "\(hunk.id):sbs:\(rowIndex)",
                        hunkID: hunk.id,
                        left: leftLine,
                        right: rightLine,
                        isMeta: false
                    ))
                    rowIndex += 1
                }
            case .addition:
                rows.append(SideBySideDiffRow(
                    id: "\(hunk.id):sbs:\(rowIndex)",
                    hunkID: hunk.id,
                    left: nil,
                    right: line,
                    isMeta: false
                ))
                rowIndex += 1
                i += 1
            }
        }
        return rows
    }
}
