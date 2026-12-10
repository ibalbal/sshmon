import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class HybridSSHEngineAndOperationsTests: XCTestCase {

    func testServerEnginePreferenceDefaultsToAutoAndRoundTrips() throws {
        let source = #"{ "id": "10000000-0000-0000-0000-000000000001", "host": "corp-bastion" }"#
        let server = try JSONDecoder().decode(ServerDefinition.self, from: Data(source.utf8))
        XCTAssertEqual(server.enginePreference, .auto)

        for preference in AirTTYEnginePreference.allCases {
            var draft = server
            draft.enginePreference = preference
            let data = try JSONEncoder().encode(draft)
            let saved = try JSONDecoder().decode(ServerDefinition.self, from: data)
            XCTAssertEqual(saved.enginePreference, preference)
            let target = try saved.sshConfiguration().connectionTarget { _ in AirTTYConnectionCredentials() }
            XCTAssertEqual(target.engine, preference)
            XCTAssertEqual(target.bypassOverride, .inherit)
        }
    }

    // MARK: - 2. SSHPortForwardRule Validation, cliSummary & AppModel Persistence

    @MainActor
    func testPortForwardRuleValidationCLISummaryAndAppModelRoundTrip() async throws {
        let local = SSHPortForwardRule(label: "PG", kind: .local, bindHost: "127.0.0.1", bindPort: 5432, targetHost: "127.0.0.1", targetPort: 5432)
        let remote = SSHPortForwardRule(enabled: false, label: "Hook", kind: .remote, bindHost: "0.0.0.0", bindPort: 8443, targetHost: "::1", targetPort: 3000)
        let socks = SSHPortForwardRule(label: "SOCKS", kind: .dynamicSOCKS5, bindHost: "127.0.0.1", bindPort: 1080, targetHost: "", targetPort: 0)

        XCTAssertNil(local.validationMessage)
        XCTAssertEqual(local.cliSummary, "-L 127.0.0.1:5432 -> 127.0.0.1:5432")
        XCTAssertNil(remote.validationMessage)
        XCTAssertEqual(remote.cliSummary, "-R 0.0.0.0:8443 -> [::1]:3000")
        XCTAssertNil(socks.validationMessage, "Empty targetHost must be valid for -D dynamic SOCKS5")
        XCTAssertEqual(socks.cliSummary, "-D 127.0.0.1:1080")

        for invalidPort in [0, 70_000] {
            var badBind = local; badBind.bindPort = invalidPort
            XCTAssertNotNil(badBind.validationMessage)
            var badLocalTarget = local; badLocalTarget.targetPort = invalidPort
            XCTAssertNotNil(badLocalTarget.validationMessage)
            var badRemoteTarget = remote; badRemoteTarget.targetPort = invalidPort
            XCTAssertNotNil(badRemoteTarget.validationMessage)
            var badSocksBind = socks; badSocksBind.bindPort = invalidPort
            XCTAssertNotNil(badSocksBind.validationMessage)
        }

        for blankHost in ["", "   "] {
            var blankLocal = local; blankLocal.targetHost = blankHost
            XCTAssertNotNil(blankLocal.validationMessage)
            var blankRemote = remote; blankRemote.targetHost = blankHost
            XCTAssertNotNil(blankRemote.validationMessage)
        }
        var badBindHost = local; badBindHost.bindHost = "-evil"
        XCTAssertNotNil(badBindHost.validationMessage)

        // Round-trip persistence inside `ServerDefinition` and `AppModel` (`servers.v1`).
        let suiteName = "com.sshmon.tests.hybrid.appmodel.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let sharedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-hybrid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let nativeServer = ServerDefinition(
            name: "native-db", host: "10.0.0.21", port: 2222, username: "deploy",
            authentication: .password, usesSSHConfig: false, enginePreference: .sshcore,
            portForwards: [local, remote, socks]
        )
        let openSSHServer = ServerDefinition(
            name: "legacy-alias", host: "corp-bastion", authentication: .agent,
            usesSSHConfig: true, enginePreference: .openssh
        )

        let writer = AppModel(
            isDemo: false, sharedDirectory: sharedDir, autoLaunchMeshDaemon: false,
            customDefaults: suiteDefaults, initialServers: []
        )
        for srv in [nativeServer, openSSHServer] {
            writer.save(server: srv, connect: false, reveal: false)
            for _ in 0..<50 where writer.isUpdatingServers {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        await writer.shutdown()

        let reader = AppModel(
            isDemo: false, sharedDirectory: sharedDir, autoLaunchMeshDaemon: false,
            customDefaults: suiteDefaults
        )
        let reloadedNative = try XCTUnwrap(reader.servers.first { $0.id == nativeServer.id })
        let reloadedOpenSSH = try XCTUnwrap(reader.servers.first { $0.id == openSSHServer.id })
        XCTAssertEqual(reloadedNative, nativeServer)
        XCTAssertEqual(reloadedNative.enginePreference, .sshcore)
        XCTAssertEqual(reloadedNative.portForwards, [local, remote, socks])
        XCTAssertEqual(reloadedOpenSSH.enginePreference, .openssh)
        await reader.shutdown()
    }

    // MARK: - 4. Dual-Engine SSHConnectionConfiguration Propagation

    func testDualEngineSSHConnectionConfigurationPropagation() throws {
        let forward = SSHPortForwardRule(label: "Redis", kind: .local, bindHost: "127.0.0.1", bindPort: 6379, targetHost: "127.0.0.1", targetPort: 6379)
        let jump = SSHJumpChannel(name: "bastion", host: "jump.example.com", port: 2222, username: "jump")
        let netdURL = URL(fileURLWithPath: "/tmp/sshmon-netd")

        let nativeServer = ServerDefinition(
            name: "redis-native", host: "10.0.1.50", port: 2200, username: "ops",
            authentication: .privateKey, privateKeyPath: "~/.ssh/id_ed25519", usesSSHConfig: false,
            jumpChannelID: jump.id, enginePreference: .sshcore, portForwards: [forward]
        )
        let nativeConfig = nativeServer.sshConfiguration(
            jumpHost: jump, netdURL: netdURL, meshControlSocket: "/tmp/mesh.sock"
        )
        XCTAssertEqual(nativeConfig.enginePreference, .sshcore)
        XCTAssertEqual(nativeConfig.portForwards, [forward])
        XCTAssertEqual(nativeConfig.jumpHost, jump)
        XCTAssertEqual(nativeConfig.netdURL, netdURL)
        XCTAssertEqual(nativeConfig.meshControlSocket, "/tmp/mesh.sock")

        let systemServer = ServerDefinition(
            name: "alias-openssh", host: "corp-prod", port: 22, username: "",
            authentication: .agent, usesSSHConfig: true, enginePreference: .openssh,
            portForwards: [forward]
        )
        let systemConfig = systemServer.sshConfiguration()
        XCTAssertEqual(systemConfig.enginePreference, .openssh)
        XCTAssertEqual(systemConfig.portForwards, [forward])
        XCTAssertNil(systemConfig.port)

        // Codable round-trip preserves enginePreference & portForwards while dropping runtime overrides.
        var secretBearing = nativeConfig
        secretBearing.passwordOverride = "ephemeral-pw"
        secretBearing.passphraseOverride = "ephemeral-pass"
        let encoded = try JSONEncoder().encode(secretBearing)
        let raw = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(raw.contains("ephemeral-pw"))
        XCTAssertFalse(raw.contains("ephemeral-pass"))
        let decoded = try JSONDecoder().decode(SSHConnectionConfiguration.self, from: encoded)
        XCTAssertEqual(decoded.enginePreference, .sshcore)
        XCTAssertEqual(decoded.portForwards, [forward])
        XCTAssertNil(decoded.passwordOverride)
        XCTAssertNil(decoded.passphraseOverride)
    }

    // MARK: - 5. AuthenticationPresenter `.oneTimeCode` Routing, Delivery & Cleanup

    @MainActor
    func testAuthenticationPresenterHandlesOneTimeCodeDeliveryAndCleanup() async throws {
        _ = NSApplication.shared
        let presenter = AuthenticationPresenter()
        defer { presenter.cancelAll() }

        let hostID = UUID()
        let echoOTP = SSHAuthenticationRequest(
            kind: .oneTimeCode,
            prompt: "Verification code:",
            target: "ops@10.0.0.5",
            promptTitle: "Google Authenticator 2FA",
            instruction: "请输入 6 位动态验证码",
            promptText: "Verification code:",
            echo: true
        )
        XCTAssertFalse(echoOTP.canRemember)

        // 1. Custom title + echo=true routes to plain TextField (no NSSecureTextField, no Keychain toggle) and delivers code.
        let deliverTask = Task { @MainActor in await presenter.respond(to: echoOTP, hostID: hostID) }
        let presented = try await waitForAuthWindow(requestID: echoOTP.id)
        XCTAssertEqual(presented.window.title, "Google Authenticator 2FA")
        XCTAssertEqual(presented.controller.rootView.request.kind, .oneTimeCode)
        XCTAssertFalse(presented.controller.rootView.request.canRemember)
        XCTAssertTrue(presented.controller.rootView.request.echo)
        XCTAssertEqual(presented.controller.rootView.request.instruction, "请输入 6 位动态验证码")
        presented.window.layoutIfNeeded()
        let echoViews = collectAllSubviews(in: presented.window.contentView)
        XCTAssertTrue(echoViews.contains { ($0 as? NSTextField)?.isEditable == true && !($0 is NSSecureTextField) },
                      "echo=true oneTimeCode must route to a plain editable TextField")
        XCTAssertFalse(echoViews.contains { $0 is NSSecureTextField },
                       "echo=true oneTimeCode must not use NSSecureTextField")
        XCTAssertFalse(echoViews.contains { ($0 as? NSButton)?.title.contains("钥匙串") == true },
                       "oneTimeCode must never display Keychain remember toggle")

        presented.controller.rootView.complete(.provide("482910", remember: false))
        let delivered = await deliverTask.value
        if case let .provide(code, remember) = delivered {
            XCTAssertEqual(code, "482910")
            XCTAssertFalse(remember)
        } else {
            XCTFail("Expected .provide response, got \(delivered)")
        }
        XCTAssertFalse(presented.window.isVisible)

        // 2. Default title fallback + echo=false routes to NSSecureTextField; `cancel(hostID:)` closes window & resumes `.cancel`.
        let hiddenOTP = SSHAuthenticationRequest(
            kind: .oneTimeCode, prompt: "Enter TOTP:", target: "ops@10.0.0.5",
            promptTitle: "   ", instruction: "Hidden OTP", promptText: "Enter TOTP:", echo: false
        )
        let cancelTask = Task { @MainActor in await presenter.respond(to: hiddenOTP, hostID: hostID) }
        let hiddenPresented = try await waitForAuthWindow(requestID: hiddenOTP.id)
        XCTAssertEqual(hiddenPresented.window.title, "双重验证（2FA / 验证码）")
        hiddenPresented.window.layoutIfNeeded()
        let hiddenViews = collectAllSubviews(in: hiddenPresented.window.contentView)
        XCTAssertTrue(hiddenViews.contains { $0 is NSSecureTextField },
                      "echo=false oneTimeCode must route to NSSecureTextField")

        presenter.cancel(hostID: hostID)
        let canceled = await cancelTask.value
        if case .cancel = canceled {} else { XCTFail("Expected .cancel after cancel(hostID:), got \(canceled)") }
        XCTAssertFalse(hiddenPresented.window.isVisible)

        // 3. Task cancellation cleans up queue & closes window so follow-up prompts still work.
        let taskCancelOTP = SSHAuthenticationRequest(kind: .oneTimeCode, prompt: "Token:", target: "ops@10.0.0.5")
        let cancellable = Task { @MainActor in await presenter.respond(to: taskCancelOTP, hostID: hostID) }
        let taskPresented = try await waitForAuthWindow(requestID: taskCancelOTP.id)
        cancellable.cancel()
        let taskCanceled = await cancellable.value
        if case .cancel = taskCanceled {} else { XCTFail("Expected .cancel after Task.cancel(), got \(taskCanceled)") }
        for _ in 0..<30 where taskPresented.window.isVisible {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(taskPresented.window.isVisible)
    }

    @MainActor
    private func waitForAuthWindow(
        requestID: UUID
    ) async throws -> (window: NSWindow, controller: NSHostingController<AuthenticationView>) {
        for _ in 0..<50 {
            for window in NSApp.windows {
                if let controller = window.contentViewController as? NSHostingController<AuthenticationView>,
                   controller.rootView.request.id == requestID {
                    return (window, controller)
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "HybridSSHEngineAndOperationsTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "AuthenticationPresenter window did not appear"])
    }

    @MainActor
    private func collectAllSubviews(in root: NSView?) -> [NSView] {
        guard let root else { return [] }
        var result: [NSView] = [root]
        for child in root.subviews {
            result.append(contentsOf: collectAllSubviews(in: child))
        }
        return result
    }
}
