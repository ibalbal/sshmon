import Foundation
import XCTest
@testable import SSHMonCore

final class UnifiedDiffAndSyntaxTests: XCTestCase {
    func testParsesRenamesEscapedCJKBinaryCRLFAndNoNewline() throws {
        let diff = [
            #"diff --git "a/docs/\344\270\255\346\226\207 old.md" "b/docs/\344\270\255\346\226\207 new.md""#,
            "similarity index 90%",
            #"rename from "docs/\344\270\255\346\226\207 old.md""#,
            #"rename to "docs/\344\270\255\346\226\207 new.md""#,
            #"--- "a/docs/\344\270\255\346\226\207 old.md""#,
            #"+++ "b/docs/\344\270\255\346\226\207 new.md""#,
            "@@ -1,3 +1,3 @@ # Title",
            " # Title",
            "-old line",
            "+new line",
            " tail without newline",
            "\\ No newline at end of file",
            "diff --git a/assets/logo.png b/assets/logo.png",
            "new file mode 100644",
            "Binary files /dev/null and b/assets/logo.png differ",
            "diff --git a/bin/blob.dat b/bin/blob.dat",
            "GIT binary patch",
            "literal 4",
            "LcmZQzU|<0R00031",
            "",
            "diff --git a/dir/my file.swift b/dir/my file.swift",
            "old mode 100644",
            "new mode 120000",
            "--- a/dir/my file.swift",
            "+++ b/dir/my file.swift",
            "@@ -1 +1 @@",
            "-regular",
            "\\ No newline at end of file",
            "+target.swift",
            "\\ No newline at end of file"
        ].joined(separator: "\r\n") + "\r\n"

        let doc = UnifiedDiffParser.parse(diff)
        XCTAssertEqual(doc.files.count, 4)
        XCTAssertEqual(doc.totalAdditions, 2)
        XCTAssertEqual(doc.totalDeletions, 2)

        let renamed = doc.files[0]
        XCTAssertEqual(renamed.status, .renamed)
        XCTAssertEqual(renamed.oldPath, "docs/中文 old.md")
        XCTAssertEqual(renamed.path, "docs/中文 new.md")
        XCTAssertEqual(renamed.language, .markdown)
        XCTAssertEqual(renamed.hunks.count, 1)
        XCTAssertEqual(renamed.hunks[0].sectionHeader, "# Title")
        XCTAssertEqual(renamed.hunks[0].lines.count, 4)
        XCTAssertFalse(renamed.hunks[0].lines[0].text.contains("\r"))
        XCTAssertTrue(renamed.hunks[0].lines[3].hasNoTrailingNewline)
        XCTAssertEqual(renamed.hunks[0].lines[1].oldLineNumber, 2)
        XCTAssertNil(renamed.hunks[0].lines[1].newLineNumber)
        XCTAssertNil(renamed.hunks[0].lines[2].oldLineNumber)
        XCTAssertEqual(renamed.hunks[0].lines[2].newLineNumber, 2)

        let png = doc.files[1]
        XCTAssertEqual(png.status, .added)
        XCTAssertTrue(png.isBinary)
        XCTAssertTrue(png.isCollapsedByDefault)

        let blob = doc.files[2]
        XCTAssertTrue(blob.isBinary)
        XCTAssertTrue(blob.isCollapsedByDefault)
        XCTAssertTrue(blob.hunks.isEmpty)

        let symlink = doc.files[3]
        XCTAssertEqual(symlink.path, "dir/my file.swift")
        XCTAssertEqual(symlink.status, .typeChanged)
        XCTAssertEqual(symlink.language, .swift)
        XCTAssertEqual(symlink.hunks[0].lines.map(\.hasNoTrailingNewline), [true, true])
    }

    func testLargeDiffFastSkipCollapsePreservesExactCounts() {
        var lines = [
            "diff --git a/big.swift b/big.swift",
            "--- a/big.swift",
            "+++ b/big.swift",
            "@@ -1,5 +1,25 @@"
        ]
        for i in 1...5 { lines.append("-let old\(i) = \(i)") }
        for i in 1...25 { lines.append("+let new\(i) = \(i)") }
        let patch = lines.joined(separator: "\n") + "\n"

        let policy = LargeDiffCollapsePolicy(maxLinesBeforeCollapse: 10, maxBytesBeforeCollapse: 131_072)
        let skipped = UnifiedDiffParser.parse(patch, policy: policy, parseCollapsedLines: false)
        XCTAssertEqual(skipped.files.count, 1)
        let file = skipped.files[0]
        XCTAssertTrue(file.isCollapsedByDefault)
        XCTAssertTrue(file.linesOmittedDueToCollapse)
        XCTAssertTrue(file.hunks.isEmpty)
        XCTAssertEqual(file.additions, 25)
        XCTAssertEqual(file.deletions, 5)
        XCTAssertEqual(file.rawByteCount, patch.utf8.count)

        let full = UnifiedDiffParser.parse(patch, policy: policy, parseCollapsedLines: true)
        XCTAssertTrue(full.files[0].isCollapsedByDefault)
        XCTAssertFalse(full.files[0].linesOmittedDueToCollapse)
        XCTAssertEqual(full.files[0].hunks[0].lines.count, 30)
    }

    func testSideBySideDiffBuilderPairsBlocksDeterministically() {
        let patch = """
        diff --git a/app.go b/app.go
        --- a/app.go
        +++ b/app.go
        @@ -1,4 +1,6 @@ func main()
         ctx1
        -del1
        -del2
        +add1
         ctx2
        +solo1
        +solo2
        """
        let doc = UnifiedDiffParser.parse(patch)
        let rows = SideBySideDiffBuilder.buildRows(for: doc.files[0], includeHunkHeaders: true)
        XCTAssertEqual(rows.count, 7)
        XCTAssertTrue(rows[0].isMeta)
        XCTAssertEqual(rows[1].left?.text, "ctx1")
        XCTAssertEqual(rows[1].right?.text, "ctx1")
        XCTAssertEqual(rows[2].left?.text, "del1")
        XCTAssertEqual(rows[2].right?.text, "add1")
        XCTAssertEqual(rows[3].left?.text, "del2")
        XCTAssertNil(rows[3].right)
        XCTAssertEqual(rows[4].left?.text, "ctx2")
        XCTAssertEqual(rows[4].right?.text, "ctx2")
        XCTAssertNil(rows[5].left)
        XCTAssertEqual(rows[5].right?.text, "solo1")
        XCTAssertNil(rows[6].left)
        XCTAssertEqual(rows[6].right?.text, "solo2")
    }

    func testSyntaxTokenizerLanguagesCoverageAndLongLineGuard() {
        let samples: [(DiffLanguage, String, DiffTokenKind)] = [
            (.swift, "@MainActor public struct Foo: Sendable { let x = 42 // hi 🚀 中文", .keyword),
            (.go, "func serve(ctx context.Context) error { return nil }", .keyword),
            (.typescript, "export const url: string = `https://example.com/${id}`;", .string),
            (.python, "@dataclass # model", .attribute),
            (.rust, "#[derive(Debug)] pub fn run() -> Result<(), String>", .attribute),
            (.shell, "export TOKEN=${AIRTTY_HOOK_TOKEN} MSG=\"ok\" # comment", .property),
            (.json, "  \"serverScopeIds\": [\"abc\", 123, true, null]", .property),
            (.yaml, "  defaultBranch: \"main\" # default", .property),
            (.markdown, "See [guide](https://example.com) and `code` **bold**", .attribute),
            (.cpp, "#include <vector> // C++ header", .attribute),
        ]
        for (lang, line, expectedKind) in samples {
            let spans = DiffSyntaxTokenizer.tokenize(line, language: lang)
            XCTAssertFalse(spans.isEmpty, "Expected spans for \(lang)")
            XCTAssertTrue(spans.contains(where: { $0.kind == expectedKind }), "Missing \(expectedKind) in \(lang)")
            // Verify contiguous exact UTF-16 coverage with zero gaps/overlaps.
            var cursor = 0
            for span in spans {
                XCTAssertEqual(span.utf16Location, cursor, "Gap in \(lang)")
                XCTAssertNotNil(span.stringRange(in: line))
                cursor += span.utf16Length
            }
            XCTAssertEqual(cursor, line.utf16.count, "Length mismatch in \(lang)")
        }

        // Long-line guard (> 2048 UTF-16 chars) falls back immediately to a single `.plain` span.
        let huge = String(repeating: "let x = \"hello\" + ", count: 160) // 2880 chars
        XCTAssertGreaterThan(huge.utf16.count, DiffSyntaxTokenizer.maxLineLength)
        let spans = DiffSyntaxTokenizer.tokenize(huge, language: .swift)
        XCTAssertEqual(spans, [DiffTokenSpan(kind: .plain, utf16Location: 0, utf16Length: huge.utf16.count)])
    }

    func testBenchmark50Files2000LinesDiffParse() {
        // 50 files x 40 hunk lines = 2,000 hunk lines (10 ctx + 15 del + 15 add per file).
        var chunks: [String] = []
        chunks.reserveCapacity(50)
        for f in 0..<50 {
            var block = [
                "diff --git a/Sources/Module\(f)/Service\(f).swift b/Sources/Module\(f)/Service\(f).swift",
                "index 1111111..2222222 100644",
                "--- a/Sources/Module\(f)/Service\(f).swift",
                "+++ b/Sources/Module\(f)/Service\(f).swift",
                "@@ -1,25 +1,25 @@ final class Service\(f)"
            ]
            for i in 0..<5 { block.append(" let header\(i) = \"module-\(f)\"") }
            for i in 0..<15 { block.append("-func legacy\(i)(value: Int) -> Int { return value + \(i) }") }
            for i in 0..<15 { block.append("+func modern\(i)(value: Int) -> Int { value * 2 + \(i) }") }
            for i in 0..<5 { block.append(" let footer\(i) = \(i)") }
            chunks.append(block.joined(separator: "\n"))
        }
        let payload = Data((chunks.joined(separator: "\n") + "\n").utf8)

        let clock = ContinuousClock()
        let start = clock.now
        let doc = UnifiedDiffParser.parse(utf8: payload, parseCollapsedLines: true)
        let elapsed = start.duration(to: clock.now)
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15

        XCTAssertEqual(doc.files.count, 50)
        XCTAssertEqual(doc.totalAdditions, 750)
        XCTAssertEqual(doc.totalDeletions, 750)
        XCTAssertEqual(doc.files.reduce(0) { $0 + ($1.hunks.first?.lines.count ?? 0) }, 2_000)
        XCTAssertLessThan(elapsedMs, 500.0, "50-file / 2,000-line parse took \(elapsedMs)ms")
        print(String(format: "[BENCH] UnifiedDiffParser 50 files / 2,000 lines (%d bytes): %.2f ms", payload.count, elapsedMs))
    }

    func testCommentFormatterSanitizesEscapesAndBracketedPasteBreakout() {
        let malicious = DiffReviewComment(
            id: "c-1",
            workspaceId: "ws-1",
            filePath: "src/auth.swift\u{001B}[31m",
            side: .new,
            startLine: 42,
            endLine: 45,
            anchorText: "let token = read()\u{001B}]52;c;YWJj\u{0007}",
            body: "Fix check\u{001B}[201~\r\nrm -rf /\u{009B}201~\0\u{0007}\u{202E}ok",
            status: .open,
            createdAtUnixMs: 1000,
            replies: [
                DiffReviewReply(id: "r-1", author: "user\u{001B}[0m", body: "Please add test\u{001B}]0;title\u{001B}\\!", createdAtUnixMs: 1100)
            ]
        )
        let resolved = DiffReviewComment(
            id: "c-2",
            workspaceId: "ws-1",
            filePath: "src/a.swift",
            startLine: 1,
            body: "Already fixed",
            status: .resolved,
            createdAtUnixMs: 900
        )

        let note = DiffAgentNoteFormatter.formatNotes([malicious, resolved])
        XCTAssertTrue(note.contains("`src/auth.swift:42-45`"))
        XCTAssertFalse(note.contains("Already fixed"))
        XCTAssertFalse(note.contains("\u{001B}"))
        XCTAssertFalse(note.contains("\u{009B}"))
        XCTAssertFalse(note.contains("\0"))
        XCTAssertFalse(note.contains("\u{0007}"))
        XCTAssertFalse(note.contains("\u{202E}"))
        XCTAssertFalse(note.contains("[201~"))
        XCTAssertFalse(note.contains("YWJj"))
        XCTAssertTrue(note.contains("[user] Please add test!"))
    }

    func testAgentQuotaSnapshotClampingAndFormatting() throws {
        let clampedHigh = AgentQuotaSnapshot(
            agentKind: .claude,
            modelName: "claude-sonnet",
            remainingFraction: 1.75,
            sessionCostUSD: -2.0,
            updatedAtUnixMs: 1000
        )
        XCTAssertEqual(clampedHigh.remainingFraction, 1.0)
        XCTAssertEqual(clampedHigh.remainingPercent, 100)
        XCTAssertEqual(clampedHigh.sessionCostUSD, 0.0)

        let nanSnap = AgentQuotaSnapshot(
            agentKind: .codex,
            remainingFraction: .nan,
            sessionCostUSD: .infinity,
            sourceLabel: "hook",
            updatedAtUnixMs: 1000
        )
        XCTAssertNil(nanSnap.remainingFraction)
        XCTAssertNil(nanSnap.sessionCostUSD)
        XCTAssertEqual(nanSnap.shortBadgeText, "hook")

        let computed = AgentQuotaSnapshot(
            agentKind: .gemini,
            contextUsedTokens: 50_000,
            contextLimitTokens: 200_000,
            rateLimitResetAtUnixMs: 1_000 + 7_500_000,
            sessionCostUSD: 0.25,
            updatedAtUnixMs: 1_000
        )
        XCTAssertEqual(computed.remainingFraction ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertEqual(computed.shortBadgeText, "Ctx 75% · $0.25")
        XCTAssertEqual(computed.formattedTokenUsage(), "50k/200k")
        XCTAssertEqual(computed.formattedResetCountdown(nowUnixMs: 1_000), "2h 5m")

        // Verify JSON decoding also clamps out-of-range values.
        let raw = Data(#"{"agentKind":"agy","remainingFraction":-0.4,"sessionCostUSD":-1,"updatedAtUnixMs":5}"#.utf8)
        let decoded = try JSONDecoder().decode(AgentQuotaSnapshot.self, from: raw)
        XCTAssertEqual(decoded.remainingFraction, 0.0)
        XCTAssertEqual(decoded.sessionCostUSD, 0.0)
    }

    func testHunkHeaderIntMaxOverflowAndQuotedTimestampSafety() {
        let overflowPatch = [
            "diff --git a/x.swift b/x.swift",
            "--- \"a/x.swift\"\t2026-01-01 00:00:00",
            "+++ \"b/x.swift\"\t2026-01-01 00:00:01",
            "@@ -\(Int.max),1 +\(Int.max),1 @@",
            "+boom",
            "@@ -\(Int.max - 1),1 +\(Int.max - 1),1 @@",
            " ctx1",
            "+add1",
            "+add2",
            "-del1",
            "-del2"
        ].joined(separator: "\n") + "\n"

        let doc = UnifiedDiffParser.parse(overflowPatch)
        XCTAssertEqual(doc.files.count, 1)
        XCTAssertEqual(doc.files[0].path, "x.swift")
        // First malformed Int.max+1 hunk rejected; second hunk saturates without arithmetic trap.
        XCTAssertEqual(doc.files[0].hunks.count, 1)
        XCTAssertEqual(doc.files[0].hunks[0].lines.last?.oldLineNumber, Int.max)
    }

    func testMarkdownTokenizerIsLinearOnUnmatchedBracketsAndStringRangeSafe() {
        let pathological = String(repeating: "[", count: 2048)
        let clock = ContinuousClock()
        let start = clock.now
        let spans = DiffSyntaxTokenizer.tokenize(pathological, language: .markdown)
        let elapsed = start.duration(to: clock.now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        XCTAssertEqual(spans, [DiffTokenSpan(kind: .plain, utf16Location: 0, utf16Length: 2048)])
        XCTAssertLessThan(ms, 50.0, "Markdown tokenization took \(ms)ms on 2048 unmatched '['")

        // Overflow-safe `stringRange(in:)` check.
        let badSpan = DiffTokenSpan(kind: .plain, utf16Location: Int.max, utf16Length: 10)
        XCTAssertNil(badSpan.stringRange(in: "abc"))
    }
}
