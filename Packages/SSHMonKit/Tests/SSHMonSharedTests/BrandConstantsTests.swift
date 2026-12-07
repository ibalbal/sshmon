import XCTest
@testable import SSHMonShared

final class BrandConstantsTests: XCTestCase {
    func testProvisionalAirTTYConstantsMatchContract() {
        XCTAssertEqual(BrandConstants.displayName, "AirTTY")
        XCTAssertEqual(BrandConstants.slug, "airtty")
        XCTAssertEqual(BrandConstants.envPrefix, "AIRTTY_")
        XCTAssertEqual(BrandConstants.urlScheme, "airtty")
        XCTAssertEqual(BrandConstants.urlSchemePrefix, "airtty://")
        XCTAssertEqual(BrandConstants.meshALPN, "airtty-mesh/1")
        XCTAssertEqual(BrandConstants.bonjourServiceType, "_airtty-mesh._udp")
        XCTAssertEqual(BrandConstants.shareCodePrefix, "AT-")
        XCTAssertEqual(BrandConstants.appSupportDirName, "AirTTY")
        XCTAssertEqual(BrandConstants.configFileName, "airtty.yaml")
        XCTAssertEqual(BrandConstants.controlSocketName, "c.sock")
        XCTAssertEqual(BrandConstants.macBundleID, "com.airtty.mac")
        XCTAssertEqual(BrandConstants.macDemoBundleID, "com.airtty.mac.demo")
        XCTAssertEqual(BrandConstants.iosBundleID, "com.airtty.ios")
        XCTAssertEqual(BrandConstants.iosAppGroup, "group.com.airtty.ios")
        XCTAssertEqual(BrandConstants.macCredentialsKeychainService, "com.airtty.mac.credentials")
        XCTAssertEqual(BrandConstants.iosSecretsKeychainService, "com.airtty.ios.secrets")
        XCTAssertEqual(BrandConstants.iosKeychainAccessGroupSuffix, "com.airtty.ios.shared")
        XCTAssertEqual(
            BrandConstants.shareURLString(code: "AT-8K2P-9X4A"),
            "airtty://share/AT-8K2P-9X4A"
        )
        XCTAssertEqual(
            BrandConstants.shareURLString(code: "AT-8K2P-9X4A", serverURL: "https://mesh.example.com"),
            "airtty://share/AT-8K2P-9X4A?server=https://mesh.example.com"
        )
    }
}
