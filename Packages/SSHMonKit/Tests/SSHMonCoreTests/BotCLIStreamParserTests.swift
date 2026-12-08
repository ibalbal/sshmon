import Foundation
import XCTest
@testable import SSHMonCore

final class BotCLIStreamParserTests: XCTestCase {
    // MARK: - Verified Invocation Builder Tests

    func testVerifiedTurnInvocationsForAllFiveEngines() {
        // Claude requires --verbose with --print --output-format stream-json.
        let claude = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "claude",
            prompt: "-check status",
            workingDirectory: "/repo",
            resumeSessionRef: "sess-claude-1",
            approvalMode: .balanced
        )
        XCTAssertEqual(claude.executableName, "claude")
        XCTAssertEqual(claude.arguments, [
            "--print", "--verbose", "--output-format", "stream-json",
            "--include-partial-messages", "--resume", "sess-claude-1",
            "--permission-mode", "acceptEdits", "--", "-check status",
        ])

        // Codex fresh includes -C, --color never, and -s / --approve-for-me.
        let codexFresh = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "codex",
            prompt: "run tests",
            workingDirectory: "/srv/app",
            approvalMode: .autonomous
        )
        XCTAssertEqual(codexFresh.arguments, [
            "exec", "--json", "--skip-git-repo-check", "--color", "never",
            "--approve-for-me", "-C", "/srv/app", "--", "run tests",
        ])

        // Codex resume omits -C, -s, --color, and --approve-for-me (rejected by codex-cli 0.169.0).
        let codexResume = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "codex",
            prompt: "continue",
            workingDirectory: "/srv/app",
            resumeSessionRef: "0199-thread-id",
            approvalMode: .strict
        )
        XCTAssertEqual(codexResume.arguments, [
            "exec", "resume", "--json", "--skip-git-repo-check",
            "-c", "sandbox_mode=\"read-only\"", "--", "0199-thread-id", "continue",
        ])
        XCTAssertFalse(codexResume.arguments.contains("-C"))
        XCTAssertFalse(codexResume.arguments.contains("--color"))

        // Gemini attaches prompt via --prompt=... to protect leading dashes.
        let gemini = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "gemini",
            prompt: "--weird",
            resumeSessionRef: "latest",
            approvalMode: .strict
        )
        XCTAssertEqual(gemini.arguments, [
            "--output-format", "stream-json", "--resume", "latest",
            "--approval-mode", "plan", "--prompt=--weird",
        ])

        // agy 1.5.25 requires string --print=<prompt> after --output-format.
        let agy = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "agy",
            prompt: "排查日志",
            resumeSessionRef: "conv-42",
            approvalMode: .autonomous
        )
        XCTAssertEqual(agy.arguments, [
            "--output-format", "stream-json", "--resume=conv-42",
            "--mode", "auto", "--print=排查日志",
        ])

        // OpenCode 1.18.15 `opencode run --format json`.
        let opencode = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "opencode",
            prompt: "fix lint",
            workingDirectory: "/tmp/proj",
            resumeSessionRef: "ses_99",
            approvalMode: .autonomous
        )
        XCTAssertEqual(opencode.arguments, [
            "run", "--format", "json", "--session", "ses_99",
            "--dir", "/tmp/proj", "--auto", "--", "fix lint",
        ])

        // Unsafe session refs (leading dash or control chars) are dropped.
        let unsafeRef = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: "claude",
            prompt: "hi",
            resumeSessionRef: "--dangerously-skip-permissions"
        )
        XCTAssertFalse(unsafeRef.arguments.contains("--resume"))
    }

    func testPOSIXQuotingAndInjectionResistance() {
        let payloads = [
            "$(id)",
            "`rm -rf /`",
            "' ; cat /etc/passwd #",
            "第一行中文 '单引号' \"双引号\"\n第二行 $(whoami) | `uname`",
            "hello\0world",
        ]
        for payload in payloads {
            let quoted = BotCLIInvocationBuilder.posixSingleQuote(payload)
            XCTAssertTrue(quoted.hasPrefix("'"))
            XCTAssertTrue(quoted.hasSuffix("'"))
            XCTAssertFalse(quoted.contains("\0"))
        }

        let inv = BotCLIInvocation(
            engine: "claude",
            executableName: "claude",
            arguments: ["--print", "--", "' ; cat /etc/passwd && $(id) && `rm -rf /`"],
            environmentOverrides: ["SAFE_KEY": "a'b", "BAD;KEY": "ignored"]
        )
        let cmd = BotCLIInvocationBuilder.buildRemoteShellCommand(
            invocation: inv,
            workingDirectory: "~/dir with spaces/$(id)",
            resolvedBinary: "/Users/y/.nvm/versions/node/v22.12.0/bin/claude",
            enrichedPATHPrefix: "/opt/homebrew/bin"
        )
        XCTAssertTrue(cmd.hasPrefix("cd -- \"$HOME/\"'dir with spaces/$(id)' && "))
        XCTAssertTrue(cmd.contains("PATH='/Users/y/.nvm/versions/node/v22.12.0/bin:/opt/homebrew/bin':\"$PATH\""))
        XCTAssertTrue(cmd.contains("SAFE_KEY='a'\\''b'"))
        XCTAssertFalse(cmd.contains("BAD;KEY"))
        XCTAssertTrue(cmd.hasSuffix(" </dev/null"))

        let ptyCmd = BotCLIInvocationBuilder.buildInteractivePTYCommand(
            engine: "agy",
            workingDirectory: "/srv/app",
            resumeSessionRef: "conv-7",
            resolvedBinary: "/Users/y/.local/bin/agy",
            initialPrompt: "继续修 'bug' $(id)"
        )
        XCTAssertFalse(ptyCmd.hasSuffix("</dev/null"))
        XCTAssertTrue(ptyCmd.contains("'/Users/y/.local/bin/agy'"))
        XCTAssertTrue(ptyCmd.contains("'--resume=conv-7'"))
        XCTAssertTrue(ptyCmd.contains("'--prompt-interactive=继续修 '\\''bug'\\'' $(id)'"))
    }

    // MARK: - Stream Parser Fixtures (All 5 CLIs)

    func testClaudeStreamJSONFixture() {
        var parser = BotCLIStreamParser(engine: "claude")
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"cl-sess-01","model":"claude-sonnet-4"}"#,
            #"{"type":"stream_event","session_id":"cl-sess-01","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}"#,
            #"{"type":"stream_event","session_id":"cl-sess-01","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"正在"}}}"#,
            #"{"type":"stream_event","session_id":"cl-sess-01","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"检查日志"}}}"#,
            #"{"type":"assistant","session_id":"cl-sess-01","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"curl -H 'Authorization: Bearer secret_abc123' https://x.test","description":"检查 API"}}]}}"#,
            #"{"type":"user","session_id":"cl-sess-01","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":"HTTP 200 OK sk-1234567890abcdef","is_error":false}]}}"#,
            #"{"type":"assistant","session_id":"cl-sess-01","message":{"role":"assistant","content":[{"type":"text","text":"服务健康，返回 200。"}]}}"#,
            #"{"type":"result","subtype":"success","is_error":false,"result":"服务健康，返回 200。","session_id":"cl-sess-01"}"#,
        ]
        let events = lines.flatMap { parser.parseLine($0) }
        XCTAssertEqual(events.first, .sessionStarted(ref: "cl-sess-01"))
        XCTAssertTrue(events.contains(.progressStep(title: "正在思考…")))
        XCTAssertTrue(events.contains(.assistantDelta(text: "正在")))
        XCTAssertTrue(events.contains(.assistantDelta(text: "检查日志")))

        let toolStart = events.first { if case .toolStarted = $0 { return true }; return false }
        if case .toolStarted(let name, let summary, let command) = toolStart {
            XCTAssertEqual(name, "Bash")
            XCTAssertEqual(summary, "检查 API")
            XCTAssertFalse(command?.contains("secret_abc123") ?? true)
        } else {
            XCTFail("Expected toolStarted event")
        }

        let toolDone = events.first { if case .toolFinished = $0 { return true }; return false }
        if case .toolFinished(let name, _, let excerpt, let isError) = toolDone {
            XCTAssertEqual(name, "Bash")
            XCTAssertFalse(isError)
            XCTAssertFalse(excerpt?.contains("sk-1234567890abcdef") ?? true)
        } else {
            XCTFail("Expected toolFinished event")
        }

        XCTAssertEqual(
            events.last,
            .completed(summary: "服务健康，返回 200。", exitCode: 0, cliSessionRef: "cl-sess-01")
        )
        // finish() does not duplicate terminal event.
        XCTAssertTrue(parser.finish(exitCode: 0).isEmpty)
    }

    func testCodexExecJSONLFixture() {
        var parser = BotCLIStreamParser(engine: "codex")
        let lines = [
            #"{"type":"thread.started","thread_id":"0199a1b2-codex"}"#,
            #"{"type":"turn.started"}"#,
            #"{"type":"item.started","item":{"id":"i1","type":"command_execution","command":"swift test --filter Bot","status":"in_progress"}}"#,
            #"{"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"swift test --filter Bot","aggregated_output":"Executed 12 tests, 0 failures","exit_code":0,"status":"completed"}}"#,
            #"{"type":"item.completed","item":{"id":"i2","type":"file_change","changes":[{"path":"Bot.swift","kind":"update"}],"status":"completed"}}"#,
            #"{"type":"item.completed","item":{"id":"i3","type":"agent_message","text":"全部 12 项测试通过。"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":100,"output_tokens":50}}"#,
        ]
        let events = lines.flatMap { parser.parseLine($0) }
        XCTAssertEqual(events[0], .sessionStarted(ref: "0199a1b2-codex"))
        XCTAssertTrue(events.contains(.toolStarted(name: "shell", summary: "swift test --filter Bot", command: "swift test --filter Bot")))
        XCTAssertTrue(events.contains(.toolFinished(name: "shell", exitCode: 0, excerpt: "Executed 12 tests, 0 failures", isError: false)))
        XCTAssertTrue(events.contains(.toolFinished(name: "edit", exitCode: nil, excerpt: "update Bot.swift", isError: false)))
        XCTAssertEqual(events.last, .completed(summary: "全部 12 项测试通过。", exitCode: 0, cliSessionRef: "0199a1b2-codex"))
    }

    func testGeminiOpenCodeAndAgyFixtures() {
        // Gemini stream-json
        var gParser = BotCLIStreamParser(engine: "gemini")
        let gEvents = [
            #"{"type":"init","session_id":"gem-100","model":"gemini-2.5-pro"}"#,
            #"{"type":"message","role":"user","content":"echo me"}"#,
            #"{"type":"message","role":"assistant","content":"分析完成","delta":true}"#,
            #"{"type":"tool_use","tool_name":"run_shell_command","tool_id":"gt1","parameters":{"command":"ls -la"}}"#,
            #"{"type":"tool_result","tool_id":"gt1","status":"success","output":"Package.swift"}"#,
            #"{"type":"result","status":"success"}"#,
        ].flatMap { gParser.parseLine($0) }
        XCTAssertEqual(gEvents.first, .sessionStarted(ref: "gem-100"))
        XCTAssertFalse(gEvents.contains(.assistantMessage(text: "echo me")))
        XCTAssertTrue(gEvents.contains(.assistantDelta(text: "分析完成")))
        XCTAssertTrue(gEvents.contains(.toolFinished(name: "run_shell_command", exitCode: nil, excerpt: "Package.swift", isError: false)))
        XCTAssertEqual(gEvents.last, .completed(summary: "分析完成", exitCode: 0, cliSessionRef: "gem-100"))

        // OpenCode single-shot completed tool_use emits both started & finished.
        var ocParser = BotCLIStreamParser(engine: "opencode")
        let ocEvents = [
            #"{"type":"step_start","sessionID":"ses_oc_1","part":{"type":"step-start","title":"Checking repo"}}"#,
            ###"{"type":"tool_use","sessionID":"ses_oc_1","part":{"type":"tool","tool":"bash","callID":"c1","state":{"status":"completed","title":"git status","input":{"command":"git status -sb"},"output":"## main","metadata":{"exit":0}}}}"###,
            #"{"type":"text","sessionID":"ses_oc_1","part":{"type":"text","text":"工作区干净。"}}"#,
            #"{"type":"step_finish","sessionID":"ses_oc_1","part":{"type":"step-finish","reason":"stop"}}"#,
        ].flatMap { ocParser.parseLine($0) }
        XCTAssertEqual(ocEvents.first, .sessionStarted(ref: "ses_oc_1"))
        XCTAssertTrue(ocEvents.contains(.toolStarted(name: "bash", summary: "git status", command: "git status -sb")))
        XCTAssertTrue(ocEvents.contains(.toolFinished(name: "bash", exitCode: 0, excerpt: "## main", isError: false)))
        XCTAssertEqual(ocEvents.last, .completed(summary: "工作区干净。", exitCode: 0, cliSessionRef: "ses_oc_1"))

        // agy stream-json with conversation_id + ACP JSON-RPC fallback.
        var agyParser = BotCLIStreamParser(engine: "agy")
        let agyEvents = [
            #"{"type":"init","conversation_id":"conv-agy-9"}"#,
            #"{"type":"message","role":"assistant","content":"已完成排查","delta":false}"#,
            #"{"type":"result","status":"success"}"#,
        ].flatMap { agyParser.parseLine($0) }
        XCTAssertEqual(agyEvents.first, .sessionStarted(ref: "conv-agy-9"))
        XCTAssertEqual(agyEvents.last, .completed(summary: "已完成排查", exitCode: 0, cliSessionRef: "conv-agy-9"))

        var acpParser = BotCLIStreamParser(engine: "agy")
        let acpEvents = [
            #"{"jsonrpc":"2.0","id":1,"result":{"sessionId":"acp-7"}}"#,
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-7","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello acp"}}}}"#,
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-7","update":{"sessionUpdate":"turn_completed"}}}"#,
        ].flatMap { acpParser.parseLine($0) }
        XCTAssertEqual(acpEvents.first, .sessionStarted(ref: "acp-7"))
        XCTAssertTrue(acpEvents.contains(.assistantDelta(text: "hello acp")))
        XCTAssertEqual(acpEvents.last, .completed(summary: "hello acp", exitCode: 0, cliSessionRef: "acp-7"))
    }

    func testQuotaDetectionDeduplicationAndHugeLineSafety() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        var parser = BotCLIStreamParser(engine: "claude")
        let banner = "You've hit your limit · resets in 2h 15m"
        let errEvents = parser.parseLine(banner, isStderr: true, now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(errEvents.count, 1)
        if case .quotaLimitHit(let engine, let resetMs, _) = errEvents[0] {
            XCTAssertEqual(engine, "claude")
            XCTAssertEqual(resetMs, 1_765_000_000_000 + (2 * 3600 + 15 * 60) * 1000)
        } else {
            XCTFail("Expected quotaLimitHit event")
        }

        // Same banner on finish() is deduplicated; emits only .failed.
        let finishEvents = parser.finish(exitCode: 1, stderrTail: banner, now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(finishEvents.count, 1)
        if case .failed(_, let code) = finishEvents[0] {
            XCTAssertEqual(code, 1)
        } else {
            XCTFail("Expected .failed event")
        }

        // Structured Claude rate_limit_event with unix-second resetsAt.
        var rlParser = BotCLIStreamParser(engine: "claude")
        let rlEvents = rlParser.parseLine(
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1765003600,"rateLimitType":"five_hour"}}"#
        )
        XCTAssertEqual(rlEvents, [.quotaLimitHit(engine: "claude", resetAtUnixMs: 1_765_003_600_000, message: "Rate limit hit (five_hour)")])

        // Oversized line (> 256 KiB) must be rejected before JSONSerialization without crashing.
        var hugeParser = BotCLIStreamParser(engine: "codex")
        let hugeLine = Data(repeating: UInt8(ascii: "a"), count: BotCLIStreamParser.maxLineBytes + 1024)
        let hugeEvents = hugeParser.parseLineData(hugeLine, isStderr: false)
        XCTAssertEqual(hugeEvents.count, 1)
        if case .progressStep(let title) = hugeEvents[0] {
            XCTAssertTrue(title.contains("256 KiB"))
        } else {
            XCTFail("Expected truncation progressStep")
        }
    }
}
