import AppKit
import Foundation
import os
@testable import SSHMonCore
import SSHMonSSHMac
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp

extension AirTTYLocalPTYLaunchClientTests {
    func testLocalPTYLaunchSpecNormalizesCommandArgvAndMinimalEnvWithoutLeakingSecrets() throws {
        let sessionID = TerminalPaneID()
        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "/tmp",
            preset: .claudeCode,
            customCommand: ""
        )
        let built = LocalPTYLaunchSpec.buildRequest(
            sessionID: sessionID,
            launchRequest: request,
            environment: ["SHELL": "/bin/zsh", "HTTP_PROXY": "http://127.0.0.1:7890", "SECRET_APP_VAR": "never-copy"],
            additionalEnv: [
                "AIRTTY_WORKSPACE": "/tmp",
                "AIRTTY_HOOK_TOKEN": "must-strip-token",
                "HTTP_PROXY": "http://evil.invalid:9999",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"
            ],
            injectHookEnv: true,
            size: TerminalSize(cols: 100, rows: 30)
        )

        XCTAssertTrue(built.requiresManagedCreate)
        XCTAssertEqual(built.sessionID, sessionID.rawValue)
        XCTAssertEqual(built.cwd, LocalPTYLaunchSpec.resolveWorkingDirectory("/tmp"))
        XCTAssertEqual(built.command, "/bin/zsh")
        XCTAssertEqual(built.args, ["-l", "-i", "-c", "claude"])
        XCTAssertTrue(built.injectHookEnv)
        XCTAssertEqual(built.env["AIRTTY_WORKSPACE"], "/tmp")
        XCTAssertEqual(built.env["AIRTTY_WORKSPACE_ROOT"], LocalPTYLaunchSpec.resolveWorkingDirectory("/tmp"))
        XCTAssertNil(built.env["SECRET_APP_VAR"])
        XCTAssertNil(built.env["AIRTTY_HOOK_TOKEN"])
        XCTAssertNil(built.env["HTTP_PROXY"])
        XCTAssertNil(built.env["DYLD_INSERT_LIBRARIES"])
        XCTAssertEqual(built.labels["agentKind"], "claude")
        XCTAssertNil(built.labels["AIRTTY_HOOK_TOKEN"])

        // Plain default login shell has requiresManagedCreate == false and omits AIRTTY_WORKSPACE_ROOT.
        let plain = LocalPTYLaunchSpec.buildRequest(
            sessionID: TerminalPaneID(),
            launchRequest: WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "~",
                preset: .loginShell,
                customCommand: ""
            ),
            environment: ["SHELL": "/bin/zsh"],
            additionalEnv: [:],
            injectHookEnv: false,
            size: TerminalSize(cols: 80, rows: 24)
        )
        XCTAssertFalse(plain.requiresManagedCreate)
        XCTAssertNil(plain.cwd)
        XCTAssertNil(plain.command)
        XCTAssertTrue(plain.args.isEmpty)
        XCTAssertNil(plain.env["AIRTTY_WORKSPACE_ROOT"])

        // Explicit executable + argv preserves exact argument boundaries without shell wrapping.
        let explicit = LocalPTYLaunchSpec.buildExecutableRequest(
            sessionID: TerminalPaneID(),
            cwd: "/tmp",
            executablePath: "/usr/bin/env",
            args: ["FOO=bar baz", "echo", "hello world"],
            additionalEnv: [:],
            injectHookEnv: false,
            size: TerminalSize(cols: 80, rows: 24)
        )
        XCTAssertEqual(explicit.command, "/usr/bin/env")
        XCTAssertEqual(explicit.args, ["FOO=bar baz", "echo", "hello world"])
    }
}
