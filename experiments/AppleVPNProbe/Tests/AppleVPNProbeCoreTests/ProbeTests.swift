import XCTest
import NetworkExtension
@testable import AppleVPNProbeCore

final class ProbeTests: XCTestCase {
    private func fixture(type: String = "IPSec", auth: String = "SharedSecret", xauth: Bool = true) -> [String: Any] {
        ["NetworkServices": ["test": ["UserDefinedName": "Pi", "Interface": ["Type": type],
          "IPSec": ["AuthenticationMethod": auth, "XAuthEnabled": xauth,
                    "RemoteAddress": "vpn.example.test", "XAuthName": "test-user", "LocalIdentifier": "test-group",
                    "SharedSecret": "must-not-import", "XAuthPassword": "must-not-import"]]]]
    }

    func testOnlyCompatibleMetadataIsImported() throws {
        let profile = try IPSecProfile.parse(fixture(), named: "Pi")
        XCTAssertEqual(profile.gateway, "vpn.example.test")
        XCTAssertEqual(profile.username, "test-user")
        XCTAssertEqual(profile.group, "test-group")
        XCTAssertThrowsError(try IPSecProfile.parse(fixture(type: "VPN"), named: "Pi"))
        XCTAssertThrowsError(try IPSecProfile.parse(fixture(auth: "Certificate"), named: "Pi"))
        XCTAssertThrowsError(try IPSecProfile.parse(fixture(xauth: false), named: "Pi"))
        XCTAssertThrowsError(try IPSecProfile.parse(fixture(), named: "Other"))
    }

    func testNativeProtocolRequiresReferencesAndDoesNotForceRoutes() throws {
        let profile = try IPSecProfile.parse(fixture(), named: "Pi")
        XCTAssertThrowsError(try profile.makeProtocol(passwordReference: Data(), sharedSecretReference: Data([2])))
        let value = try profile.makeProtocol(passwordReference: Data([1]), sharedSecretReference: Data([2]))
        XCTAssertEqual(value.authenticationMethod, .sharedSecret)
        XCTAssertTrue(value.useExtendedAuthentication)
        XCTAssertEqual(value.passwordReference, Data([1]))
        XCTAssertEqual(value.sharedSecretReference, Data([2]))
        XCTAssertFalse(value.includeAllNetworks)
        XCTAssertFalse(value.enforceRoutes)
        XCTAssertFalse(value.excludeLocalNetworks)
        XCTAssertNil(value.proxySettings)
        XCTAssertEqual(value.localIdentifier, "test-group")
    }

    func testTargetRejectsHostnamesAndInvalidPorts() throws {
        XCTAssertNoThrow(try ProbeTarget(address: "10.20.0.10", port: "22"))
        for (address, port) in [("internal.example", "22"), ("10.0.0.999", "22"), ("10.0.0.1", "0"), ("10.0.0.1", "65536")] {
            XCTAssertThrowsError(try ProbeTarget(address: address, port: port))
        }
    }

    func testEditedVPNAccountReachesNativeProtocol() throws {
        let original = try IPSecProfile.parse(fixture(), named: "Pi")
        let edited = try original.applyingUsername("another-user")
        let value = try edited.makeProtocol(passwordReference: Data([1]), sharedSecretReference: Data([2]))
        XCTAssertEqual(value.username, "another-user")
        XCTAssertEqual(original.username, "test-user")
        XCTAssertThrowsError(try original.applyingUsername("  "))
    }

    func testErrorStageIsUsefulWithoutDumpingSecretUserInfo() {
        let underlying = NSError(domain: NEVPNErrorDomain, code: 1,
                                 userInfo: [NSLocalizedDescriptionKey: "secret-fixture", "password": "secret-fixture"])
        let error = VPNOperationFailure(stage: .save, error: underlying)
        XCTAssertTrue(error.localizedDescription.contains("保存系统 VPN 配置"))
        XCTAssertTrue(error.localizedDescription.contains("NEVPNErrorDomain / 1"))
        XCTAssertFalse(error.localizedDescription.contains("secret-fixture"))
    }

    func testSystemDisconnectReasonsKeepNetworkAndAuthenticationSeparate() {
        let network = AppleVPNClient.disconnectDiagnostic(NSError(domain: NEVPNConnectionErrorDomain, code: 6))
        let authentication = AppleVPNClient.disconnectDiagnostic(NSError(domain: NEVPNConnectionErrorDomain, code: 8))
        XCTAssertTrue(network.contains("网关未响应"))
        XCTAssertTrue(authentication.contains("认证被拒绝"))
        let custom = AppleVPNClient.disconnectDiagnostic(NSError(domain: "ProviderError", code: 8, userInfo: ["password": "secret-fixture"]))
        XCTAssertEqual(custom, "ProviderError / 8")
    }

    func testGatewayOverrideAvoidsFakeIPWithoutChangingAuthentication() throws {
        let original = try IPSecProfile.parse(fixture(), named: "Pi")
        let updated = try original.applyingGatewayIPv4("192.0.2.28")
        XCTAssertEqual(updated.gateway, "192.0.2.28")
        XCTAssertEqual(updated.username, original.username)
        XCTAssertEqual(updated.group, original.group)
        XCTAssertEqual(updated.remoteIdentifier, original.remoteIdentifier)
        XCTAssertEqual(original.gateway, "vpn.example.test")
        XCTAssertThrowsError(try original.applyingGatewayIPv4("198.18.0.35"))
        XCTAssertThrowsError(try original.applyingGatewayIPv4("198.19.255.254"))
        XCTAssertThrowsError(try original.applyingGatewayIPv4("invalid"))
    }

    func testDNSChangeIsRecordedWithoutPretendingItProvesConflict() {
        let previous = NetworkSnapshot(externalVPNs: ["test": "Connected"], defaultRoute: "en0", dnsFingerprint: "a")
        let dnsOnly = NetworkSnapshot(externalVPNs: ["test": "Connected"], defaultRoute: "en0", dnsFingerprint: "b")
        XCTAssertFalse(dnsOnly.changes(comparedTo: previous).isEmpty)
        XCTAssertFalse(dnsOnly.requiresStoppingProbe(comparedTo: previous))
        let stoppedVPN = NetworkSnapshot(externalVPNs: ["test": "Disconnected"], defaultRoute: "en0", dnsFingerprint: "b")
        XCTAssertTrue(stoppedVPN.requiresStoppingProbe(comparedTo: previous))
        XCTAssertTrue(stoppedVPN.requiresStoppingProbe(comparedTo: previous, stopOnDefaultRouteChange: false))
        let routeOnly = NetworkSnapshot(externalVPNs: ["test": "Connected"], defaultRoute: "ipsec0", dnsFingerprint: "a")
        XCTAssertTrue(routeOnly.requiresStoppingProbe(comparedTo: previous))
        XCTAssertFalse(routeOnly.requiresStoppingProbe(comparedTo: previous, stopOnDefaultRouteChange: false))
    }

    func testSnapshotIgnoresOnlyItsOwnService() {
        let list = """
        Available network connection services in the current set (*=enabled):
        * (Connected) 11111111-1111-1111-1111-111111111111 VPN (test) "Shadowrocket" [VPN:test]
        * (Disconnected) 22222222-2222-2222-2222-222222222222 IPSec "Pi" [IPSec]
        * (Connected) 33333333-3333-3333-3333-333333333333 IPSec "SSHMon · Apple IPsec 验证" [IPSec]
        """
        let values = NetworkSnapshot.parseServices(list)
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values["11111111-1111-1111-1111-111111111111"], "Connected")
        XCTAssertNil(values["33333333-3333-3333-3333-333333333333"])
    }

    func testRouteComparisonExcludesVolatileMetrics() {
        let a = "gateway: 192.0.2.1\ninterface: en0\nrtt: 3\n"
        let b = "gateway: 192.0.2.1\ninterface: en0\nrtt: 500\n"
        XCTAssertEqual(NetworkSnapshot.parseRoute(a), NetworkSnapshot.parseRoute(b))
    }

    func testCoexistenceChangesAreNotReportedAsSuccess() {
        let previous = NetworkSnapshot(externalVPNs: ["test": "Connected"], defaultRoute: "en0", dnsFingerprint: "a")
        let changed = NetworkSnapshot(externalVPNs: ["test": "Disconnected"], defaultRoute: "utun1", dnsFingerprint: "b")
        XCTAssertEqual(changed.changes(comparedTo: previous).count, 3)
        let missing = NetworkSnapshot(externalVPNs: nil, defaultRoute: "en0", dnsFingerprint: "a")
        XCTAssertFalse(missing.canCompare)
        XCTAssertFalse(missing.changes(comparedTo: previous).isEmpty)
        XCTAssertTrue(previous.changes(comparedTo: previous).isEmpty)
    }
    func testBindingDoesNotSelectExistingShadowrocketInterface() throws {
        let existing = VPNProbeInterface(name: "utun9", index: 20, address: "198.18.0.1")
        let own = VPNProbeInterface(name: "ipsec0", index: 21, address: "10.20.0.2")
        XCTAssertEqual(try VPNProbeInterface.selectNew(before: [existing], after: [existing, own]), own)
        XCTAssertThrowsError(try VPNProbeInterface.selectNew(before: [existing], after: [existing]))
        let concurrent = VPNProbeInterface(name: "utun10", index: 22, address: "10.30.0.2")
        XCTAssertThrowsError(try VPNProbeInterface.selectNew(before: [existing], after: [existing, own, concurrent]))
    }

    func testBoundProbeTargetListIsValidatedBeforeConnection() throws {
        let values = try ProbeTarget.parseList("10.20.0.2, 10.30.0.2", port: "22")
        XCTAssertEqual(values.map(\.address), ["10.20.0.2", "10.30.0.2"])
        XCTAssertThrowsError(try ProbeTarget.parseList("10.20.0.2,", port: "22"))
        XCTAssertThrowsError(try ProbeTarget.parseList("10.20.0.2,vpn.test", port: "22"))
        XCTAssertThrowsError(try ProbeTarget.parseList("10.20.0.2,10.30.0.2,10.40.0.2", port: "22"))
    }

}
