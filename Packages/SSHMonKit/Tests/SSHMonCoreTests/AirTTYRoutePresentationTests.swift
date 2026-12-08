import Foundation
import SSHMonShared
import XCTest
@testable import SSHMonCore

final class AirTTYRoutePresentationTests: XCTestCase {
    private static let sampleDate = Date(timeIntervalSince1970: 1_796_688_000)

    private struct SingleValueBox<T: Decodable>: Decodable {
        let value: T
    }

    private func withLanguage(_ language: AppLanguage, perform body: () throws -> Void) rethrows {
        let previous = L10n.currentLanguage
        L10n.currentLanguage = language
        defer { L10n.currentLanguage = previous }
        try body()
    }

    func testRouteKindHasExactlySixCasesAndRejectsHostSSH() {
        XCTAssertEqual(
            AirTTYRouteKind.allCases,
            [.local, .direct, .lan, .meshDirect, .meshRelay, .jump]
        )
        XCTAssertEqual(AirTTYRouteKind.allCases.count, 6)
        XCTAssertNil(AirTTYRouteKind(rawValue: "hostSSH"))

        let legacyJSON = Data("{\"value\":\"hostSSH\"}".utf8)
        XCTAssertThrowsError(
            try AirTTYConnectionJSON.makeDecoder().decode(SingleValueBox<AirTTYRouteKind>.self, from: legacyJSON)
        ) { error in
            XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
        }
    }

    func testRouteKindLocalizedDisplayNamesZhAndEn() {
        let expected: [(AirTTYRouteKind, zh: String, en: String)] = [
            (.local, "本机", "Local"),
            (.direct, "直连", "Direct"),
            (.lan, "局域网", "LAN"),
            (.meshDirect, "Mesh 直连", "Mesh Direct"),
            (.meshRelay, "Mesh 中继", "Mesh Relay"),
            (.jump, "跳板", "Jump"),
        ]

        for (kind, zh, en) in expected {
            XCTAssertEqual(kind.displayName(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(kind.displayName(languageCode: "en"), en)
            XCTAssertEqual(kind.accessibilityLabel(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(kind.accessibilityLabel(languageCode: "en"), en)
        }

        withLanguage(.zhHans) {
            for (kind, zh, _) in expected {
                XCTAssertEqual(kind.displayName, zh)
                XCTAssertEqual(kind.accessibilityLabel, zh)
            }
        }
        withLanguage(.en) {
            for (kind, _, en) in expected {
                XCTAssertEqual(kind.displayName, en)
                XCTAssertEqual(kind.accessibilityLabel, en)
            }
        }
    }

    func testRouteKindSymbolNames() {
        let expected: [(AirTTYRouteKind, String)] = [
            (.lan, "wifi"),
            (.direct, "globe"),
            (.meshDirect, "point.3.connected.trianglepath.dotted"),
            (.meshRelay, "arrow.triangle.branch"),
            (.jump, "arrow.turn.down.right"),
            (.local, "desktopcomputer"),
        ]

        XCTAssertEqual(Set(expected.map(\.0)), Set(AirTTYRouteKind.allCases))
        for (kind, symbol) in expected {
            XCTAssertEqual(kind.symbolName, symbol)
            let route = AirTTYRoute(
                kind: kind,
                engine: kind == .local ? nil : .sshcore,
                observedAt: Self.sampleDate
            )
            XCTAssertEqual(route.symbolName, symbol)
        }
    }

    func testEngineLocalizedDisplayNamesIncludingNetd() {
        XCTAssertEqual(AirTTYEngine.allCases, [.sshcore, .openssh, .netd])

        let expected: [(AirTTYEngine, zh: String, en: String)] = [
            (.sshcore, "内建引擎", "Built-in Engine"),
            (.openssh, "系统 OpenSSH", "System OpenSSH"),
            (.netd, "netd 原生", "Native netd"),
        ]

        for (engine, zh, en) in expected {
            XCTAssertEqual(engine.displayName(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(engine.displayName(languageCode: "en"), en)
        }

        withLanguage(.zhHans) {
            for (engine, zh, _) in expected {
                XCTAssertEqual(engine.displayName, zh)
            }
        }
        withLanguage(.en) {
            for (engine, _, en) in expected {
                XCTAssertEqual(engine.displayName, en)
            }
        }
    }

    func testPeerServiceLocalizedDisplayNamesIncludingPeerNoSSH() throws {
        XCTAssertEqual(AirTTYPeerService.allCases, [.hostSSH, .subnet, .peer])

        let expected: [(AirTTYPeerService, zh: String, en: String)] = [
            (.hostSSH, "节点 SSH", "Host SSH"),
            (.subnet, "子网直连", "Subnet"),
            (.peer, "设备直连（无需 SSH）", "Device (no SSH)"),
        ]

        for (service, zh, en) in expected {
            XCTAssertEqual(service.displayName(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(service.displayName(languageCode: "en"), en)
        }

        withLanguage(.zhHans) {
            for (service, zh, _) in expected {
                XCTAssertEqual(service.displayName, zh)
            }
        }
        withLanguage(.en) {
            for (service, _, en) in expected {
                XCTAssertEqual(service.displayName, en)
            }
        }

        let peerData = try ConnectionContractHarness.loadContractFixture(named: "route-info.meshDirect.peer.json")
        let peerRoute = try ConnectionContractHarness.strictDecode(AirTTYRoute.self, from: peerData)
        XCTAssertEqual(peerRoute.kind, .meshDirect)
        XCTAssertEqual(peerRoute.engine, .netd)
        XCTAssertEqual(peerRoute.peerService, .peer)
        XCTAssertEqual(peerRoute.displayName(languageCode: "zh-Hans"), "Mesh 直连")
        XCTAssertEqual(peerRoute.displayName(languageCode: "en"), "Mesh Direct")
        XCTAssertEqual(peerRoute.peerServiceDisplayName(languageCode: "zh-Hans"), "设备直连（无需 SSH）")
        XCTAssertEqual(peerRoute.peerServiceDisplayName(languageCode: "en"), "Device (no SSH)")

        withLanguage(.zhHans) {
            XCTAssertEqual(peerRoute.displayName, "Mesh 直连")
            XCTAssertEqual(peerRoute.peerServiceDisplayName, "设备直连（无需 SSH）")
        }
        withLanguage(.en) {
            XCTAssertEqual(peerRoute.displayName, "Mesh Direct")
            XCTAssertEqual(peerRoute.peerServiceDisplayName, "Device (no SSH)")
        }

        let directData = try ConnectionContractHarness.loadContractFixture(named: "route-info.direct.json")
        let directRoute = try ConnectionContractHarness.strictDecode(AirTTYRoute.self, from: directData)
        XCTAssertNil(directRoute.peerService)
        XCTAssertNil(directRoute.peerServiceDisplayName)
        XCTAssertNil(directRoute.peerServiceDisplayName(languageCode: "zh-Hans"))
        XCTAssertNil(directRoute.peerServiceDisplayName(languageCode: "en"))
    }

    func testBypassOverrideLocalizedDisplayNames() {
        XCTAssertEqual(AirTTYBypassOverride.allCases, [.inherit, .on, .off])

        let expected: [(AirTTYBypassOverride, zh: String, en: String)] = [
            (.inherit, "跟随全局", "Inherit"),
            (.on, "开启绕过", "On"),
            (.off, "关闭绕过", "Off"),
        ]

        for (mode, zh, en) in expected {
            XCTAssertEqual(mode.displayName(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(mode.displayName(languageCode: "en"), en)
        }

        withLanguage(.zhHans) {
            for (mode, zh, _) in expected {
                XCTAssertEqual(mode.displayName, zh)
            }
        }
        withLanguage(.en) {
            for (mode, _, en) in expected {
                XCTAssertEqual(mode.displayName, en)
            }
        }
    }

    func testRouteAccessibilityLabels() throws {
        let lanRoute = AirTTYRoute(
            kind: .lan,
            engine: .sshcore,
            rttMs: 3,
            bypassTUN: true,
            interface: "en0",
            observedAt: Self.sampleDate
        )
        let directUnknownRoute = AirTTYRoute(
            kind: .direct,
            engine: .sshcore,
            rttMs: -1,
            bypassTUN: false,
            observedAt: Self.sampleDate
        )
        let peerData = try ConnectionContractHarness.loadContractFixture(named: "route-info.meshDirect.peer.json")
        let meshPeerRoute = try ConnectionContractHarness.strictDecode(AirTTYRoute.self, from: peerData)

        let cases: [(AirTTYRoute, zh: String, en: String)] = [
            (lanRoute, "局域网，延迟 3 毫秒，已绕过代理", "LAN, latency 3 ms, proxy bypassed"),
            (directUnknownRoute, "直连，延迟未知，未绕过代理", "Direct, latency unknown, proxy not bypassed"),
            (meshPeerRoute, "Mesh 直连，延迟 12 毫秒，未绕过代理", "Mesh Direct, latency 12 ms, proxy not bypassed"),
        ]

        for (route, zh, en) in cases {
            XCTAssertEqual(route.accessibilityLabel(languageCode: "zh-Hans"), zh)
            XCTAssertEqual(route.accessibilityLabel(languageCode: "en"), en)
        }

        withLanguage(.zhHans) {
            for (route, zh, _) in cases {
                XCTAssertEqual(route.accessibilityLabel, zh)
            }
        }
        withLanguage(.en) {
            for (route, _, en) in cases {
                XCTAssertEqual(route.accessibilityLabel, en)
            }
        }
    }
}
