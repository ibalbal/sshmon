import Foundation
import XCTest
@testable import SSHMonCore

/// Focused security regression tests for review #259:
/// - Linear-time 64 KiB pathological input bounds in `StructuredTranscriptSanitizer`
/// - Complete + truncated PEM private key redaction (including non-key `END` markers)
/// - Control & bidi scalar smuggling resistance before credential redaction
/// - Left-to-right dangling relative symlink traversal rejection
/// - macOS synthetic root `/home -> /System/Volumes/Data/home` handling & fail-closed probes
final class M5EcosystemSecurityTests: XCTestCase {
    func testSanitizerHandles64KiBPathologicalInputsInLinearTime() {
        let hyphenPayload = String(repeating: "a-", count: 32_768) // 64 KiB
        let skAntPayload = "sk-ant-" + String(repeating: "-", count: 65_500) + "!"
        let repeatedPEM = String(repeating: "-----BEGIN PRIVATE KEY-----\n", count: 2_300) // ~64 KiB
        let noNewlineBegin = String(repeating: "-----BEGIN ", count: 5_950) // ~65 KiB, no '\n'
        let noNewlineEnd = "-----BEGIN PRIVATE KEY-----" + String(repeating: "-----END ", count: 7_200) // ~65 KiB, no '\n'
        let oversizedWithHugeLimit = String(repeating: "a-", count: 100_000) // 200 KiB

        let start = CFAbsoluteTimeGetCurrent()
        let r1 = StructuredTranscriptSanitizer.sanitize(hyphenPayload)
        let r2 = StructuredTranscriptSanitizer.sanitize(skAntPayload)
        let r3 = StructuredTranscriptSanitizer.sanitize(repeatedPEM)
        let r4 = StructuredTranscriptSanitizer.sanitize(noNewlineBegin)
        let r5 = StructuredTranscriptSanitizer.sanitize(noNewlineEnd)
        let r6 = StructuredTranscriptSanitizer.sanitize(oversizedWithHugeLimit, maxBytes: 1_000_000)
        let r7 = StructuredTranscriptSanitizer.redactTokens(oversizedWithHugeLimit)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThanOrEqual(r1.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertLessThanOrEqual(r2.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertTrue(r3.hasPrefix("[REDACTED]"))
        XCTAssertLessThanOrEqual(r4.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertTrue(r5.hasPrefix("[REDACTED]"))
        XCTAssertLessThanOrEqual(r6.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertLessThanOrEqual(r7.utf8.count, StructuredTranscriptSanitizer.maxScanInputBytes)
        // With O(N) scanning, all seven 64-200 KiB inputs complete well under 1 second.
        XCTAssertLessThan(elapsed, 2.0, "Pathological sanitization took \(elapsed)s")
    }

    func testSanitizerBlocksControlAndBidiScalarSmugglingInsideSecrets() {
        let smuggled = "key=sk-\u{0007}proj-abcdefghijklmnop "
            + "ant=sk-ant-\u{202E}api03-abcdefghijkl "
            + "password\u{202E}=hunter2! "
            + "Bearer\u{0000} tok_smuggled_987654"
        let out = StructuredTranscriptSanitizer.sanitize(smuggled, preserveNewlines: false)
        for secret in ["abcdefghijklmnop", "abcdefghijkl", "hunter2", "tok_smuggled_987654"] {
            XCTAssertFalse(out.contains(secret), "Smuggled secret leaked: \(secret) in \(out)")
        }
        XCTAssertTrue(out.contains("password=[REDACTED]"))
        XCTAssertTrue(out.contains("Bearer [REDACTED]"))
    }

    func testSanitizerRedactsCompleteAndTruncatedPEMPrivateKeys() {
        let complete = """
        before
        -----BEGIN RSA PRIVATE KEY-----
        -----END CERTIFICATE-----
        MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj
        -----END RSA PRIVATE KEY-----
        after
        """
        let cleanComplete = StructuredTranscriptSanitizer.sanitize(complete, preserveNewlines: true)
        XCTAssertFalse(cleanComplete.contains("MIIEvQIB"))
        XCTAssertFalse(cleanComplete.contains("END CERTIFICATE"))
        XCTAssertTrue(cleanComplete.contains("before\n[REDACTED]\nafter"))

        let truncated = """
        leak:
        -----BEGIN EC PRIVATE KEY-----
        Proc-Type: 4,ENCRYPTED
        DEK-Info: AES-128-CBC,0123456789ABCDEF

        MHcCAQEEIPsecretBase64KeyBodyLineOne123456
        ABCD==
        normal trailing log message
        """
        let cleanTruncated = StructuredTranscriptSanitizer.sanitize(truncated, preserveNewlines: true)
        XCTAssertFalse(cleanTruncated.contains("IPsecretBase64KeyBody"))
        XCTAssertFalse(cleanTruncated.contains("ABCD=="))
        XCTAssertFalse(cleanTruncated.contains("DEK-Info"))
        XCTAssertTrue(cleanTruncated.contains("[REDACTED]"))
        XCTAssertTrue(cleanTruncated.contains("normal trailing log message"))

        // Non-private-key certificate header stays intact.
        let cert = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0\n-----END CERTIFICATE-----"
        XCTAssertTrue(StructuredTranscriptSanitizer.sanitize(cert, preserveNewlines: true).contains("BEGIN CERTIFICATE"))
    }

    func testDanglingRelativeSymlinkTraversalBlockedOnDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-sandbox-dangling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // a -> /etc/ssl (existing), escape -> a/../nonexistent (POSIX resolves to /private/etc/nonexistent).
        let linkA = tempDir.appendingPathComponent("a")
        let escape = tempDir.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(atPath: linkA.path, withDestinationPath: "/etc/ssl")
        try FileManager.default.createSymbolicLink(atPath: escape.path, withDestinationPath: "a/../nonexistent")

        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: escape.path).validated()) { err in
            guard case .dangerousWorkspacePath? = err as? SandboxValidationError else {
                XCTFail("Expected dangerousWorkspacePath, got \(err)")
                return
            }
        }
    }

    func testMacOSSyntheticRootHomePreservedWhileDirectSystemAndUnreadableFailClosed() throws {
        let syntheticHomeProbe: (String) -> SandboxPlanRequest.SymlinkProbeOutcome = { path in
            switch path {
            case "/home":
                return .symlink(target: "/System/Volumes/Data/home")
            case "/System", "/System/Volumes", "/System/Volumes/Data",
                 "/System/Volumes/Data/home", "/System/Volumes/Data/home/dev",
                 "/System/Library", "/tmp":
                return .regular
            case "/System/Volumes/Data/home/dev/escape":
                return .symlink(target: "/etc")
            case "/System/Volumes/Data/home/dev/escape-sys":
                return .symlink(target: "../../../../Library")
            case "/etc":
                return .symlink(target: "private/etc")
            case "/tmp/evil":
                return .symlink(target: "/System/Volumes/Data/home")
            case "/tmp/evil-home-up":
                return .symlink(target: "/home/../../../Library")
            case "/locked":
                return .unreadable
            default:
                return .missing
            }
        }

        // Standard /home/dev/repo passes when /home is macOS's synthetic root link.
        let ok = try SandboxPlanRequest(workspacePath: "/home/dev/repo", image: "alpine:3.20")
            .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        XCTAssertEqual(ok.workspacePath, "/home/dev/repo")

        // Symlink inside /home escaping to /etc is still blocked.
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/home/dev/escape")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )

        // Depth-4 POSIX expansion prevents /home/dev/escape-sys -> ../../../../Library from collapsing to /Library.
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/home/dev/escape-sys")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )

        // Depth-4 POSIX expansion blocks /tmp/evil-home-up -> /home/../../../Library (resolves to /System/Library).
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/tmp/evil-home-up")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )

        // Arbitrary user symlink pointing to /System/Volumes/Data/home is blocked.
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/tmp/evil")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )

        // Direct /System/Volumes/Data/home path is blocked.
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/System/Volumes/Data/home/dev/repo")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )

        // Unreadable ancestor (EACCES/EPERM/ELOOP/failed readlink) fails closed.
        XCTAssertThrowsError(
            try SandboxPlanRequest(workspacePath: "/locked/repo")
                .validated(resolveSymlinks: true, probeEntry: syntheticHomeProbe)
        )
    }

    func testTeamSummaryNameCountsUnicodeScalarsLikeGoRunes() {
        // 41 family ZWJ sequences or decomposed acute accents: fewer than 80 graphemes, > 80 scalars.
        let decomposed = String(repeating: "e\u{0301}", count: 41) // 41 graphemes, 82 Unicode scalars
        XCTAssertEqual(decomposed.count, 41)
        XCTAssertEqual(decomposed.unicodeScalars.count, 82)
        XCTAssertFalse(TeamSummary.isValidName(decomposed))

        let exact80 = String(repeating: "e\u{0301}", count: 40) // 80 Unicode scalars
        XCTAssertTrue(TeamSummary.isValidName(exact80))
    }
}
