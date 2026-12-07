import Foundation

/// Centralized provisional `AirTTY` brand identifiers (Master Plan D1 / N1, Section 8.2).
/// Mirrors `mesh/proto/brand.go` and `Config/Base.xcconfig` so swapping the brand
/// name before public release remains a centralized mechanical change.
public enum BrandConstants {
    public static let displayName = "AirTTY"
    public static let slug = "airtty"
    public static let envPrefix = "AIRTTY_"
    public static let urlScheme = "airtty"
    public static let urlSchemePrefix = "\(urlScheme)://"
    public static let meshALPN = "airtty-mesh/1"
    public static let bonjourServiceType = "_airtty-mesh._udp"
    public static let shareCodePrefix = "AT-"
    public static let appSupportDirName = "AirTTY"
    public static let iosSharedFallbackDirName = "AirTTYIOSShared"
    public static let iosMobileMeshDirName = "AirTTYMobileMesh"
    public static let configFileName = "airtty.yaml"
    public static let controlSocketName = "c.sock"

    public static let bundleIDPrefix = "com.airtty"
    public static let macBundleID = "\(bundleIDPrefix).mac"
    public static let macDemoBundleID = "\(macBundleID).demo"
    public static let iosBundleID = "\(bundleIDPrefix).ios"
    public static let iosAppGroup = "group.\(iosBundleID)"
    public static let macCredentialsKeychainService = "\(macBundleID).credentials"
    public static let iosSecretsKeychainService = "\(iosBundleID).secrets"
    public static let iosKeychainAccessGroupSuffix = "\(iosBundleID).shared"

    /// Builds a deep-link share URL string (e.g. `airtty://share/AT-8K2P-9X4A?server=...`).
    public static func shareURLString(code: String, serverURL: String? = nil) -> String {
        if let serverURL, !serverURL.isEmpty {
            return "\(urlSchemePrefix)share/\(code)?server=\(serverURL)"
        }
        return "\(urlSchemePrefix)share/\(code)"
    }
}
