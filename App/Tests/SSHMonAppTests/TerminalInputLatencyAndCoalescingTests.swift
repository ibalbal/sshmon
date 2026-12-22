import AppKit
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class TerminalInputLatencyAndCoalescingTests: XCTestCase {

    // MARK: - 1. Nonblocking PTY Input, Output Coalescing and Observed Route

    func testManagedPTYKeepsInputResponsiveAndReportsItsOwnRoute() async throws {
        _ = NSApplication.shared
        let relay = AirTTYRoute(
            kind: .meshRelay, engine: .sshcore, rttMs: 11, peerService: .hostSSH, observedAt: Date()
        )
        let direct = AirTTYRoute(
            kind: .meshDirect, engine: .sshcore, rttMs: 3, peerService: .hostSSH, observedAt: Date()
        )
        let service = FakeConnectionService(defaultRoute: direct)
        service.scriptPTYOutputStrings([(0..<40).map { "LINE-\($0)\r\n" }])
        let server = ServerDefinition(
            name: "host-ssh-peer", host: "127.0.0.1", port: 22, username: "deploy",
            authentication: .password, usesSSHConfig: false, peerNodeID: "node-hostssh-01",
            isPeerSelfHost: false, peerRouteMode: .hostSSH
        )
        let session = SSHTerminalSession(
            server: server, isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let terminal = session.terminal
        terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)

        let pty = try await openAirTTYTestTerminal(session, using: service, route: relay)
        let core = try XCTUnwrap(session.core)
        await service.emitRouteUpdate(direct, forSession: "other-attachment")
        XCTAssertEqual(session.connectionRoute, relay)
        XCTAssertEqual(session.meshRouteKind, .meshRelay)
        XCTAssertEqual(session.latencyMilliseconds, 11)
        XCTAssertTrue(service.plannedTargets.isEmpty, "The terminal reads the active route without planning or probing")

        let rendered = try await waitForAirTTYTerminalOutput(session, containing: "LINE-39")
        XCTAssertTrue(rendered.contains("LINE-0"))
        XCTAssertTrue(rendered.contains("LINE-39"))

        let (firstWrite, firstWriteSignal) = AsyncStream<Data>.makeStream()
        let (secondWrite, secondWriteSignal) = AsyncStream<Data>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        defer { releaseSignal.finish() }
        let firstBytes = Data("git ".utf8)
        let secondBytes = Data("status\r".utf8)
        pty.setWriteAction { bytes in
            if bytes == firstBytes {
                firstWriteSignal.yield(bytes)
                var gate = release.makeAsyncIterator()
                _ = await gate.next()
            } else if bytes == secondBytes {
                secondWriteSignal.yield(bytes)
            }
        }

        var start = ContinuousClock.now
        core.send(.bytes(firstBytes))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(100))
        let first = try await nextAirTTYTestEvent(firstWrite, "first write reached PTY")
        XCTAssertEqual(first, firstBytes)

        start = ContinuousClock.now
        core.send(.bytes(secondBytes))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(100), "A suspended PTY write must never block typing")
        releaseSignal.finish()
        let second = try await nextAirTTYTestEvent(secondWrite, "second write reached PTY")
        XCTAssertEqual(second, secondBytes)
        XCTAssertEqual(pty.writtenData, [firstBytes, secondBytes])

        pty.emitOutput("FINAL-BEFORE-EXIT")
        pty.finishOutput()
        try await waitForAirTTYTerminalState("PTY exited") { session.status == .ended }
        let atExit = await terminalScreenText(of: core)
        XCTAssertTrue(atExit.contains("FINAL-BEFORE-EXIT"), "Coalesced output must be rendered before the session ends")
    }

    // MARK: - 2. Metal Engine Palette & ANSI Color Attributes

    func testMetalAppearanceBuildsDeterministicPaletteAndPreservesANSIAttributes() throws {
        _ = NSApplication.shared
        let input = MacTerminalAppearanceInput(
            fontFamily: SSHTerminalAppearance.autoFontID,
            baseFontSize: 13,
            lineHeightMultiplier: 1.12,
            themeIDLight: TerminalColorTheme.p10kDark.rawValue,
            themeIDDark: TerminalColorTheme.p10kDark.rawValue,
            ligaturesEnabled: true,
            cursorStyle: .steadyBlock,
            osc52Policy: .allow,
            scrollbackLines: 10_000,
            isDarkAppearance: true
        )
        let palette = SSHTerminalAppearance.presentationBuilder.enginePalette(for: input)
        XCTAssertEqual(palette.ansi16.count, 16)

        let stateGuard = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))
        feedIntoStateGuard(stateGuard, text: "plain-default-row\r\n\u{1b}[44mcolored-bg-row\u{1b}[0m\r\n")
        let (plainBg, coloredBg) = stateGuard.readContent { term in
            let row0 = term.getActiveLine(row: 0)?[0].attribute.bg
            let row1 = term.getActiveLine(row: 1)?[0].attribute.bg
            return (row0, row1)
        }
        XCTAssertEqual(plainBg, .defaultColor)
        XCTAssertNotEqual(coloredBg, .defaultColor)
    }
}
