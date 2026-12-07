package proto

// Provisional AirTTY brand identifiers (Master Plan D1 / N1, Section 8.2).
// Keep these synchronized with Config/Base.xcconfig and
// Packages/SSHMonKit/Sources/SSHMonShared/BrandConstants.swift so renaming
// before public release remains a centralized mechanical change.
const (
	BrandDisplayName   = "AirTTY"
	BrandSlug          = "airtty"
	BrandEnvPrefix     = "AIRTTY_"
	BrandURLScheme     = "airtty"
	MeshALPN           = "airtty-mesh/1"
	BonjourServiceType = "_airtty-mesh._udp"
	ShareCodePrefix    = "AT-"
	ConfigFileName     = "airtty.yaml"
	ControlSocketName  = "c.sock"
	DefaultDBFileName  = "airtty.db"
	DefaultIOSBundleID = "com.airtty.ios"
	ServerIssuerName   = "airtty-server"
	CertOrganization   = "AirTTY Mesh"
	CertSPIFFEDomain   = "airtty.mesh"
	DefaultPeerSNI     = "airtty-peer"
)
