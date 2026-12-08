import Foundation
import XCTest
@testable import SSHMonCore

final class AgentDiscoveryModelsTests: XCTestCase {
    func testCanonicalFiveEngineCatalogMatchesConcreteEngines() {
        let engines = AgentCLICatalog.all.map(\.engine)
        XCTAssertEqual(engines, ["claude", "codex", "gemini", "agy", "opencode"])
        XCTAssertEqual(engines, GlobalAutonomyDefaults.concreteEngines)
        XCTAssertEqual(DetectedAgentCLI.catalog, AgentCLICatalog.all)

        XCTAssertEqual(AgentCLICatalog.descriptor(for: "claude")?.quotaSupport, .officialHook)
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "claude")?.relativeConfigDir, ".claude")
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "codex")?.quotaSupport, .autoLocalLog)
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "codex")?.relativeConfigDir, ".codex")
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "gemini")?.quotaSupport, .terminalBannerOnly)
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "gemini")?.relativeConfigDir, ".gemini")
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "agy")?.quotaSupport, .terminalBannerOnly)
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "agy")?.relativeConfigDir, ".gemini/antigravity-cli")
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "opencode")?.quotaSupport, .terminalBannerOnly)
        XCTAssertEqual(AgentCLICatalog.descriptor(for: "opencode")?.relativeConfigDir, ".config/opencode")
        XCTAssertNil(AgentCLICatalog.descriptor(for: "unknown"))
    }

    func testDetectedAgentCLIIdentityAndCodableRoundTrip() throws {
        let item = DetectedAgentCLI(
            engine: "claude",
            displayName: "Claude Code",
            binaryName: "claude",
            isInstalled: true,
            binaryPath: "/Users/y/.nvm/versions/node/v22.12.0/bin/claude",
            version: "2.1.337",
            hasConfigDir: true,
            configPath: "/Users/y/.claude",
            transportMode: "claude_stream_json",
            quotaSupport: .officialHook,
            nodeID: "mac-studio",
            probedAtUnixMs: 1_765_000_000_000
        )
        XCTAssertEqual(item.id, "mac-studio::claude")
        XCTAssertEqual(item.canonicalAgentKind, .claude)

        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(DetectedAgentCLI.self, from: data)
        XCTAssertEqual(decoded, item)
        XCTAssertEqual(decoded.id, "mac-studio::claude")
    }

    func testVersionExtractionHandlesSemverANSIAndFallback() {
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "2.1.337 (Claude Code)\n"), "2.1.337")
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "codex-cli 0.169.0\n"), "0.169.0")
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "\u{1B}[32mgemini v0.68.0-beta.2\u{1B}[0m\n"), "0.68.0-beta.2")
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "agy 2.4.1\nextra detail"), "2.4.1")
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "1.18.15"), "1.18.15")
        XCTAssertEqual(AgentCLICatalog.extractVersion(from: "\n\n  nightly-build-abc  \n"), "nightly-build-abc")
        XCTAssertNil(AgentCLICatalog.extractVersion(from: "   \n\t\r  "))
    }
}
