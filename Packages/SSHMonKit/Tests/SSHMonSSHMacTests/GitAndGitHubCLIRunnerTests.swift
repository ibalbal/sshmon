#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class GitAndGitHubCLIRunnerTests: XCTestCase {
    private func makeTempRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-git-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try runGitSync(["-C", dir.path, "init", "-b", "main"])
        try runGitSync(["-C", dir.path, "config", "user.name", "AirTTY Test"])
        try runGitSync(["-C", dir.path, "config", "user.email", "test@example.com"])
        try runGitSync(["-C", dir.path, "config", "commit.gpgsign", "false"])
        return dir
    }

    @discardableResult
    private func runGitSync(_ args: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = out
        try proc.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)
            ])
        }
        return String(decoding: data, as: UTF8.self)
    }

    func testGitRunnerStatusStageUnstageCommitAndDiff() async throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let runner = GitSourceControlRunner(debounceInterval: .milliseconds(250))
        let readmeURL = repo.appendingPathComponent("README.md")
        try "hello\n".write(to: readmeURL, atomically: true, encoding: .utf8)

        // Untracked -> stage -> unstage on unborn HEAD -> stage -> commit via `-F -` multiline UTF-8
        let initial = try await runner.status(in: repo)
        XCTAssertEqual(initial.branch, "main")
        XCTAssertEqual(initial.untracked.map(\.path), ["README.md"])

        try await runner.stage(paths: ["README.md"], in: repo)
        let staged = try await runner.status(in: repo)
        XCTAssertEqual(staged.staged.map(\.path), ["README.md"])
        XCTAssertTrue(staged.untracked.isEmpty)

        try await runner.unstage(paths: ["README.md"], in: repo)
        let unstagedUnborn = try await runner.status(in: repo)
        XCTAssertTrue(unstagedUnborn.staged.isEmpty)
        XCTAssertEqual(unstagedUnborn.untracked.map(\.path), ["README.md"])

        let multilineMsg = "feat: 中文提交标题\n\nBody with 'single quotes', $HOME, and --flag\n"
        try await runner.stage(paths: ["README.md"], in: repo)
        let sha1 = try await runner.commit(message: multilineMsg, in: repo)
        XCTAssertFalse(sha1.isEmpty)
        let loggedMsg = try runGitSync(["-C", repo.path, "log", "-1", "--pretty=%B"])
        XCTAssertEqual(loggedMsg.trimmingCharacters(in: .whitespacesAndNewlines), multilineMsg.trimmingCharacters(in: .whitespacesAndNewlines))

        // Modify + diff (unstaged, staged, baseRef, and bounded truncation)
        let bigBody = "hello\n" + String(repeating: "中文测试行-line\n", count: 80)
        try bigBody.write(to: readmeURL, atomically: true, encoding: .utf8)

        let unstagedDiff = try await runner.diff(in: repo, path: "README.md", staged: false)
        XCTAssertFalse(unstagedDiff.truncated)
        XCTAssertTrue(unstagedDiff.patch.contains("+中文测试行-line"))

        let truncatedDiff = try await runner.diff(in: repo, path: "README.md", staged: false, maxBytes: 120)
        XCTAssertTrue(truncatedDiff.truncated)
        XCTAssertLessThanOrEqual(truncatedDiff.byteCount, 120)
        XCTAssertNotNil(truncatedDiff.patch.data(using: .utf8))

        try await runner.stage(paths: ["README.md"], in: repo)
        let stagedDiff = try await runner.diff(in: repo, staged: true)
        XCTAssertTrue(stagedDiff.patch.contains("+中文测试行-line"))

        // Concurrent coalesced status calls
        let statuses = try await withThrowingTaskGroup(of: GitRepositoryStatus.self) { group in
            for _ in 0..<8 {
                group.addTask { try await runner.status(in: repo, forceRefresh: true) }
            }
            var out: [GitRepositoryStatus] = []
            for try await st in group { out.append(st) }
            return out
        }
        XCTAssertEqual(statuses.count, 8)
        XCTAssertTrue(statuses.allSatisfy { $0.staged.map(\.path) == ["README.md"] })
    }

    func testGitRunnerRejectsInjectionAndRequiresPushConfirmation() async throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let runner = GitSourceControlRunner()

        for badRef in ["-u", "--exec=id", "+main", ".hidden", "foo/.bar", "a]b", "main..other", "a b", "bad\nref", "head@{0}", "foo.lock", ""] {
            XCTAssertThrowsError(try GitSourceControlRunner.validateRef(badRef), "Expected reject for ref: \(badRef)")
        }
        for badPath in ["-rf", "../secret", "a/../b", "/etc/passwd", "a\0b", "a\\b", "", "dir/./file", ".git/config", ".GIT/hooks/pre-commit", "sub/.git/HEAD", ":/", ":(glob)*"] {
            XCTAssertThrowsError(try GitSourceControlRunner.validateRelativePath(badPath), "Expected reject for path: \(badPath)")
        }
        XCTAssertNoThrow(try GitSourceControlRunner.validateRef("origin/main"))
        XCTAssertNoThrow(try GitSourceControlRunner.validateRef("HEAD~1"))
        XCTAssertNoThrow(try GitSourceControlRunner.validateRelativePath("Sources/中文 file.swift"))

        // Symlink confinement blocks escaping & dangling parent symlinks, allows deleted & leaf symlinks.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("esc").path, withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("dangling").path, withDestinationPath: outside.appendingPathComponent("nope").path)
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("gitlink").path, withDestinationPath: repo.appendingPathComponent(".git").path)
        XCTAssertThrowsError(try GitSourceControlRunner.validateConfinedRelativePath("esc/secret.txt", in: repo.path))
        XCTAssertThrowsError(try GitSourceControlRunner.validateConfinedRelativePath("dangling/secret.txt", in: repo.path))
        XCTAssertThrowsError(try GitSourceControlRunner.validateConfinedRelativePath("gitlink/config", in: repo.path))
        XCTAssertNoThrow(try GitSourceControlRunner.validateConfinedRelativePath("esc", in: repo.path))
        XCTAssertNoThrow(try GitSourceControlRunner.validateConfinedRelativePath("deleted-dir/old.swift", in: repo.path))

        // Dangerous GIT_* env vars stripped cleanly.
        let cleaned = GitSourceControlRunner.sanitizedGitEnvironment(from: [
            "PATH": "/usr/bin",
            "GIT_DIR": "/evil/.git",
            "GIT_WORK_TREE": "/evil",
            "GIT_EXTERNAL_DIFF": "/evil/diff.sh",
            "GIT_CONFIG_PARAMETERS": "'core.sshCommand=id'",
            "git_config_global": "/evil/gitconfig",
            "GIT_PAGER": "less"
        ])
        XCTAssertEqual(cleaned["PATH"], "/usr/bin")
        XCTAssertEqual(cleaned["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertNil(cleaned["GIT_DIR"])
        XCTAssertNil(cleaned["GIT_WORK_TREE"])
        XCTAssertNil(cleaned["GIT_EXTERNAL_DIFF"])
        XCTAssertNil(cleaned["GIT_CONFIG_PARAMETERS"])
        XCTAssertNil(cleaned["git_config_global"])
        XCTAssertNil(cleaned["GIT_PAGER"])

        do {
            _ = try await runner.push(in: repo, remote: "origin", branch: "main", confirmed: false)
            XCTFail("Expected confirmationRequired")
        } catch let err as GitSourceControlError {
            if case .confirmationRequired = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }
    }

    func testPorcelainV2ParserHandlesRenamesDetachedAndConflicts() {
        let entries = [
            "# branch.head (detached)",
            "# branch.upstream origin/main",
            "# branch.ab +3 -1",
            "1 MM N... 100644 100644 100644 abc def src/a.swift",
            "2 R. N... 100644 100644 100644 abc def R100 src/new name.swift",
            "src/old name.swift",
            "u UU N... 100644 100644 100644 100644 a b c src/conflict.swift",
            "? notes/todo.md",
            ""
        ]
        let raw = Data(entries.joined(separator: "\0").utf8)
        let status = GitSourceControlRunner.parsePorcelainV2Status(raw)
        XCTAssertTrue(status.isDetachedHead)
        XCTAssertEqual(status.upstream, "origin/main")
        XCTAssertEqual(status.ahead, 3)
        XCTAssertEqual(status.behind, 1)
        XCTAssertTrue(status.hasConflicts)
        XCTAssertEqual(status.staged.count, 2)
        XCTAssertEqual(status.staged[1].status, .renamed)
        XCTAssertEqual(status.staged[1].oldPath, "src/old name.swift")
        XCTAssertEqual(status.unstaged.count, 2)
        XCTAssertTrue(status.unstaged[1].isConflicted)
        XCTAssertEqual(status.untracked.map(\.path), ["notes/todo.md"])
    }

    func testGitHubCLIParsingBackoffAndSanitization() async throws {
        let checksJSON = Data("""
        [
          {"name":"Swift Tests","state":"FAILURE","bucket":"fail","workflow":"CI","link":"https://example.com/1","description":"Assertion failed\\u001b[201~\\nrm -rf /"},
          {"name":"Go Race","state":"PENDING","bucket":"pending","workflow":"CI","link":"https://example.com/2"},
          {"name":"Lint","state":"SUCCESS","bucket":"pass","workflow":"CI","link":"https://example.com/3"},
          {"name":"Deploy","state":"SKIPPED","bucket":"skipping","workflow":"CD"},
          {"name":"Old Run","state":"CANCELLED","bucket":"cancel","workflow":"CI"}
        ]
        """.utf8)
        let checks = try GitHubCLIRunner.parsePRChecks(json: checksJSON)
        XCTAssertEqual(checks.map(\.bucket), [.fail, .pending, .pass, .skipping, .cancel])

        let injectedCheck = PRCheckItem(
            name: "Build\u{001B}[31m",
            state: "FAILURE",
            bucket: .fail,
            workflow: "CI\u{001B}]0;pwn\u{0007}",
            link: "https://example.com/run/9",
            summary: "boom\u{001B}[201~\0\r\nnext"
        )
        let prompt = GitHubCLIRunner.formatFailedChecksPrompt([injectedCheck, checks[2]], prNumber: 42)
        XCTAssertTrue(prompt.contains("PR #42"))
        XCTAssertTrue(prompt.contains("CI / Build"))
        XCTAssertFalse(prompt.contains("Lint"))
        XCTAssertFalse(prompt.contains("\u{001B}"))
        XCTAssertFalse(prompt.contains("\0"))
        XCTAssertFalse(prompt.contains("[201~"))

        // ChecksPollingBackoff: 15 -> 30 -> 60 -> 120 -> 120, resets on pending or state change, pauses when hidden
        var backoff = ChecksPollingBackoff()
        let stablePass = [checks[2]]
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 15)
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 30)
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 60)
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 120)
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 120)
        // Pending resets to 15
        XCTAssertEqual(backoff.recordPoll(checks: [checks[1]]), 15)
        // State change back to pass stays at 15, then steps to 30
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 15)
        XCTAssertEqual(backoff.recordPoll(checks: stablePass), 30)
        // Hidden pauses completely
        backoff.setVisible(false)
        XCTAssertNil(backoff.currentInterval)
        XCTAssertNil(backoff.recordPoll(checks: stablePass))
        // Becoming visible resets to 15
        backoff.setVisible(true)
        XCTAssertEqual(backoff.currentInterval, 15)

        // Executable lookup ignores relative PATH entries, prefers /usr/local/bin/gh, handles missing CLI.
        let ignoredRelative = GitHubCLIRunner.resolveExecutablePath(
            preferredPaths: [],
            environment: ["PATH": ".:relative/bin:/abs/bin"],
            isExecutable: { $0 == "./gh" || $0 == "relative/bin/gh" || $0 == "/abs/bin/gh" }
        )
        XCTAssertEqual(ignoredRelative, "/abs/bin/gh")

        let found = GitHubCLIRunner.resolveExecutablePath(
            environment: ["PATH": "/custom/bin:/usr/bin"],
            isExecutable: { $0 == "/usr/local/bin/gh" || $0 == "/custom/bin/gh" }
        )
        XCTAssertEqual(found, "/usr/local/bin/gh")

        let missingRunner = GitHubCLIRunner(explicitExecutablePath: "/nonexistent/gh-missing")
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        do {
            _ = try await missingRunner.prStatus(in: repo)
            XCTFail("Expected cliNotInstalled")
        } catch let err as GitHubCLIError {
            XCTAssertEqual(err, .cliNotInstalled)
        }
        do {
            _ = try await missingRunner.createPR(in: repo, title: "Test", body: "Body", confirmed: false)
            XCTFail("Expected confirmationRequired")
        } catch let err as GitHubCLIError {
            if case .confirmationRequired = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }

        // Fake `gh` script verifying `--body-file -` stdin delivery and unauthenticated error mapping.
        let fakeGH = repo.appendingPathComponent("fake-gh.sh")
        let captureFile = repo.appendingPathComponent("captured-body.txt")
        let script = """
        #!/bin/sh
        if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
          echo "To get started with GitHub CLI, please run:  gh auth login" >&2
          exit 4
        fi
        if [ "$1" = "pr" ] && [ "$2" = "create" ]; then
          /bin/cat > "\(captureFile.path)"
          echo "https://github.com/example/repo/pull/99"
          exit 0
        fi
        exit 1
        """
        try script.write(to: fakeGH, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeGH.path)

        let fakeRunner = GitHubCLIRunner(explicitExecutablePath: fakeGH.path)
        do {
            _ = try await fakeRunner.prStatus(in: repo)
            XCTFail("Expected notAuthenticated")
        } catch let err as GitHubCLIError {
            if case .notAuthenticated = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }
        let prBody = "Line 1 中文\nLine 2 with --flag and 'quotes'"
        let prURL = try await fakeRunner.createPR(in: repo, title: "Add M3 diff", body: prBody, base: "main", draft: true, confirmed: true)
        XCTAssertEqual(prURL, "https://github.com/example/repo/pull/99")
        XCTAssertEqual(try String(contentsOf: captureFile, encoding: .utf8), prBody)
    }

    func testWorkbenchM2M3IPCClientMatchesLockedWireContract() async throws {
        XCTAssertTrue(WorkbenchControlPath.diffSummary(repo: "/tmp/a+b;c", baseRef: "HEAD~1", staged: true).contains("a%2Bb%3Bc"))
        let patchPath = WorkbenchControlPath.diffPatch(repo: "/r", file: "a;b+c&d=e.swift")
        XCTAssertFalse(patchPath.contains(";"))
        XCTAssertTrue(patchPath.contains("a%3Bb%2Bc%26d%3De.swift"))
        XCTAssertEqual(
            WorkbenchControlPath.diffComments(workspaceID: "ws-1", file: "a.swift", status: .sentToAgent),
            "/v1/diff/comments?ws=ws-1&file=a.swift&status=sent_to_agent"
        )

        let client = MeshIPCClient(connectionProvider: { _ in
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            let clientFD = fds[0]
            let serverFD = fds[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var yes: Int32 = 1
                _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 16_384)
                let n = Darwin.read(serverFD, &buf, buf.count)
                let firstLine = (n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : "")
                    .components(separatedBy: "\r\n").first ?? ""
                let body: String
                if firstLine == meshHelloRequest {
                    body = meshHelloBody
                } else if firstLine.hasPrefix("GET /v1/diff/summary") {
                    body = #"{"repoRoot":"/r","branch":"main","baseRef":"HEAD","staged":false,"files":[{"path":"link","status":"typeChanged","additions":1,"deletions":1,"binary":false,"collapsed":false}],"totalAdditions":1,"totalDeletions":1,"truncated":false}"#
                } else if firstLine.hasPrefix("POST /v1/worktrees/check-config") {
                    body = #"{"repoRoot":"/r","exists":true,"trust":{"repoRoot":"/r","status":"untrusted_new","currentSha256":"abc"},"findings":[]}"#
                } else {
                    body = #"{"comment":{"id":"c1","workspaceId":"ws1","filePath":"a.swift","side":"new","startLine":3,"endLine":3,"body":"hi","status":"open","createdAtUnixMs":1,"updatedAtUnixMs":1,"replies":[]}}"#
                }
                let data = Data(body.utf8)
                let header = "HTTP/1.1 200 OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                var wire = Data(header.utf8); wire.append(data)
                wire.withUnsafeBytes { raw in
                    if let base = raw.baseAddress { _ = Darwin.write(serverFD, base, raw.count) }
                }
            }
            return clientFD
        })

        let summary = try await client.diffSummary(repo: "/r", timeout: 2)
        XCTAssertEqual(summary.files.first?.status, .typeChanged)

        let cfg = try await client.checkWorktreeConfig(repoRoot: "/r", timeout: 2)
        XCTAssertEqual(cfg.trust?.status, .untrustedNew)
        XCTAssertTrue(cfg.findings.isEmpty)

        let added = try await client.addDiffComment(
            WorkbenchAddDiffCommentRequest(workspaceId: "ws1", filePath: "a.swift", startLine: 3, body: "hi"),
            timeout: 2
        )
        XCTAssertEqual(added.comment.id, "c1")
    }

    func testSubprocessCancellationAndStaleStatusGenerationInvalidation() async throws {
        // Pre-cancel and mid-flight cancel terminate promptly without hanging until full timeout.
        let slowScriptDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: slowScriptDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: slowScriptDir) }

        let sleeper = slowScriptDir.appendingPathComponent("sleep.sh")
        let ready = slowScriptDir.appendingPathComponent("ready")
        try "#!/bin/sh\n: > \"${0%/*}/ready\"\nexec /bin/sleep 120\n".write(to: sleeper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sleeper.path)

        let directory = open(slowScriptDir.path, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        // Registration and a coalesced write can both observe the same file.
        let started = XCTestExpectation(description: "subprocess signalled readiness at \(ready.path)")
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: .global())
        let check: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: ready.path) { started.fulfill() }
        }
        source.setRegistrationHandler(handler: check)
        source.setEventHandler(handler: check)
        source.setCancelHandler { @Sendable in _ = Darwin.close(directory) }
        source.activate()
        defer { source.cancel() }
        let clock = ContinuousClock()
        let task = Task {
            try await LocalSubprocessRunner.run(executablePath: sleeper.path, arguments: [], timeout: 100)
        }
        await fulfillment(of: [started], timeout: 90)
        let start = clock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = start.duration(to: clock.now)
            XCTAssertLessThan(elapsed, .seconds(5))
        }

        // Stale status call racing a stage() mutation must NOT poison post-mutation cache.
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try "v1\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let runner = GitSourceControlRunner(debounceInterval: .seconds(10))
        async let slowStatus = runner.status(in: repo, forceRefresh: true)
        try await runner.stage(paths: ["a.txt"], in: repo)
        _ = try await slowStatus
        let after = try await runner.status(in: repo)
        XCTAssertEqual(after.staged.map(\.path), ["a.txt"])
        XCTAssertTrue(after.untracked.isEmpty)
    }
}
#endif
