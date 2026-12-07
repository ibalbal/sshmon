import Foundation

/// Low-level UTF-8 byte-slice helpers for parsing `git diff` file and hunk headers.
enum UnifiedDiffHeaderCodec {
    static let gitHeaderPrefix = Array("diff --git ".utf8)
    static let renameFromPrefix = Array("rename from ".utf8)
    static let renameToPrefix = Array("rename to ".utf8)
    static let copyFromPrefix = Array("copy from ".utf8)
    static let copyToPrefix = Array("copy to ".utf8)
    static let newFileModePrefix = Array("new file mode ".utf8)
    static let deletedFileModePrefix = Array("deleted file mode ".utf8)
    static let oldModePrefix = Array("old mode ".utf8)
    static let newModePrefix = Array("new mode ".utf8)
    static let binaryFilesPrefix = Array("Binary files ".utf8)
    static let binaryFilesSuffix = Array(" differ".utf8)
    static let gitBinaryPatch = Array("GIT binary patch".utf8)
    static let minusPathPrefix = Array("--- ".utf8)
    static let plusPathPrefix = Array("+++ ".utf8)
    static let hunkPrefix = Array("@@ ".utf8)
    static let noNewlinePrefix = Array("\\ No newline".utf8)

    static func unescapeGitPathBytes(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> String {
        guard slice.count >= 2, slice.first == 0x22, slice.last == 0x22 else {
            return String(decoding: slice, as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(slice.count)
        var i = slice.index(after: slice.startIndex)
        let end = slice.index(before: slice.endIndex)
        while i < end {
            let b = slice[i]
            if b == 0x5C, slice.index(after: i) < end {
                i = slice.index(after: i)
                let esc = slice[i]
                switch esc {
                case 0x61: out.append(0x07); i = slice.index(after: i)
                case 0x62: out.append(0x08); i = slice.index(after: i)
                case 0x66: out.append(0x0C); i = slice.index(after: i)
                case 0x6E: out.append(0x0A); i = slice.index(after: i)
                case 0x72: out.append(0x0D); i = slice.index(after: i)
                case 0x74: out.append(0x09); i = slice.index(after: i)
                case 0x76: out.append(0x0B); i = slice.index(after: i)
                case 0x5C: out.append(0x5C); i = slice.index(after: i)
                case 0x22: out.append(0x22); i = slice.index(after: i)
                case 0x30...0x37:
                    var val = Int(esc - 0x30)
                    i = slice.index(after: i)
                    for _ in 0..<2 where i < end {
                        let d = slice[i]
                        guard (0x30...0x37).contains(d) else { break }
                        val = (val << 3) | Int(d - 0x30)
                        i = slice.index(after: i)
                    }
                    out.append(UInt8(truncatingIfNeeded: val))
                default:
                    out.append(esc)
                    i = slice.index(after: i)
                }
            } else {
                out.append(b)
                i = slice.index(after: i)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func parseGitHeaderPaths(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> (String?, String?) {
        guard !slice.isEmpty else { return (nil, nil) }
        if slice.first == 0x22 {
            guard let firstEnd = findClosingQuote(in: slice, from: slice.startIndex) else {
                return (nil, stripABPrefix(String(decoding: slice, as: UTF8.self), expectedPrefix: "b/"))
            }
            let first = unescapeGitPathBytes(slice[slice.startIndex...firstEnd])
            var secondStart = slice.index(after: firstEnd)
            while secondStart < slice.endIndex && slice[secondStart] == 0x20 {
                secondStart = slice.index(after: secondStart)
            }
            let second = unescapeGitPathBytes(slice[secondStart..<slice.endIndex])
            return (stripABPrefix(first, expectedPrefix: "a/"), stripABPrefix(second, expectedPrefix: "b/"))
        }

        // Fast symmetric check for unquoted `a/<same path> b/<same path>` (handles spaces accurately).
        let count = slice.count
        if count >= 5, (count - 1) % 2 == 0 {
            let mid = slice.index(slice.startIndex, offsetBy: (count - 1) / 2)
            if slice[mid] == 0x20 {
                let left = slice[slice.startIndex..<mid]
                let right = slice[slice.index(after: mid)..<slice.endIndex]
                if left.count >= 2, right.count >= 2,
                   left[left.startIndex] == 0x61, left[left.index(after: left.startIndex)] == 0x2F,
                   right[right.startIndex] == 0x62, right[right.index(after: right.startIndex)] == 0x2F,
                   left.dropFirst(2).elementsEqual(right.dropFirst(2)) {
                    let path = String(decoding: left.dropFirst(2), as: UTF8.self)
                    return (path, path)
                }
            }
        }

        var cursor = slice.startIndex
        while cursor < slice.endIndex {
            if slice[cursor] == 0x20 {
                let next = slice.index(after: cursor)
                if next < slice.endIndex {
                    let tail = slice[next..<slice.endIndex]
                    if tail.first == 0x22 || hasPrefix(tail, [0x62, 0x2F]) {
                        let first = unescapeGitPathBytes(slice[slice.startIndex..<cursor])
                        let second = unescapeGitPathBytes(tail)
                        return (stripABPrefix(first, expectedPrefix: "a/"), stripABPrefix(second, expectedPrefix: "b/"))
                    }
                }
            }
            cursor = slice.index(after: cursor)
        }
        return (nil, stripABPrefix(String(decoding: slice, as: UTF8.self), expectedPrefix: "b/"))
    }

    static func parsePatchHeaderPath(_ slice: Slice<UnsafeBufferPointer<UInt8>>, prefix: String) -> String {
        let trimmed: Slice<UnsafeBufferPointer<UInt8>>
        if slice.first == 0x22, let closeQuote = findClosingQuote(in: slice, from: slice.startIndex) {
            trimmed = slice[slice.startIndex...closeQuote]
        } else if slice.first != 0x22, let tabIdx = slice.firstIndex(of: 0x09) {
            trimmed = slice[slice.startIndex..<tabIdx]
        } else {
            trimmed = slice
        }
        let decoded = unescapeGitPathBytes(trimmed)
        return decoded == "/dev/null" ? "/dev/null" : stripABPrefix(decoded, expectedPrefix: prefix)
    }

    static func parseHunkHeader(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> (Int, Int, Int, Int, String)? {
        let afterOpen = slice.dropFirst(hunkPrefix.count)
        guard let closeIdx = findDoubleAt(in: afterOpen) else { return nil }
        let rangePart = String(decoding: afterOpen[afterOpen.startIndex..<closeIdx], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        let parts = rangePart.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2,
              let (oldStart, oldCount) = parseLineRange(parts[0], sign: "-"),
              let (newStart, newCount) = parseLineRange(parts[1], sign: "+") else {
            return nil
        }
        let afterClose = afterOpen.index(closeIdx, offsetBy: 2)
        let section = afterClose < afterOpen.endIndex
            ? String(decoding: afterOpen[afterClose..<afterOpen.endIndex], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            : ""
        return (oldStart, oldCount, newStart, newCount, section)
    }

    static func hasPrefix(_ slice: Slice<UnsafeBufferPointer<UInt8>>, _ prefix: [UInt8]) -> Bool {
        guard slice.count >= prefix.count else { return false }
        var i = slice.startIndex
        for expected in prefix {
            if slice[i] != expected { return false }
            i += 1
        }
        return true
    }

    static func hasSuffix(_ slice: Slice<UnsafeBufferPointer<UInt8>>, _ suffix: [UInt8]) -> Bool {
        guard slice.count >= suffix.count else { return false }
        var i = slice.endIndex - suffix.count
        for expected in suffix {
            if slice[i] != expected { return false }
            i += 1
        }
        return true
    }

    private static func stripABPrefix(_ path: String, expectedPrefix: String) -> String {
        path.hasPrefix(expectedPrefix) ? String(path.dropFirst(expectedPrefix.count)) : path
    }

    private static func findClosingQuote(in slice: Slice<UnsafeBufferPointer<UInt8>>, from start: Int) -> Int? {
        var i = slice.index(after: start)
        while i < slice.endIndex {
            let b = slice[i]
            if b == 0x5C {
                i = slice.index(after: i)
                if i < slice.endIndex { i = slice.index(after: i) }
                continue
            }
            if b == 0x22 { return i }
            i = slice.index(after: i)
        }
        return nil
    }

    private static func findDoubleAt(in slice: Slice<UnsafeBufferPointer<UInt8>>) -> Int? {
        var i = slice.startIndex
        let limit = slice.endIndex - 1
        while i < limit {
            if slice[i] == 0x40 && slice[i + 1] == 0x40 { return i }
            i += 1
        }
        return nil
    }

    private static func parseLineRange(_ token: Substring, sign: Character) -> (Int, Int)? {
        guard token.first == sign else { return nil }
        let body = token.dropFirst()
        if let comma = body.firstIndex(of: ",") {
            guard let start = Int(body[..<comma]),
                  let count = Int(body[body.index(after: comma)...]),
                  start >= 0, count >= 0,
                  !start.addingReportingOverflow(count).overflow else { return nil }
            return (start, count)
        }
        guard let start = Int(body), start >= 0, start < Int.max else { return nil }
        return (start, 1)
    }
}
