import AppKit
import Darwin
import Foundation
import SwiftTerm
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshAppTests {

    @MainActor
    func testPeerSelfDirectTerminalUsesManagedPTYInSwiftTerm() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(
            kind: .meshDirect, engine: .netd, rttMs: 8, peerService: .peer, observedAt: Date()
        )
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYOutputStrings([["MESH_DIRECT_PTY_READY:node-studio-99\r\n"]])
        let peerServer = ServerDefinition(
            name: "Studio Mac", host: "peer.local", port: 22, username: "",
            authentication: .agent, usesSSHConfig: false, peerNodeID: "node-studio-99", isPeerSelfHost: true
        )
        let session = SSHTerminalSession(
            server: peerServer, isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }

        XCTAssertTrue(session.isPeerDirect)
        XCTAssertEqual(session.userLabel, "组网节点")
        let ready = observeAirTTYTerminalOutput(session.terminal, containing: "MESH_DIRECT_PTY_READY:node-studio-99")
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        try await nextAirTTYTestEvent(ready, "peer PTY startup output")

        let opened = try XCTUnwrap(service.openedPTYRequests.first)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertEqual(opened.target.peerNodeID, "node-studio-99")
        XCTAssertEqual(opened.target.peerService, .peer)
        XCTAssertEqual(session.status, .connected)
        XCTAssertEqual(session.statusText, "已连接")
        XCTAssertFalse(session.terminal.process.running, "Managed PTY must avoid spawning a local process")
        XCTAssertTrue(terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99"))

        let echoed = observeAirTTYTerminalOutput(session.terminal, containing: "PEER_ECHO:hello-mesh")
        handle.setWriteAction { [weak handle] bytes in
            let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
            handle?.emitOutput("PEER_ECHO:\(line)\r\n")
        }
        session.terminal.send(source: session.terminal, data: Array("hello-mesh\r".utf8)[...])
        try await nextAirTTYTestEvent(echoed, "keyboard input echoed by the peer PTY")
        XCTAssertEqual(handle.writtenData, [Data("hello-mesh\r".utf8)])
        XCTAssertTrue(terminalText(session.terminal).contains("PEER_ECHO:hello-mesh"))
    }

    @MainActor
    func testPeerSelfDirectSFTPShowsDenialFromConnectionService() async throws {
        let peerServer = ServerDefinition(
            name: "Studio Mac", host: "peer.local", port: 22, username: "",
            authentication: .agent, usesSSHConfig: false, peerNodeID: "node-studio-99", isPeerSelfHost: true
        )
        let service = FakeConnectionService()
        let denied = AirTTYConnError(
            code: .policyDenied, message: "revoked by policy", stage: .channel,
            reason: .revoked, detail: .init(revokedAt: Date(timeIntervalSince1970: 1))
        )
        service.scriptErrors([denied], for: .openSFTP)
        let session = SSHSFTPSession(server: peerServer, isDemo: false, connectionService: service)
        defer { session.stop() }

        session.activate()
        await session.connectTask?.value

        let request = try XCTUnwrap(service.openedSFTPRequests.first)
        XCTAssertEqual(request.target.serverID, peerServer.id.uuidString)
        XCTAssertEqual(request.target.peerNodeID, "node-studio-99")
        XCTAssertEqual(request.target.peerService, .peer)
        XCTAssertTrue(request.target.host.isEmpty)
        XCTAssertEqual(session.status, .failed)
        XCTAssertEqual(session.errorMessage, denied.connectionPresentationMessage)
        XCTAssertFalse(session.canReconnect)

        session.activate()
        session.refresh()
        XCTAssertEqual(service.openedSFTPRequests.count, 1)
    }
}
