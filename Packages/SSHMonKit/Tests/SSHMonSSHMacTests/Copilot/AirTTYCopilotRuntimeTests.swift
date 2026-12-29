#if os(macOS)
import Foundation
import SSHMonCore
import SSHMonShared
import Testing
@testable import SSHMonSSHMac

@Suite("AirTTY Soul Copilot macOS Runtime & Host Context")
struct AirTTYCopilotRuntimeTests {
    @Test("ModelLocator validates GGUF magic header and enforces MAS sandbox policy")
    func modelLocatorValidatesGGUFMagicAndMASPolicy() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let badFile = tempDir.appendingPathComponent("airtty-copilot-fast-v3-r006-Q4_K_M.gguf")
        try Data("NOTG".utf8).write(to: badFile)
        #expect(!AirTTYCopilotModelLocator.isValidGGUFFile(at: badFile).valid)

        let isolatedRoot = AirTTYDataRoot.memory()
        let directInv = AirTTYCopilotModelLocator.discover(
            dataRoot: isolatedRoot,
            sandboxPolicy: .directSubprocessAllowed,
            customModelDirectory: tempDir.path,
            customServerPath: "/usr/bin/true"
        )
        #expect(directInv.fastModel == nil)
        #expect(directInv.smartModel == nil)

        let masInv = AirTTYCopilotModelLocator.discover(
            dataRoot: isolatedRoot,
            sandboxPolicy: .appStoreSandboxRestricted,
            customModelDirectory: AirTTYCopilotModelLocator.defaultLocalModelDirectory,
            customServerPath: "/usr/bin/true"
        )
        #expect(masInv.availability == .masSandboxRestricted)
        #expect(masInv.serverBinaryURL == nil)
    }

    @Test("Service-owned startup survives first caller cancel, and last-waiter cancel stays tracked until reaped")
    func sharedStartupSurvivesFirstCallerCancelAndAwaitsRetiringWorkerBarrier() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-proc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeGGUF = tempDir.appendingPathComponent("airtty-copilot-fast-v3-r006-Q4_K_M.gguf")
        FileManager.default.createFile(atPath: fakeGGUF.path, contents: Data("GGUF".utf8))
        let fh = try FileHandle(forWritingTo: fakeGGUF)
        try fh.truncate(atOffset: 17 * 1_048_576)
        try fh.close()

        // Python stub server that delays 350ms before binding `--port`, and sleeps 120ms on SIGTERM to test reaping barriers!
        let pyServer = tempDir.appendingPathComponent("delayed-llama-server.py")
        let pyCode = """
        #!/usr/bin/env python3
        import json, signal, sys, time
        from http.server import BaseHTTPRequestHandler, HTTPServer
        def on_term(signum, frame):
            time.sleep(0.12)
            sys.exit(0)
        signal.signal(signal.SIGTERM, on_term)
        port = int(sys.argv[sys.argv.index("--port") + 1])
        time.sleep(0.35)
        class H(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(n)
                self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
                self.wfile.write(json.dumps({"content": "git status -sb[end]"}).encode())
        HTTPServer(("127.0.0.1", port), H).serve_forever()
        """
        try pyCode.write(to: pyServer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyServer.path)

        let service = AirTTYLocalLlamaServerService(
            dataRoot: AirTTYDataRoot.memory(),
            sandboxPolicy: .directSubprocessAllowed,
            customModelDirectory: tempDir.path,
            customServerPath: pyServer.path,
            startupReadyTimeout: .seconds(10)
        )

        // 1. Caller A cancels while Caller B continues waiting -> Caller B succeeds!
        let callerA = Task { try await service.complete(.init(task: .complete, prompt: "A")) }
        try await Task.sleep(for: .milliseconds(40))
        let callerB = Task { try await service.complete(.init(task: .complete, prompt: "B")) }
        try await Task.sleep(for: .milliseconds(60))

        callerA.cancel()
        await #expect(throws: (any Error).self) { _ = try await callerA.value }
        let resultB = try await callerB.value
        #expect(resultB.content == "git status -sb")
        #expect(await service.trackedSubprocessCountForTesting == 1)

        // 2. R4 #5: Concurrent request arriving WHILE `shutdownAll()` is mid-`await` inside 120ms SIGTERM teardown
        // MUST hit `retiringTasksByModelPath` barrier, wait for old server exit, and start a single fresh server!
        let shutdownInFlight = Task { await service.shutdownAll() }
        try await Task.sleep(for: .milliseconds(25))
        let callerDuringShutdown = Task { try await service.complete(.init(task: .complete, prompt: "reentrant")) }
        await shutdownInFlight.value
        let reentrantRes = try await callerDuringShutdown.value
        #expect(reentrantRes.content == "git status -sb")
        #expect(await service.trackedSubprocessCountForTesting == 1)
        #expect(await service.peakTrackedSubprocessCountForTesting == 1)

        await service.shutdownAll()
        #expect(await service.trackedSubprocessCountForTesting == 0)

        // 3. R3 #5: Sole/last waiter cancels mid-startup, followed IMMEDIATELY by `shutdownAll()`:
        // `shutdownAll()` MUST await the retiring worker's 120ms SIGTERM teardown and return with 0 live PIDs!
        let soleCaller = Task { try await service.complete(.init(task: .complete, prompt: "C")) }
        try await Task.sleep(for: .milliseconds(80))
        soleCaller.cancel()
        await #expect(throws: (any Error).self) { _ = try await soleCaller.value }
        await service.shutdownAll()
        #expect(await service.trackedSubprocessCountForTesting == 0)
    }

    @Test("HostContextProbe discovers POSIX base utilities without polluting <|airtty:v1|> [caps]")
    func hostContextProbeProfiles() throws {
        let repoDir = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-git-\(UUID().uuidString)", isDirectory: true)
        let headsDir = repoDir.appendingPathComponent(".git/refs/heads", isDirectory: true)
        try FileManager.default.createDirectory(at: headsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoDir) }

        try "ref: refs/heads/feat/macos-soul-copilot\n".write(
            to: repoDir.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8
        )
        try "0000\n".write(to: headsDir.appendingPathComponent("main"), atomically: true, encoding: .utf8)
        try "cfg\n".write(to: repoDir.appendingPathComponent("app.conf"), atomically: true, encoding: .utf8)

        let local = AirTTYCopilotHostContextProbe.buildLocalMacProfile(workingDirectory: repoDir.path)
        #expect(local.osName == "macos")
        #expect(local.userland == .bsd)
        #expect(local.bins.contains("ls"))
        #expect(local.bins.contains("cat"))
        #expect(!AirTTYCopilotGuards.clientShouldSkipComplete(text: "ls -", host: local).skip)

        let alpine = AirTTYCopilotHostContextProbe.buildRemoteProfile(
            username: "root",
            hostInfo: LinuxHostInfo(hostname: "edge-1", operatingSystem: "Alpine Linux v3.20", kernel: "6.6.0-aarch64", coreCount: 4),
            workingDirectory: "/etc/nginx"
        )
        #expect(alpine.osName == "alpine")
        #expect(alpine.userland == .busybox)
        #expect(alpine.bins.contains("apk"))
        #expect(alpine.bins.contains("ls"))
    }

    private static var hasLocalV3ModelsAndLlamaServer: Bool {
        let inv = AirTTYCopilotModelLocator.discover(
            dataRoot: AirTTYDataRoot.memory(),
            sandboxPolicy: .directSubprocessAllowed,
            customModelDirectory: AirTTYCopilotModelLocator.defaultLocalModelDirectory
        )
        return inv.availability == .ready && inv.fastModel != nil && inv.smartModel != nil
    }

    @Test(
        "Live v3 GGUF loopback inference serves fast complete and smart macOS BSD nl2cmd cleanly",
        .enabled(if: Self.hasLocalV3ModelsAndLlamaServer)
    )
    func liveV3GGUFLoopbackInference() async throws {
        let service = AirTTYLocalLlamaServerService(
            dataRoot: AirTTYDataRoot.memory(),
            sandboxPolicy: .directSubprocessAllowed,
            customModelDirectory: AirTTYCopilotModelLocator.defaultLocalModelDirectory
        )
        defer { Task { await service.shutdownAll() } }

        let inv = await service.inventory()
        #expect(inv.availability == .ready)
        #expect(inv.fastModel?.quantization == "Q4_K_M")
        #expect(inv.smartModel?.quantization == "Q8_0")

        let host = AirTTYCopilotHostProfile(
            osName: "macos", osVersion: "15.4", arch: "arm64", shellName: "zsh", shellVersion: "5.9",
            packageManager: "brew", initSystem: "launchd", userland: .bsd, user: "alice", hasSudo: true,
            bins: ["lsof", "netstat", "vim", "git", "curl", "sed", "du", "stat", "date", "grep", "ls", "cat"],
            cwd: "/Users/alice/airtty", gitRepo: "airtty", gitBranch: "main", gitBranches: ["main", "release/2.0"]
        )

        let completePrompt = AirTTYCopilotPacket.render(task: .complete, host: host, text: "git switch rel")
        let fastRes = try await service.complete(.init(task: .complete, prompt: completePrompt))
        #expect(fastRes.tierUsed == .fast)
        #expect(AirTTYCopilotGuards.extractCompleteSuffix(prefix: "git switch rel", prediction: fastRes.content) == "ease/2.0")

        let nlPrompt = AirTTYCopilotPacket.render(task: .nl2cmd, host: host, text: "查看本机正在监听的 TCP 端口")
        let smartRes = try await service.complete(.init(task: .nl2cmd, prompt: nlPrompt))
        #expect(smartRes.tierUsed == .smart)
        let cmd = try #require(AirTTYCopilotGuards.parseNL2CmdResponse(smartRes.content))
        #expect(cmd.contains("lsof"))
        #expect(!cmd.contains("ss -"))

        await service.shutdownAll()
    }
}
#endif
