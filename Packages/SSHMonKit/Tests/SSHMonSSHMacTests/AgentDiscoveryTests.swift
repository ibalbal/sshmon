#if os(macOS)
import Foundation
import SSHMonCore
import XCTest
@testable import SSHMonSSHMac

final class AgentDiscoveryTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-discovery-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeExecutable(at url: URL, content: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testEnrichedPATHPrecedenceDedupAndSemverOrdering() throws {
        let home = try makeTempDir()
        for ver in ["v18.19.1", "v20.9.0", "v22.2.0", "v22.12.0"] {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".nvm/versions/node/\(ver)/bin"),
                withIntermediateDirectories: true
            )
        }
        for ver in ["v18.0.0", "v22.7.0", "v20.10.0"] {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".fnm/node-versions/\(ver)/installation/bin"),
                withIntermediateDirectories: true
            )
        }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Application Support/fnm/node-versions/v23.0.1/installation/bin"),
            withIntermediateDirectories: true
        )

        let path = LocalAgentDiscovery.enrichedPATH(
            basePATH: "/custom/bin:/usr/bin:/opt/homebrew/bin:/usr/bin",
            homeDirectory: home,
            includeLoginShellFallback: false
        )
        let parts = path.split(separator: ":").map(String.init)
        XCTAssertEqual(Array(parts.prefix(3)), ["/custom/bin", "/usr/bin", "/opt/homebrew/bin"])
        XCTAssertEqual(parts.count, Set(parts).count, "Duplicate PATH entries detected: \(parts)")

        func idx(_ rel: String) -> Int? {
            parts.firstIndex(of: home.appendingPathComponent(rel).path)
        }
        let i2212 = try XCTUnwrap(idx(".nvm/versions/node/v22.12.0/bin"))
        let i222 = try XCTUnwrap(idx(".nvm/versions/node/v22.2.0/bin"))
        let i209 = try XCTUnwrap(idx(".nvm/versions/node/v20.9.0/bin"))
        let i1819 = try XCTUnwrap(idx(".nvm/versions/node/v18.19.1/bin"))
        XCTAssertTrue(i2212 < i222 && i222 < i209 && i209 < i1819)

        let f227 = try XCTUnwrap(idx(".fnm/node-versions/v22.7.0/installation/bin"))
        let f2010 = try XCTUnwrap(idx(".fnm/node-versions/v20.10.0/installation/bin"))
        let f180 = try XCTUnwrap(idx(".fnm/node-versions/v18.0.0/installation/bin"))
        XCTAssertTrue(f227 < f2010 && f2010 < f180)
        XCTAssertNotNil(idx("Library/Application Support/fnm/node-versions/v23.0.1/installation/bin"))

        // NVM alias/default promotes targeted version cleanly without duplicates.
        let aliasDir = home.appendingPathComponent(".nvm/alias")
        try FileManager.default.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        try Data("20.9.0\n".utf8).write(to: aliasDir.appendingPathComponent("default"))
        let aliasedParts = LocalAgentDiscovery.enrichedPATH(
            basePATH: "/usr/bin:/bin",
            homeDirectory: home
        ).split(separator: ":").map(String.init)
        let a209 = try XCTUnwrap(aliasedParts.firstIndex(of: home.appendingPathComponent(".nvm/versions/node/v20.9.0/bin").path))
        let a2212 = try XCTUnwrap(aliasedParts.firstIndex(of: home.appendingPathComponent(".nvm/versions/node/v22.12.0/bin").path))
        XCTAssertLessThan(a209, a2212)
        XCTAssertEqual(aliasedParts.count, Set(aliasedParts).count)
    }

    func testResolveBinaryRejectsDirsNonExecAndBrokenSymlinks() throws {
        let home = try makeTempDir()
        let localBin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: localBin.appendingPathComponent("dirtool"), withIntermediateDirectories: true)

        let nonExec = localBin.appendingPathComponent("noexectool")
        try Data("hi".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

        let brokenLink = localBin.appendingPathComponent("brokentool")
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "/nonexistent/missing")

        let realBin = home.appendingPathComponent("opt/realtool")
        try writeExecutable(at: realBin, content: "#!/bin/sh\necho 1.0.0\n")
        let validLink = localBin.appendingPathComponent("validtool")
        try FileManager.default.createSymbolicLink(atPath: validLink.path, withDestinationPath: realBin.path)

        let stripped = "/usr/bin:/bin:/usr/sbin:/sbin"
        XCTAssertNil(LocalAgentDiscovery.resolveBinary("dirtool", basePATH: stripped, homeDirectory: home))
        XCTAssertNil(LocalAgentDiscovery.resolveBinary("noexectool", basePATH: stripped, homeDirectory: home))
        XCTAssertNil(LocalAgentDiscovery.resolveBinary("brokentool", basePATH: stripped, homeDirectory: home))
        XCTAssertNil(LocalAgentDiscovery.resolveBinary("", basePATH: stripped, homeDirectory: home))
        XCTAssertNil(LocalAgentDiscovery.resolveBinary("bad\u{0}bin", basePATH: stripped, homeDirectory: home))
        XCTAssertEqual(
            LocalAgentDiscovery.resolveBinary("validtool", basePATH: stripped, homeDirectory: home),
            validLink.path
        )
    }

    func testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs() async throws {
        let home = try makeTempDir()
        let nvm22 = home.appendingPathComponent(".nvm/versions/node/v22.12.0/bin")
        let nvm20 = home.appendingPathComponent(".nvm/versions/node/v20.9.0/bin")
        let overrideBin = home.appendingPathComponent("override-bin")

        // Fake node + #!/usr/bin/env node claude in v22.12.0, older version in v20.9.0.
        try writeExecutable(
            at: nvm22.appendingPathComponent("node"),
            content: "#!/bin/sh\necho '2.1.337 (Claude Code)'\n"
        )
        try writeExecutable(at: nvm22.appendingPathComponent("claude"), content: "#!/usr/bin/env node\nignored\n")
        try writeExecutable(at: nvm20.appendingPathComponent("claude"), content: "#!/bin/sh\necho '1.0.0'\n")

        // Fake agy in ~/.local/bin and fake codex/gemini/opencode in basePATH override so host brew doesn't interfere.
        try writeExecutable(
            at: home.appendingPathComponent(".local/bin/agy"),
            content: "#!/bin/sh\necho 'agy 2.0.5'\n"
        )
        try writeExecutable(
            at: overrideBin.appendingPathComponent("codex"),
            content: "#!/bin/sh\necho 'WARNING: alias exists' >&2\necho 'codex-cli 0.169.0'\n"
        )
        try writeExecutable(
            at: overrideBin.appendingPathComponent("gemini"),
            content: "#!/bin/sh\necho '0.68.0'\n"
        )
        // Simulate non-zero crash printing runtime version to stderr -> must stay installed with nil version.
        try writeExecutable(
            at: overrideBin.appendingPathComponent("opencode"),
            content: "#!/bin/sh\necho 'Bun v1.3.14 (crash)' >&2\nexit 1\n"
        )

        // Create select config directories.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)

        let basePATH = "\(overrideBin.path):/usr/bin:/bin:/usr/sbin:/sbin"
        let engines = ["claude", "codex", "gemini", "agy", "opencode"]
        let barrier = AgentVersionProbeBarrier(count: engines.count)
        let detected = await LocalAgentDiscovery.detectAll(
            nodeID: "test-mac",
            basePATH: basePATH,
            homeDirectory: home,
            probeVersions: true,
            perBinaryTimeoutSeconds: 5.0
        ) { executable, arguments, environment, timeout in
            await barrier.arrive(executable: executable)
            try Task.checkCancellation()
            return try await LocalAgentDiscovery.runVersion(executable, arguments, environment, timeout)
        }

        let arrivals = await barrier.arrivals
        XCTAssertEqual(arrivals.map { URL(fileURLWithPath: $0).lastPathComponent }.sorted(), engines.sorted())
        XCTAssertEqual(detected.map(\.engine), engines)

        let byEngine = Dictionary(uniqueKeysWithValues: detected.map { ($0.engine, $0) })
        let claude = try XCTUnwrap(byEngine["claude"])
        XCTAssertEqual(claude.id, "test-mac::claude")
        XCTAssertTrue(claude.isInstalled)
        XCTAssertEqual(claude.binaryPath, nvm22.appendingPathComponent("claude").path)
        XCTAssertEqual(claude.version, "2.1.337")
        XCTAssertTrue(claude.hasConfigDir)
        XCTAssertEqual(claude.configPath, home.appendingPathComponent(".claude").path)

        XCTAssertEqual(byEngine["codex"]?.version, "0.169.0")
        XCTAssertEqual(byEngine["codex"]?.hasConfigDir, false)
        XCTAssertEqual(byEngine["gemini"]?.version, "0.68.0")
        XCTAssertEqual(byEngine["gemini"]?.hasConfigDir, true) // parent of .gemini/antigravity-cli
        XCTAssertEqual(byEngine["agy"]?.binaryPath, home.appendingPathComponent(".local/bin/agy").path)
        XCTAssertEqual(byEngine["agy"]?.version, "2.0.5")
        XCTAssertEqual(byEngine["agy"]?.hasConfigDir, true)
        XCTAssertEqual(byEngine["opencode"]?.isInstalled, true)
        XCTAssertNil(byEngine["opencode"]?.version)
        XCTAssertEqual(byEngine["opencode"]?.hasConfigDir, true)
    }

    func testRemoteProbeOutputParsingHandlesMOTDMissingAndWeirdPaths() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let noisy = """
        Welcome to Ubuntu 24.04 LTS (GNU/Linux 6.8.0)
         * Documentation:  https://help.ubuntu.com
        __AIRTTY_AGENT__\tunknown_cli\t1\t0\t/usr/bin/foo\t\t1.0.0
        __AIRTTY_AGENT__\tbroken_short_line\t1
        __AIRTTY_AGENT__\tclaude\t1\t1\t/Users/jane doe/Library/Application Support/fnm/node-versions/v22.12.0/installation/bin/claude\t/Users/jane doe/.claude\t2.1.337 (Claude Code)\r
        __AIRTTY_AGENT__\tcodex\t1\t0\trelative/unsafe/path\t\t0.169.0
        __AIRTTY_AGENT__\tagy\t1\t1\t/home/用户/.local/bin/agy\t/home/用户/.gemini/antigravity-cli\t\u{1B}[36magy v2.5.0-rc.1\u{1B}[0m
        __AIRTTY_AGENT__\topencode\t0\t1\t\t/home/用户/.config/opencode\t
        Goodbye banner noise
        """

        let results = RemoteAgentDiscovery.parseProbeOutput(noisy, nodeID: "prod-box", now: now)
        XCTAssertEqual(results.map(\.engine), ["claude", "codex", "gemini", "agy", "opencode"])
        XCTAssertTrue(results.allSatisfy { $0.nodeID == "prod-box" && $0.probedAtUnixMs == 1_765_000_000_000 })

        let byEngine = Dictionary(uniqueKeysWithValues: results.map { ($0.engine, $0) })

        let claude = try XCTUnwrap(byEngine["claude"])
        XCTAssertEqual(claude.id, "prod-box::claude")
        XCTAssertTrue(claude.isInstalled)
        XCTAssertEqual(claude.binaryPath, "/Users/jane doe/Library/Application Support/fnm/node-versions/v22.12.0/installation/bin/claude")
        XCTAssertEqual(claude.configPath, "/Users/jane doe/.claude")
        XCTAssertTrue(claude.hasConfigDir)
        XCTAssertEqual(claude.version, "2.1.337")

        // Relative path rejected fail-closed.
        let codex = try XCTUnwrap(byEngine["codex"])
        XCTAssertFalse(codex.isInstalled)
        XCTAssertNil(codex.binaryPath)
        XCTAssertNil(codex.version)

        // Omitted engine still included in canonical order as not installed.
        let gemini = try XCTUnwrap(byEngine["gemini"])
        XCTAssertFalse(gemini.isInstalled)
        XCTAssertFalse(gemini.hasConfigDir)

        // Unicode path and ANSI-colored version parsed cleanly.
        let agy = try XCTUnwrap(byEngine["agy"])
        XCTAssertTrue(agy.isInstalled)
        XCTAssertEqual(agy.binaryPath, "/home/用户/.local/bin/agy")
        XCTAssertEqual(agy.configPath, "/home/用户/.gemini/antigravity-cli")
        XCTAssertEqual(agy.version, "2.5.0-rc.1")

        // Uninstalled with config directory preserved.
        let opencode = try XCTUnwrap(byEngine["opencode"])
        XCTAssertFalse(opencode.isInstalled)
        XCTAssertNil(opencode.binaryPath)
        XCTAssertTrue(opencode.hasConfigDir)
        XCTAssertEqual(opencode.configPath, "/home/用户/.config/opencode")
    }

    func testRemoteProbePOSIXScriptExecutesCleanlyUnderStrippedPATH() async throws {
        let home = try makeTempDir()
        let nvm22 = home.appendingPathComponent(".nvm/versions/node/v22.12.0/bin")
        let nvm18 = home.appendingPathComponent(".nvm/versions/node/v18.19.1/bin")
        let overrideBin = home.appendingPathComponent("override-bin")
        try writeExecutable(at: nvm22.appendingPathComponent("node"), content: "#!/bin/sh\necho '2.1.999 (Claude Code)'\n")
        try writeExecutable(at: nvm22.appendingPathComponent("claude"), content: "#!/usr/bin/env node\nignored\n")
        try writeExecutable(at: nvm18.appendingPathComponent("claude"), content: "#!/bin/sh\necho '1.0.0'\n")
        try writeExecutable(at: home.appendingPathComponent(".local/bin/agy"), content: "#!/bin/sh\necho 'agy 3.1.0'\n")
        try writeExecutable(at: overrideBin.appendingPathComponent("codex"), content: "#!/bin/sh\necho 'WARNING: noisy stderr' >&2\necho 'codex-cli 0.169.0'\n")
        try writeExecutable(at: overrideBin.appendingPathComponent("gemini"), content: "#!/bin/sh\necho '0.68.0'\n")
        try writeExecutable(at: overrideBin.appendingPathComponent("opencode"), content: "#!/bin/sh\necho 'Bun v1.3.14 crash' >&2\nexit 1\n")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)

        let res = try await LocalSubprocessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", RemoteAgentDiscovery.probeCommand],
            environment: [
                "HOME": home.path,
                "PATH": "\(overrideBin.path):/usr/bin:/bin:/usr/sbin:/sbin",
            ],
            timeout: 10
        )
        XCTAssertEqual(res.exitCode, 0, "stderr: \(String(decoding: res.stderr, as: UTF8.self))")

        let stdout = String(decoding: res.stdout, as: UTF8.self)
        let parsed = RemoteAgentDiscovery.parseProbeOutput(stdout, nodeID: "posix-node")
        let byEngine = Dictionary(uniqueKeysWithValues: parsed.map { ($0.engine, $0) })
        XCTAssertEqual(byEngine["claude"]?.isInstalled, true)
        XCTAssertEqual(byEngine["claude"]?.binaryPath, nvm22.appendingPathComponent("claude").path)
        XCTAssertEqual(byEngine["claude"]?.version, "2.1.999")
        XCTAssertEqual(byEngine["claude"]?.hasConfigDir, true)
        XCTAssertEqual(byEngine["codex"]?.version, "0.169.0")
        XCTAssertEqual(byEngine["gemini"]?.version, "0.68.0")
        XCTAssertEqual(byEngine["agy"]?.isInstalled, true)
        XCTAssertEqual(byEngine["agy"]?.binaryPath, home.appendingPathComponent(".local/bin/agy").path)
        XCTAssertEqual(byEngine["agy"]?.version, "3.1.0")
        XCTAssertEqual(byEngine["opencode"]?.isInstalled, true)
        XCTAssertNil(byEngine["opencode"]?.version)
    }

    func testSanitizeShellPATHExtractsOnlyAbsoluteEntries() {
        let raw = "banner noise\n__AIRTTY_PATH_BEGIN__relative:/opt/custom/bin:/usr/bin:/opt/custom/bin__AIRTTY_PATH_END__\nbye"
        XCTAssertEqual(
            LocalAgentDiscovery.extractSanitizedShellPATH(from: raw),
            "/opt/custom/bin:/usr/bin"
        )
    }
}

private actor AgentVersionProbeBarrier {
    private let count: Int
    private var waiting: [AsyncStream<Void>.Continuation] = []
    private(set) var arrivals: [String] = []

    init(count: Int) { self.count = count }

    func arrive(executable: String) async {
        arrivals.append(executable)
        let (release, signal) = AsyncStream<Void>.makeStream()
        waiting.append(signal)
        if arrivals.count >= count {
            for waiter in waiting { waiter.finish() }
            waiting.removeAll()
        }
        var iterator = release.makeAsyncIterator()
        _ = await iterator.next()
    }
}
#endif
