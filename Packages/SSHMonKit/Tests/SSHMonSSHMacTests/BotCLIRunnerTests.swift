#if os(macOS)
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class BotCLIRunnerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-bot-runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutable(_ content: String, to url: URL) throws {
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: url.path)
    }

    func testBuildEnrichedPATHPrependsBinaryDirAndDeduplicates() {
        let path = BotCLIRunner.buildEnrichedPATH(
            binaryPath: "/Users/y/.nvm/versions/node/v22.12.0/bin/claude",
            enrichedPATH: "/opt/homebrew/bin:/Users/y/.nvm/versions/node/v22.12.0/bin:/Users/y/.local/bin",
            basePATH: "/usr/bin:/bin:/opt/homebrew/bin"
        )
        XCTAssertEqual(
            path,
            "/Users/y/.nvm/versions/node/v22.12.0/bin:/opt/homebrew/bin:/Users/y/.local/bin:/usr/bin:/bin"
        )
    }

    func testLocalTurnStreamsEventsPrependsPATHAndRedactsSecrets() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let binDir = tempDir.appendingPathComponent("fakebin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let extraDir = tempDir.appendingPathComponent("extrabin", isDirectory: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)

        // Fake helper binary inside binDir verifying `#!/usr/bin/env ...`-style PATH lookup succeeds.
        let helperURL = binDir.appendingPathComponent("airtty-fake-node")
        try writeExecutable("#!/bin/sh\necho node-ok\n", to: helperURL)

        let cliURL = binDir.appendingPathComponent("fake-claude")
        let script = """
        #!/bin/sh
        FIRST_PATH="${PATH%%:*}"
        NODE_CHECK="$(airtty-fake-node)"
        printf '{"type":"system","subtype":"init","session_id":"sess-local-1"}\\n'
        printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"path=%s node=%s hook=%s"}}}\\n' "$FIRST_PATH" "$NODE_CHECK" "$AIRTTY_HOOK_TEST"
        printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"echo sk-proj-SecretToken987654321"}}]}} \\n'
        printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok ghp_SecretGitHubToken123456","is_error":false}]}}\\n'
        printf '{"type":"result","subtype":"success","is_error":false,"result":"done cwd=%s","session_id":"sess-local-1"}\\n' "$(pwd)"
        """
        try writeExecutable(script, to: cliURL)

        let runner = BotCLIRunner()
        let runID = UUID()
        let invocation = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "claude",
            prompt: "hello",
            workingDirectory: tempDir.path
        )
        let stream = await runner.runLocalTurn(
            runID: runID,
            binaryPath: cliURL.path,
            invocation: invocation,
            workingDirectory: tempDir.path,
            enrichedPATH: extraDir.path,
            extraEnvironment: ["AIRTTY_HOOK_TEST": "bridge-active"]
        )

        var events: [BotCLIStreamEvent] = []
        for await event in stream {
            events.append(event)
        }

        XCTAssertEqual(events.first, .sessionStarted(ref: "sess-local-1"))
        let expectedDelta = "path=\(binDir.path) node=node-ok hook=bridge-active"
        XCTAssertTrue(events.contains(.assistantDelta(text: expectedDelta)), "Events: \(events)")

        let started = events.first { if case .toolStarted = $0 { return true }; return false }
        if case .toolStarted(_, _, let cmd) = started {
            XCTAssertFalse(cmd?.contains("SecretToken987654321") ?? true)
        } else {
            XCTFail("Missing toolStarted")
        }

        let finished = events.first { if case .toolFinished = $0 { return true }; return false }
        if case .toolFinished(_, _, let excerpt, _) = finished {
            XCTAssertFalse(excerpt?.contains("SecretGitHubToken123456") ?? true)
        } else {
            XCTFail("Missing toolFinished")
        }

        if case .completed(let summary, let exitCode, let ref) = events.last {
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(ref, "sess-local-1")
            XCTAssertTrue(summary?.contains(tempDir.lastPathComponent) == true)
        } else {
            XCTFail("Expected .completed, got \(String(describing: events.last))")
        }

        // Wait briefly for detached actor cleanup task.
        try await Task.sleep(for: .milliseconds(50))
        let stillRunning = await runner.isRunning(runID)
        XCTAssertFalse(stillRunning)
    }

    func testCancelSendsSIGINTAndEscalatesToSIGTERMWhenIgnored() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Case 1: script responds cleanly to SIGINT.
        let intMarker = tempDir.appendingPathComponent("got_int")
        let intScript = tempDir.appendingPathComponent("trap-int.sh")
        try writeExecutable("""
        #!/bin/sh
        trap 'echo int > "\(intMarker.path)"; exit 130' INT
        printf '{"type":"system","subtype":"init","session_id":"s-int"}\\n'
        while true; do sleep 0.05; done
        """, to: intScript)

        let runner = BotCLIRunner(cancelGraceSeconds: 0.25)
        let intRunID = UUID()
        let intStream = await runner.runLocalTurn(
            runID: intRunID,
            binaryPath: intScript.path,
            invocation: BotCLIInvocation(engine: "claude", executableName: "claude", arguments: []),
            workingDirectory: tempDir.path
        )
        let intCollector = Task { () -> [BotCLIStreamEvent] in
            var got: [BotCLIStreamEvent] = []
            for await ev in intStream {
                got.append(ev)
                if case .sessionStarted = ev {
                    Task { await runner.cancel(runID: intRunID) }
                }
            }
            return got
        }
        let intEvents = await intCollector.value
        XCTAssertTrue(intEvents.contains(.sessionStarted(ref: "s-int")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: intMarker.path))

        // Case 2: script ignores SIGINT, forcing escalation to SIGTERM after grace period.
        let termMarker = tempDir.appendingPathComponent("got_term")
        let termScript = tempDir.appendingPathComponent("trap-term.sh")
        try writeExecutable("""
        #!/bin/sh
        trap '' INT
        trap 'echo term > "\(termMarker.path)"; exit 143' TERM
        printf '{"type":"system","subtype":"init","session_id":"s-term"}\\n'
        while true; do sleep 0.05; done
        """, to: termScript)

        let termRunID = UUID()
        let termStream = await runner.runLocalTurn(
            runID: termRunID,
            binaryPath: termScript.path,
            invocation: BotCLIInvocation(engine: "claude", executableName: "claude", arguments: []),
            workingDirectory: tempDir.path
        )
        let termCollector = Task { () -> [BotCLIStreamEvent] in
            var got: [BotCLIStreamEvent] = []
            for await ev in termStream {
                got.append(ev)
                if case .sessionStarted = ev {
                    Task { await runner.cancel(runID: termRunID) }
                }
            }
            return got
        }
        let termEvents = await termCollector.value
        XCTAssertTrue(termEvents.contains(.sessionStarted(ref: "s-term")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: termMarker.path))
        if case .failed = termEvents.last {} else {
            XCTFail("Expected terminal .failed after cancellation, got \(String(describing: termEvents.last))")
        }
        let activeCount = await runner.activeRunCount
        XCTAssertEqual(activeCount, 0)
    }

    func testRemotePOSIXCommandExecutesSafelyWithInjectionPayloads() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let marker = tempDir.appendingPathComponent("INJECTED")
        let outFile = tempDir.appendingPathComponent("captured_arg.txt")
        let dumper = tempDir.appendingPathComponent("dump-last-arg.sh")
        try writeExecutable("""
        #!/bin/sh
        last=""
        for a in "$@"; do last="$a"; done
        printf '%s' "$last" > "\(outFile.path)"
        """, to: dumper)

        let maliciousPrompt = "中文提示 '$(touch \(marker.path))' `touch \(marker.path)` ; touch \(marker.path)\n第二行 \"quotes\""
        let inv = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "claude",
            prompt: maliciousPrompt,
            workingDirectory: tempDir.path
        )
        let shellCmd = BotCLIInvocationBuilder.buildRemoteShellCommand(
            invocation: inv,
            workingDirectory: tempDir.path,
            resolvedBinary: dumper.path
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", shellCmd]
        try proc.run()
        proc.waitUntilExit()

        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let captured = try String(contentsOf: outFile, encoding: .utf8)
        XCTAssertEqual(captured, maliciousPrompt)
    }

    func testRemoteTurnBufferedAndStreamingBridgesAndErrorPaths() async {
        let runner = BotCLIRunner()
        let inv = BotCLIInvocationBuilder.buildTurnInvocation(engine: "codex", prompt: "status")

        let bufferedStream = await runner.runRemoteTurn(
            invocation: inv,
            workingDirectory: "/srv/api",
            resolvedBinary: "/usr/local/bin/codex"
        ) { command in
            XCTAssertTrue(command.contains("'/usr/local/bin/codex'"))
            let out = """
            {"type":"thread.started","thread_id":"th-remote-1"}
            {"type":"item.completed","item":{"id":"m1","type":"agent_message","text":"remote ok token=sk-1234567890abcdef"}}
            {"type":"turn.completed"}
            """
            return (stdout: out, stderr: "", exitCode: 0)
        }
        var bufferedEvents: [BotCLIStreamEvent] = []
        for await ev in bufferedStream { bufferedEvents.append(ev) }
        XCTAssertEqual(bufferedEvents.first, .sessionStarted(ref: "th-remote-1"))
        if case .completed(let summary, let code, let ref) = bufferedEvents.last {
            XCTAssertEqual(code, 0)
            XCTAssertEqual(ref, "th-remote-1")
            XCTAssertFalse(summary?.contains("sk-1234567890abcdef") ?? true)
        } else {
            XCTFail("Expected remote completed event")
        }

        let streaming = await runner.runRemoteStreamingTurn(
            invocation: BotCLIInvocationBuilder.buildTurnInvocation(engine: "gemini", prompt: "hi"),
            workingDirectory: "~"
        ) { _, onOut, onErr in
            onOut(#"{"type":"init","session_id":"gem-r1"}"#)
            onErr("Error 429 RESOURCE_EXHAUSTED: quota exceeded, retry after 10m")
            return 1
        }
        var streamEvents: [BotCLIStreamEvent] = []
        for await ev in streaming { streamEvents.append(ev) }
        XCTAssertTrue(streamEvents.contains { if case .quotaLimitHit(let e, _, _) = $0 { return e == "gemini" }; return false })
        if case .failed(_, let code) = streamEvents.last {
            XCTAssertEqual(code, 1)
        } else {
            XCTFail("Expected failed exit code 1")
        }

        // Missing binary returns clean .failed without throwing.
        let missingStream = await runner.runLocalTurn(
            binaryPath: "/nonexistent/airtty-cli-bin",
            invocation: inv,
            workingDirectory: NSTemporaryDirectory()
        )
        var missingEvents: [BotCLIStreamEvent] = []
        for await ev in missingStream { missingEvents.append(ev) }
        XCTAssertEqual(missingEvents.count, 1)
        if case .failed = missingEvents[0] {} else { XCTFail("Expected .failed for missing binary") }
    }

    func testOversizedStdoutLineIsBoundedAndCompletesCleanly() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hugeFile = tempDir.appendingPathComponent("huge.jsonl")
        var data = Data()
        data.append(Data(#"{"type":"system","subtype":"init","session_id":"s-huge"}"#.utf8))
        data.append(0x0A)
        data.append(Data(repeating: UInt8(ascii: "x"), count: BotCLIStreamParser.maxLineBytes + 32_768))
        data.append(0x0A)
        data.append(Data(#"{"type":"result","subtype":"success","is_error":false,"result":"recovered","session_id":"s-huge"}"#.utf8))
        data.append(0x0A)
        try data.write(to: hugeFile)

        let runner = BotCLIRunner()
        let stream = await runner.runLocalTurn(
            binaryPath: "/bin/cat",
            invocation: BotCLIInvocation(engine: "claude", executableName: "cat", arguments: [hugeFile.path]),
            workingDirectory: tempDir.path
        )
        var events: [BotCLIStreamEvent] = []
        for await ev in stream { events.append(ev) }

        XCTAssertEqual(events.first, .sessionStarted(ref: "s-huge"))
        XCTAssertTrue(events.contains {
            if case .progressStep(let title) = $0 { return title.contains("256 KiB") }
            return false
        })
        XCTAssertEqual(events.last, .completed(summary: "recovered", exitCode: 0, cliSessionRef: "s-huge"))
    }
}
#endif
