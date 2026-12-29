import Darwin
import Foundation
import Testing
@testable import SSHMonCore

@Suite("AirTTY Soul Copilot Packet, Sanitizer, Guards & Memory")
struct AirTTYCopilotCoreTests {
    private func sampleMacHost() -> AirTTYCopilotHostProfile {
        AirTTYCopilotHostProfile(
            osName: "macos",
            osVersion: "15.4",
            arch: "arm64",
            shellName: "zsh",
            shellVersion: "5.9",
            packageManager: "brew",
            initSystem: "launchd",
            userland: .bsd,
            user: "alice",
            hasSudo: true,
            bins: ["lsof", "netstat", "vim", "git", "python3", "curl", "sed", "du", "stat", "date", "grep"],
            cwd: "/Users/alice/airtty",
            gitRepo: "airtty",
            gitBranch: "main",
            gitBranches: ["main", "feat/macos-soul-copilot", "release/2.0"],
            filesByDir: [
                "/Users/alice/airtty": [
                    "cfg.txt", "README.md", "my report.log", "report;id",
                    "$(whoami).log", "bad\"\u{0301};id", "note ",
                ],
                "/var/log/nginx": ["error.log", "access.log"],
            ],
            history: ["git pull --rebase origin main"]
        )
    }

    @Test("Two-zone <|airtty:v1|> packet shares Zone-1 prefix, scalar-escapes combining quotes & trailing spaces, and runs <1ms")
    func twoZonePrefixStabilityScalarQuotingAndSubMillisecondLatency() throws {
        let host = sampleMacHost()
        let memory = ["prefers git pull --rebase"]
        let recent = [AirTTYCopilotRecentBlock(blockID: 7, command: "git status", exitCode: 0, output: "On branch main\nnothing to commit")]

        let pComplete = AirTTYCopilotPacket.render(task: .complete, host: host, text: "git checkout rel", memory: memory, recent: recent)
        let pRisk = AirTTYCopilotPacket.render(task: .risk, host: host, text: "rm -rf /Users/alice/airtty/tmp", memory: memory, recent: recent)
        let pExplain = AirTTYCopilotPacket.render(task: .explain, host: host, text: "sed: 1: invalid command code a", memory: memory, recent: recent)

        #expect(AirTTYCopilotPacket.splitPrefixAndSuffix(pComplete).prefix == AirTTYCopilotPacket.splitPrefixAndSuffix(pRisk).prefix)
        #expect(AirTTYCopilotPacket.splitPrefixAndSuffix(pRisk).prefix == AirTTYCopilotPacket.splitPrefixAndSuffix(pExplain).prefix)

        // R3 #3 + R4 #3: Scalar-level quoting escapes `;`, spaces, `$()`, `"`+combining mark (`"\u{0301}`), and preserves trailing `\ `!
        let semiPred = AirTTYCopilotPacket.deterministicBestCompletion(host: host, text: "cat rep")
        #expect(semiPred == #"cat report\;id"#)
        #expect(AirTTYCopilotPacket.posixSplitTokens(semiPred ?? "") == ["cat", "report;id"])

        let combQuotePred = AirTTYCopilotPacket.deterministicBestCompletion(host: host, text: "cat \"bad")
        #expect(combQuotePred == "cat \"bad\\\"\u{0301};id\"")
        #expect(AirTTYCopilotPacket.posixSplitTokens(combQuotePred ?? "") == ["cat", "bad\"\u{0301};id"])

        let trailingSpacePred = AirTTYCopilotPacket.deterministicBestCompletion(host: host, text: "cat no")
        #expect(trailingSpacePred == #"cat note\ "#)
        #expect(AirTTYCopilotGuards.extractCompleteSuffix(prefix: "cat no", prediction: trailingSpacePred ?? "") == #"te\ "#)
        // R5 #3 + R6 #2 + R7 #2 + R8 #1/#2: Full `stage -> unexecuted / nil / failed / edited / succeeded` lifecycle!
        #expect(AirTTYCopilotGuards.extractCompleteSuffix(prefix: #"cat note\"#, prediction: #"cat note\ "#) == " ")
        let replaySession = UUID()
        let replayStore = AirTTYCopilotMemoryStore(persistenceDirectory: nil)

        // (a) R8 #1: Suffix-only completion onto a screen-rendered prefix (`"cat 'a       b"` from ZLE `"cat 'a\tb"`)
        // is NEVER staged; when `.terminalScreenSnapshot` `"cat 'a       beta'"` finishes with `exitCode: 0`, `commandHistory` stays empty!
        replayStore.recordCompletedBlock(
            hostScope: "local", sessionID: replaySession,
            block: .init(blockID: 100, command: "cat 'a       beta'", exitCode: 0, output: ""),
            provenance: .terminalScreenSnapshot
        )
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)

        // (b) R8 #2: Staging full command into proven-empty `blockID` does NOT enter `commandHistory` or `habits` while unexecuted,
        // nor when `exitCode: nil` (unknown), nor when `exitCode: 1` (failed), nor when user edits buffer (`observedEditGeneration` != `expectedEditGeneration`)!
        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 101, expectedEditGeneration: 1, command: "git switch unexecuted")
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)
        #expect(replayStore.persistedHabitCount == 0)

        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 102, expectedEditGeneration: 2, command: "git switch unknown-exit")
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 102, command: "git switch unknown-exit", exitCode: nil, output: ""), observedEditGeneration: 2)
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)
        #expect(replayStore.persistedHabitCount == 0)

        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 103, expectedEditGeneration: 3, command: "git switch nonexistent")
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 103, command: "git switch nonexistent", exitCode: 1, output: "fatal: invalid reference"), observedEditGeneration: 3)
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)
        #expect(replayStore.persistedHabitCount == 0)

        // User pressed Backspace after "填入终端" (`observedEditGeneration: 5 != expectedEditGeneration: 4`), deleting `\u{00A0}` before Enter:
        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 104, expectedEditGeneration: 4, command: "cat note\u{00A0}")
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 104, command: "cat note", exitCode: 0, output: ""), observedEditGeneration: 5)
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)

        // R9 §5.1 / §7 #4: Missing edit proof (`observedEditGeneration: nil`) MUST NEVER promote pending lossless command!
        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 105, expectedEditGeneration: 6, command: "cat note\u{00A0}")
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 105, command: "cat note", exitCode: 0, output: ""), observedEditGeneration: nil)
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)

        // R9 P1 #1 / §7 #1: `clearAll()` MUST purge staged pending commands so subsequent `exitCode: 0` completion NEVER resurrects NBSP command!
        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 106, expectedEditGeneration: 7, command: "cat note\u{00A0}")
        try replayStore.clearAll()
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 106, command: "cat note", exitCode: 0, output: ""), observedEditGeneration: 7)
        #expect(replayStore.commandHistory(forHostScope: "local").isEmpty)

        // (c) Untouched staged commands completing with explicit `exitCode: 0` promote exact lossless `"cat note\ "` and `"cat note\u{00A0}"`!
        replayStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 1, expectedEditGeneration: 10, command: #"cat note\ "#)
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 1, command: #"cat note\"#, exitCode: 0, output: ""), observedEditGeneration: 10)
        let long181 = "echo " + String(repeating: "a", count: 174) + #"\ "#
        #expect(long181.count == 181)
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 2, command: long181, exitCode: 0, output: ""), provenance: .losslessVerified)
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 3, command: "cat nonexist_typo", exitCode: 1, output: "No such file"), provenance: .losslessVerified)
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 4, command: "curl -H 'Authorization: Bearer secret123456' https://example.invalid", exitCode: 0, output: ""), provenance: .losslessVerified)
        // R8 §5: Strict UTF-8 identity at `admitStrictLosslessCommand` rejects non-canonical `"cat b \n"` & `"cat b\t"` without mutating to `"cat b"`.
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 40, command: "cat b \n", exitCode: 0, output: ""), provenance: .losslessVerified)
        replayStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 41, command: "cat b\t", exitCode: 0, output: ""), provenance: .losslessVerified)
        #expect(!replayStore.commandHistory(forHostScope: "local").contains("cat b"))
        #expect(!replayStore.commandHistory(forHostScope: "local").contains(#"cat note\"#))
        #expect(replayStore.commandHistory(forHostScope: "local").contains(long181))
        var replayHost = host; replayHost.history = replayStore.commandHistory(forHostScope: "local")
        let replayed = AirTTYCopilotPacket.deterministicBestCompletion(
            host: replayHost, text: "cat no", recent: replayStore.recentBlocks(forHostScope: "local")
        )
        #expect(replayed == #"cat note\ "#)
        #expect(AirTTYCopilotPacket.deterministicBestCompletion(host: replayHost, text: "curl -H", recent: replayStore.recentBlocks(forHostScope: "local")) == nil)
        #expect(AirTTYCopilotPacket.posixSplitTokens(replayed ?? "") == ["cat", "note "])

        // R7 #2 + R8 #2: Staged `"cat note\u{00A0}"` + untouched `exitCode: 0` screen snapshot `"cat note"` promotes `"cat note\u{00A0}"`!
        let nbspStore = AirTTYCopilotMemoryStore(persistenceDirectory: nil)
        nbspStore.stagePendingLosslessCommand(hostScope: "local", sessionID: replaySession, blockID: 5, expectedEditGeneration: 1, command: "cat note\u{00A0}")
        nbspStore.recordCompletedBlock(hostScope: "local", sessionID: replaySession, block: .init(blockID: 5, command: "cat note", exitCode: 0, output: ""), observedEditGeneration: 1)
        #expect(nbspStore.commandHistory(forHostScope: "local") == ["cat note\u{00A0}"])
        var nbspHost = host; nbspHost.history = nbspStore.commandHistory(forHostScope: "local")
        #expect(AirTTYCopilotPacket.deterministicBestCompletion(host: nbspHost, text: "cat no", recent: nbspStore.recentBlocks(forHostScope: "local")) == "cat note\u{00A0}")
        var dirtyHost = host; dirtyHost.history = ["cat b\n ", "cat b \n"]
        let dirtyRecent = [AirTTYCopilotRecentBlock(blockID: 6, command: "cat b\n ", exitCode: 0, output: "")]
        #expect(AirTTYCopilotPacket.computeCompleteCandidates(host: dirtyHost, text: "cat ", recent: dirtyRecent).contains("cat b") == false)

        // R3 #10: Verify deterministic completion + risk floor executes in <1ms average per call.
        let iterations = 100
        let start = ContinuousClock.now
        for _ in 0..<iterations {
            _ = AirTTYCopilotPacket.deterministicBestCompletion(host: host, text: "git switch rel", memory: memory, recent: recent)
            _ = AirTTYCopilotGuards.deterministicRiskFloor(command: "rm -r -f /etc", host: host)
        }
        let elapsed = start.duration(to: .now)
        let avgMs = (Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15) / Double(iterations)
        #expect(avgMs < 1.0)
    }

    @Test("Sanitizer redacts credentials, leftmost prompt parser ignores echo %, and strict int action schema rejects 1.9")
    func sanitizerPromptParsingAndStrictIntegerActionSchema() {
        let dirty = """
        \u{001B}[31mexport OPENAI_API_KEY=sk-proj-ExampleOnly1234567890\u{001B}[0m
        redis-cli -a ExampleOnly123 PING
        mysql -uapp -pExampleOnly123 -e 'SELECT 1'
        curl -ualice:ExampleOnly123 https://example.invalid
        postgres://admin:s3cr3tPass@db.internal:5432/prod
        """
        let clean = AirTTYCopilotSanitizer.sanitizeText(dirty)
        #expect(!clean.contains("sk-proj-") && !clean.contains("ExampleOnly123") && !clean.contains("s3cr3tPass"))

        let echoPercent = AirTTYCopilotSanitizer.parsePromptEditLine(rawCursorPrefix: "user@host:~$ touch marker; echo % ")
        #expect(echoPercent.recognizedPrompt && echoPercent.fullInput == "touch marker; echo % ")

        // R4 #6B + R5 #6B: Lossless integer parsing rejects `1.9` and `1.0000000000000001`, and keeps `9007199254740993` exact!
        let schemas: [AirTTYCopilotActionSchema] = [
            .init(name: "memory.forget_last", params: [.init("count", "int")], confirm: true, descriptionText: ""),
        ]
        #expect(AirTTYCopilotGuards.parseActionResponse(#"{"action":"memory.forget_last","params":{"count":1.9},"confirm":true}"#, allowedSchemas: schemas) == nil)
        #expect(AirTTYCopilotGuards.parseActionResponse(#"{"action":"memory.forget_last","params":{"count":1.0000000000000001},"confirm":true}"#, allowedSchemas: schemas) == nil)
        #expect(AirTTYCopilotGuards.parseActionResponse(#"{"action":"memory.forget_last","params":{"count":9007199254740993},"confirm":true}"#, allowedSchemas: schemas)?.params["count"] == .int(9007199254740993))
        #expect(AirTTYCopilotGuards.parseActionResponse(#"{"action":"memory.forget_last","params":{"count":2},"confirm":true}"#, allowedSchemas: schemas)?.params["count"] == .int(2))
    }

    @Test("UnicodeScalar-level closed read-only grammar blocks combining-mark redirection, NUL bytes, lsof -iunknown, and systemctl status *")
    func scalarClosedReadonlyGrammarAndCanonicalCommandParity() {
        let host = sampleMacHost()
        #expect(AirTTYCopilotGuards.canonicalSingleLineCommand("git diff \0--output=report.txt") == nil)
        #expect(AirTTYCopilotGuards.canonicalSingleLineCommand("ls\r\nwhoami") == nil)

        // R2 #3 + R3 #1 + R4 #1 + R5 #1 + R6 #1 + R7 #1 counterexamples MUST ALL be rejected:
        #expect(AirTTYCopilotGuards.canonicalSingleLineCommand("ls\tappinfo") == nil)
        #expect(AirTTYCopilotGuards.validateSingleLineFragment("\t-la") == nil)
        let rejected = [
            "ls\tappinfo",
            "ls\t-la",
            "ls\tof -l",
            "ls\\\t",
            "ls\u{7F}",
            "ls\u{009B}2J",
            "ls #comment",
            "rg -r -- --version",
            "rg -iA invalid pattern",
            "lsof -u -iunknown",
            "du -sd -- /tmp",
            "df -hT -- /tmp",
            "netstat -anp --",
            "netstat -p tcp",
            "uname -- -x",
            "free -- -s",
            "id -- -x",
            "which -- -x",
            "rg pattern\u{00A0}-- --version",
            "ls |",
            "| ls",
            "lsof -p -iunknown",
            "head -n notanumber cfg.txt",
            "ls >\u{0301}report",
            "git diff \0--output=report.txt",
            "lsof -iunknown",
            "systemctl status *",
            "cat /dev/null | uniq - report.txt",
            "systemctl stop nginx status",
            "./ls",
            "git diff --output=report.txt",
            "git branch -f release HEAD",
            #"ls "$(rm -r -f ./cache)""#,
            "ls & rm -rf ./cache",
        ]
        for cmd in rejected {
            #expect(!AirTTYCopilotGuards.isStrictlyReadonlyCommand(cmd), "Expected \(cmd) to be rejected")
            let unconfirmed = AirTTYCopilotGuards.parseRiskResponse("<none>", command: cmd, host: host)
            #expect(!unconfirmed.allowsAutoExecution, "Expected \(cmd) to block auto-execution")
        }

        #expect(AirTTYCopilotGuards.isStrictlyReadonlyCommand("lsof -nP -iTCP:8080 -sTCP:LISTEN"))
        #expect(AirTTYCopilotGuards.isStrictlyReadonlyCommand("systemctl status nginx --no-pager"))
        #expect(AirTTYCopilotGuards.isStrictlyReadonlyCommand("git branch -a"))
    }

    @Test("MemoryStore supports R3 V2 backward compat, write-protects corrupt V2, preserves tombstone when V1 delete fails, and scopes sessionID")
    func memoryStoreCompatibilityWriteProtectionTombstoneAndSessionScope() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-mem-\(UUID().uuidString)", isDirectory: true)
        let copilotDir = tempDir.appendingPathComponent("copilot", isDirectory: true)
        try FileManager.default.createDirectory(at: copilotDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyV1 = copilotDir.appendingPathComponent("memory-v1.json")
        let habitsV2 = copilotDir.appendingPathComponent("habits-v2.json")

        // 1. R4 #8A: R3-format `habits-v2.json` (no `migratedLegacyV1`, no `eventSequences`) decodes without data loss!
        let r3V2 = """
        {"version":2,"nextSequence":4,"habits":[{"id":"\(UUID().uuidString)","hostScope":"host-a","kind":"gitSwitch","count":3,"sequence":3,"updatedAt":0}]}
        """
        try r3V2.write(to: habitsV2, atomically: true, encoding: .utf8)
        let compatStore = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(compatStore.lastPersistenceError == nil)
        #expect(compatStore.persistedHabitCount == 1)
        try compatStore.clearAll()

        // 2. R4 #8A: Corrupt `habits-v2.json` enters write-protection (never clobbered by subsequent habit writes).
        try "{corrupt_v2_payload".write(to: habitsV2, atomically: true, encoding: .utf8)
        let protectedStore = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(protectedStore.lastPersistenceError != nil)
        protectedStore.recordCompletedBlock(hostScope: "host-a", sessionID: UUID(), block: .init(blockID: 1, command: "git switch main", exitCode: 0, output: ""))
        #expect(try String(contentsOf: habitsV2, encoding: .utf8) == "{corrupt_v2_payload")
        try protectedStore.clearAll()

        // 3. R4 #8B: Unremovable `memory-v1.json` (`UF_IMMUTABLE`) keeps `migratedLegacyV1: true` tombstone after `forgetLast`!
        let validLegacy = #"{"entries":[{"hostScope":"host-a","command":"git switch main","count":1}]}"#
        try validLegacy.write(to: legacyV1, atomically: true, encoding: .utf8)
        #expect(Darwin.chflags(legacyV1.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = Darwin.chflags(legacyV1.path, 0) }

        let migStore = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(migStore.persistedHabitCount == 1)
        #expect(migStore.lastPersistenceError != nil)
        // Normal V2 write MUST NOT clear the unresolved legacy cleanup error:
        migStore.recordCompletedBlock(hostScope: "host-a", sessionID: UUID(), block: .init(blockID: 1, command: "pnpm test", exitCode: 0, output: ""))
        #expect(migStore.lastPersistenceError != nil)
        // Forget ALL habits while `memory-v1.json` is still on disk -> tombstone preserved so restart does NOT resurrect!
        _ = try migStore.forgetLast(count: 10)
        #expect(migStore.persistedHabitCount == 0)

        let restartedStore = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(restartedStore.persistedHabitCount == 0)
        // R5 #8: `clearAll()` while `memory-v1.json` is still `UF_IMMUTABLE` throws, preserves tombstone, and does NOT resurrect on restart!
        #expect(throws: (any Error).self) { try restartedStore.clearAll() }
        let restartedAfterFailedClear = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(restartedAfterFailedClear.persistedHabitCount == 0)
        _ = Darwin.chflags(legacyV1.path, 0)
        try restartedAfterFailedClear.clearAll()
        #expect(!FileManager.default.fileExists(atPath: legacyV1.path))
        #expect(!FileManager.default.fileExists(atPath: habitsV2.path))

        // 3b. R6 #4: Initial migration write fails (`copilotDir` temporarily `0o500`), then becomes writable (`0o700`)
        // while `memory-v1.json` is `UF_IMMUTABLE`: `clearAll()` MUST establish `migratedLegacyV1 = true` tombstone!
        try validLegacy.write(to: legacyV1, atomically: true, encoding: .utf8)
        #expect(Darwin.chflags(legacyV1.path, UInt32(UF_IMMUTABLE)) == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: copilotDir.path)
        let failedInitStore = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copilotDir.path)
        #expect(throws: (any Error).self) { try failedInitStore.clearAll() }
        let afterFailedInitClear = AirTTYCopilotMemoryStore(persistenceDirectory: tempDir)
        #expect(afterFailedInitClear.persistedHabitCount == 0)
        _ = Darwin.chflags(legacyV1.path, 0)
        try afterFailedInitClear.clearAll()

        // 4. R4 #6A + R5 #6A + R6 #3 + R7 #3: Durable `(sessionID, blockID)` identity & explicit `exitCode: nil` rejection!
        let s1 = UUID(), s2 = UUID()
        let sessionStore = AirTTYCopilotMemoryStore(persistenceDirectory: nil)
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: 1, command: "ls -la", exitCode: 0, output: ""), provenance: .losslessVerified)
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: 2, command: "pwd", exitCode: 0, output: ""), provenance: .losslessVerified)
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s2, block: .init(blockID: 1, command: "cat test", exitCode: 0, output: ""), provenance: .losslessVerified)
        // R7 #3: Implicit OSC 133 completion (`exitCode == nil`) MUST NEVER enter `commandHistory` or increment habits!
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: 99, command: "git switch nonexistent", exitCode: nil, output: ""), provenance: .losslessVerified)
        #expect(sessionStore.persistedHabitCount == 0)
        #expect(!sessionStore.commandHistory(forHostScope: "host-a").contains("git switch nonexistent"))
        #expect(sessionStore.totalEntryCount == 4)
        #expect(sessionStore.commandHistory(forHostScope: "host-a") == ["cat test", "pwd", "ls -la"])
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: 3, command: "git switch main", exitCode: 0, output: ""))
        for bid in UInt64(10)..<UInt64(45) {
            sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: bid, command: "pwd", exitCode: 0, output: ""))
        }
        // Re-updating `blockID: 3` after 35 intervening `pwd` blocks MUST revoke original `blockID: 3` habit sequence!
        sessionStore.recordCompletedBlock(hostScope: "host-a", sessionID: s1, block: .init(blockID: 3, command: "git switch main", exitCode: 0, output: "late"))
        _ = try sessionStore.forgetLast(count: 1, hostScope: "host-a")
        #expect(sessionStore.persistedHabitCount == 0)
    }
}
