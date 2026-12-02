import Foundation

/// High-speed subsequence & word-boundary fuzzy matcher for Command Palette (`⇧⌘P`/`⌘O`) and Snippets search.
public enum TerminalFuzzyMatcher {
    public struct MatchResult: Equatable, Sendable {
        public let score: Int
        /// Character offsets (0-based indices into `String.characters` / `Array(candidate)`) matched by the query.
        public let matchedIndices: [Int]

        public init(score: Int, matchedIndices: [Int]) {
            self.score = score
            self.matchedIndices = matchedIndices
        }
    }

    /// Scores `query` against `candidate`. Returns `nil` if `query` does not match all non-space tokens/characters.
    /// Multi-word whitespace-separated tokens are matched conjunctively (AND) so queries like `"prod sftp"` or
    /// `"split worker"` rank exact multi-facet hits cleanly.
    public static func match(query: String, in candidate: String) -> MatchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return MatchResult(score: 0, matchedIndices: [])
        }
        guard !candidate.isEmpty else { return nil }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count > 1 {
            var totalScore = 0
            var unionIndices = Set<Int>()
            for token in tokens {
                guard let sub = matchSingleToken(token, in: candidate) else { return nil }
                totalScore += sub.score
                unionIndices.formUnion(sub.matchedIndices)
            }
            return MatchResult(score: totalScore, matchedIndices: unionIndices.sorted())
        }
        return matchSingleToken(trimmed, in: candidate)
    }

    private static func matchSingleToken(_ token: String, in candidate: String) -> MatchResult? {
        let candChars = Array(candidate)
        let candLower = candChars.map { String($0).lowercased() }
        let queryChars = Array(token)
        let queryLower = queryChars.map { String($0).lowercased() }

        guard queryLower.count <= candLower.count else { return nil }

        // Fast exact substring check for contiguous high-confidence matches (great for CJK, hostnames, paths)
        if let contiguous = findBestContiguousRange(queryLower: queryLower, candChars: candChars, candLower: candLower) {
            return contiguous
        }

        // Greedy word-boundary-aware subsequence match
        var qIdx = 0
        var matched: [Int] = []
        matched.reserveCapacity(queryLower.count)
        var score = 0
        var consecutiveCount = 0

        for cIdx in 0..<candLower.count where qIdx < queryLower.count {
            if candLower[cIdx] == queryLower[qIdx] {
                matched.append(cIdx)
                if cIdx == 0 {
                    score += 28
                } else if isWordBoundary(at: cIdx, in: candChars) {
                    score += 22
                }
                if let prev = matched.dropLast().last, prev + 1 == cIdx {
                    consecutiveCount += 1
                    score += 14 + min(18, consecutiveCount * 4)
                } else {
                    consecutiveCount = 0
                    let gap = matched.dropLast().last.map { cIdx - $0 - 1 } ?? cIdx
                    score -= min(12, gap)
                }
                if String(candChars[cIdx]) == String(queryChars[qIdx]) {
                    score += 2
                }
                qIdx += 1
            }
        }

        guard qIdx == queryLower.count else { return nil }
        let compactnessBonus = max(0, 24 - (candLower.count - queryLower.count))
        return MatchResult(score: max(1, score + compactnessBonus), matchedIndices: matched)
    }

    private static func findBestContiguousRange(
        queryLower: [String],
        candChars: [Character],
        candLower: [String]
    ) -> MatchResult? {
        let qCount = queryLower.count
        let maxStart = candLower.count - qCount
        guard maxStart >= 0 else { return nil }

        var bestResult: MatchResult?
        for start in 0...maxStart {
            var allEqual = true
            for offset in 0..<qCount where candLower[start + offset] != queryLower[offset] {
                allEqual = false
                break
            }
            guard allEqual else { continue }
            var score = 80 + qCount * 16
            if start == 0 {
                score += 45
            } else if isWordBoundary(at: start, in: candChars) {
                score += 30
            }
            score += max(0, 24 - (candLower.count - qCount))
            let indices = Array(start..<(start + qCount))
            if bestResult == nil || score > bestResult!.score {
                bestResult = MatchResult(score: score, matchedIndices: indices)
            }
        }
        return bestResult
    }

    private static func isWordBoundary(at index: Int, in chars: [Character]) -> Bool {
        guard index > 0, index < chars.count else { return index == 0 }
        let prev = chars[index - 1]
        let curr = chars[index]
        let delimiters: Set<Character> = [" ", "-", "_", "/", ".", ":", "@", "·", "(", ")", "[", "]"]
        if delimiters.contains(prev) { return true }
        if prev.isLowercase && curr.isUppercase { return true }
        if prev.isLetter != curr.isLetter && curr.isLetter { return true }
        return false
    }
}
