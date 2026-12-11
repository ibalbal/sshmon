import AppKit
import SwiftUI
import XCTest
@testable import SSHMonApp
import SSHMonCore
import SSHMonShared

final class AirTTYConnectionSettingsTests: XCTestCase {
    func testEngineReasonsHaveChineseAndEnglishDescriptions() {
        let expected: [AirTTYEngineReason: (chinese: String, english: String)] = [
            .proxyJump: ("SSH 配置使用未托管的 ProxyJump", "SSH config uses an unmanaged ProxyJump"),
            .fido2: ("FIDO2 密钥", "FIDO2 key"),
            .gssapi: ("GSSAPI 认证", "GSSAPI authentication"),
            .pkcs11: ("PKCS#11 安全设备", "PKCS#11 security device"),
            .proxyCommand: ("当前平台无法执行 ProxyCommand", "This platform can’t run ProxyCommand"),
            .platformUnsupported: ("当前平台不支持系统 OpenSSH", "System OpenSSH isn’t supported on this platform"),
            .meshPeer: ("Mesh 设备直连使用原生组网引擎", "Mesh peer uses the native mesh engine")
        ]
        XCTAssertEqual(Set(expected.keys), Set(AirTTYEngineReason.allCases))
        for (reason, description) in expected {
            XCTAssertEqual(reason.settingsDescription(languageCode: "zh-Hans"), description.chinese)
            XCTAssertEqual(reason.settingsDescription(languageCode: "en"), description.english)
        }
    }

    func testEnginePickerDisablesUnavailableChoicesFromService() {
        let fallback: AirTTYEngineInspection = .evaluated(Self.openSSHFallback(.fido2))
        XCTAssertEqual(fallback.disabledChoices, [.sshcore])
        XCTAssertNil(fallback.keyDeploymentUnavailableReason)

        let noOpenSSH: AirTTYEngineInspection = .evaluated(AirTTYEngineOptions(
            auto: .init(engine: .sshcore),
            sshcore: .init(available: true),
            openssh: .init(available: false, reasons: [.platformUnsupported])
        ))
        XCTAssertEqual(noOpenSSH.disabledChoices, [.openssh])

        let meshPeer: AirTTYEngineInspection = .evaluated(AirTTYEngineOptions(
            auto: .init(engine: .netd, reasons: [.meshPeer]),
            sshcore: .init(available: false, reasons: [.meshPeer]),
            openssh: .init(available: false, reasons: [.meshPeer])
        ))
        XCTAssertEqual(meshPeer.disabledChoices, [.sshcore, .openssh])
        XCTAssertEqual(meshPeer.keyDeploymentUnavailableReason, .meshPeer)

        let proxyUnsupported: AirTTYEngineInspection = .evaluated(AirTTYEngineOptions(
            auto: .init(engine: .openssh, reasons: [.proxyCommand, .platformUnsupported]),
            sshcore: .init(available: false, reasons: [.proxyCommand]),
            openssh: .init(available: false, reasons: [.platformUnsupported])
        ))
        XCTAssertEqual(proxyUnsupported.disabledChoices, Set(AirTTYEnginePreference.allCases))
        XCTAssertEqual(AirTTYEngineInspection.checking.disabledChoices, Set(AirTTYEnginePreference.allCases))
    }

    @MainActor
    func testInspectorSendsDraftEngineAndSurfacesTheServiceError() async throws {
        let service = FakeConnectionService()
        let model = AppModel(isDemo: true, initialServers: [], connectionService: service)
        var server = Self.server
        for choice in AirTTYEnginePreference.allCases {
            server.enginePreference = choice
            let inspection = await model.inspectEngine(for: server)
            XCTAssertNotNil(inspection.options)
        }
        XCTAssertEqual(service.fakeMaintenance.engineOptionsCalls.map(\.engine), AirTTYEnginePreference.allCases)

        server.authentication = .privateKey
        server.privateKeyPath = "~/.ssh/id_ed25519_sk"
        server.identityFiles = ["~/.ssh/id_ecdsa_sk"]
        server.identityAgent = "/tmp/airtty-engine-test-agent.sock"
        _ = await model.inspectEngine(for: server)
        let keyTarget = try XCTUnwrap(service.fakeMaintenance.engineOptionsCalls.last)
        XCTAssertTrue(keyTarget.privateKeyPath?.hasSuffix("/.ssh/id_ed25519_sk") == true)
        XCTAssertTrue(keyTarget.identityFiles?.first?.hasSuffix("/.ssh/id_ecdsa_sk") == true)
        XCTAssertEqual(keyTarget.identityAgent, server.identityAgent)

        service.fakeMaintenance.enqueueError(
            AirTTYConnError(code: .invalidRequest, message: "Fixture engine error"),
            for: .engineOptions
        )
        let inspection = await model.inspectEngine(for: server)
        if case let .failed(message) = inspection {
            XCTAssertTrue(message.contains("Fixture engine error"))
        } else {
            XCTFail("Expected an inline engine options error")
        }
        await model.shutdown()
    }

    @MainActor
    func testMaintenanceUsesMeshPeerAndOpenSSHTargets() async throws {
        let service = FakeConnectionService()
        let model = AppModel(isDemo: true, initialServers: [], connectionService: service)
        let peer = ServerDefinition(peerNodeID: "node-direct-01", isPeerSelfHost: true)
        let rule = SSHPortForwardRule(bindPort: 0, targetPort: 8080)
        var peerWithForward = peer
        peerWithForward.portForwards = [rule]

        let peerReport = try await model.testServerConnection(draft: peer)
        XCTAssertTrue(peerReport.ok)
        let route = try XCTUnwrap(peerReport.route)
        XCTAssertEqual(route.peerService, .peer)
        let graph = model.buildServerTopology(draft: peer, report: peerReport, isTesting: false)
        XCTAssertEqual(graph.edges.first?.protocolLabel, route.displayName)
        XCTAssertEqual(graph.edges.first?.latencyMs, route.rttMs)
        let forwards = try await model.syncPortForwards(for: peerWithForward, source: .foreground)
        XCTAssertEqual(forwards.first?.state, .active)
        XCTAssertEqual(service.recordedForwardSyncs.last?.target?.peerService, .peer)
        let cleared = try await model.syncPortForwards(for: peer, source: .foreground)
        XCTAssertTrue(cleared.isEmpty)

        do {
            _ = try await model.deploySSHPublicKey(draft: peer, publicKey: "fixture-key")
            XCTFail("Expected the service to reject deploying a key to a native Mesh target")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .invalidRequest)
            XCTAssertEqual(error.engineReasons, [.meshPeer])
        }
        XCTAssertEqual(service.fakeMaintenance.deployKeyCalls.last?.target.peerService, .peer)

        var ssh = Self.server
        ssh.enginePreference = .openssh
        let report = try await model.testServerConnection(draft: ssh, password: "fixture-password")
        XCTAssertEqual(report.engine, .openssh)
        let deployment = try await model.deploySSHPublicKey(
            draft: ssh, publicKey: "fixture-key", password: "fixture-password"
        )
        XCTAssertTrue(deployment.ok)
        XCTAssertEqual(service.fakeMaintenance.deployKeyCalls.last?.target.engine, .openssh)
        await model.shutdown()
    }

    @MainActor
    func testBypassWritesMergeWithFreshServicePreferencesAndRespectSupport() async throws {
        let serverID = UUID()
        let otherServerID = UUID().uuidString
        let service = FakeConnectionPreferencesService(initial: .init(
            bypassTUN: false, perHost: [serverID.uuidString: .off], bypassTUNSupported: true
        ))
        let state = AirTTYBypassPreferences()
        await state.refresh(using: service)
        XCTAssertTrue(state.canEdit)
        try await service.update(.init(
            bypassTUN: false, perHost: [serverID.uuidString: .off, otherServerID: .on], bypassTUNSupported: true
        ))
        await state.setGlobal(true, using: service)
        XCTAssertEqual(state.value?.perHost, [serverID.uuidString: .off, otherServerID: .on])
        await state.setOverride(.inherit, for: serverID, using: service)
        let stored = try await service.get()
        XCTAssertEqual(stored, AirTTYConnectionPreferences(
            bypassTUN: true, perHost: [otherServerID: .on], bypassTUNSupported: true
        ))

        service.setBypassTUNSupported(false)
        await state.setGlobal(false, using: service)
        XCTAssertFalse(state.canEdit)
        XCTAssertEqual(state.value?.bypassTUNSupported, false)
        XCTAssertEqual(service.updatedHistory.count, 3)
    }

    @MainActor
    func testRenderConnectionSettingsWhenRequested() async throws {
        guard let output = ProcessInfo.processInfo.environment["AIRTTY_CONN_SETTINGS_SHOTS"] else { return }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let previousLanguage = L10n.currentLanguage
        L10n.currentLanguage = .zhHans
        defer { L10n.currentLanguage = previousLanguage }
        _ = NSApplication.shared

        let service = FakeConnectionService()
        let model = AppModel(isDemo: true, initialServers: [], connectionService: service)
        service.fakeMaintenance.scriptEngineOptionsResults([
            .success(Self.openSSHFallback(.fido2)),
            .success(Self.openSSHFallback(.proxyJump))
        ])

        let automatic = Self.server
        let automaticOptions = await model.inspectEngine(for: automatic)
        try capture(
            ServerInspectorEngineSection(draft: .constant(automatic), inspection: automaticOptions),
            width: 460, to: directory.appendingPathComponent("p1-05c2-engine-auto-openssh.png")
        )
        var openssh = Self.server
        openssh.enginePreference = .openssh
        let opensshOptions = await model.inspectEngine(for: openssh)
        try capture(
            ServerInspectorEngineSection(draft: .constant(openssh), inspection: opensshOptions),
            width: 460, to: directory.appendingPathComponent("p1-05c2-engine-sshcore-disabled.png")
        )

        for supported in [true, false] {
            let service = FakeConnectionPreferencesService(initial: .init(
                bypassTUN: supported, bypassTUNSupported: supported
            ))
            let state = AirTTYBypassPreferences()
            await state.refresh(using: service)
            let label = supported ? "supported" : "unsupported"
            try capture(
                VStack(alignment: .leading, spacing: 0) {
                    SettingsCalmHeader(title: "跨端协同与系统") {}
                    AirTTYGlobalBypassSection(preferences: state, service: service)
                        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                },
                width: 720, to: directory.appendingPathComponent("p1-05c2-bypass-\(label).png")
            )
        }
        await model.shutdown()
    }

    private static var server: ServerDefinition {
        ServerDefinition(name: "dev", host: "fixture.test", username: "dev", usesSSHConfig: false)
    }

    private static func openSSHFallback(_ reason: AirTTYEngineReason) -> AirTTYEngineOptions {
        AirTTYEngineOptions(
            auto: .init(engine: .openssh, reasons: [reason]),
            sshcore: .init(available: false, reasons: [reason]),
            openssh: .init(available: true)
        )
    }

    @MainActor
    private func capture<Content: View>(_ content: Content, width: CGFloat, to url: URL) throws {
        let hosting = NSHostingView(rootView: content
            .padding(18)
            .frame(width: width)
            .background(SettingsPalette.canvas)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .environment(\.colorScheme, .light))
        hosting.appearance = NSAppearance(named: .aqua)
        let bounds = NSRect(origin: .zero, size: hosting.fittingSize)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = hosting.appearance
        window.contentView = hosting
        hosting.frame = bounds
        hosting.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
        window.contentView = nil
    }
}
