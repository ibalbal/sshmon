package proto

import (
	"strings"
	"testing"
)

func TestBrandConstantsInvariants(t *testing.T) {
	if BrandDisplayName != "AirTTY" {
		t.Fatalf("BrandDisplayName = %q, want AirTTY", BrandDisplayName)
	}
	if BrandSlug != "airtty" {
		t.Fatalf("BrandSlug = %q, want airtty", BrandSlug)
	}
	if BrandEnvPrefix != "AIRTTY_" || !strings.HasSuffix(BrandEnvPrefix, "_") {
		t.Fatalf("BrandEnvPrefix = %q, want AIRTTY_", BrandEnvPrefix)
	}
	if BrandURLScheme != "airtty" {
		t.Fatalf("BrandURLScheme = %q, want airtty", BrandURLScheme)
	}
	if MeshALPN != "airtty-mesh/1" {
		t.Fatalf("MeshALPN = %q, want airtty-mesh/1", MeshALPN)
	}
	if BonjourServiceType != "_airtty-mesh._udp" {
		t.Fatalf("BonjourServiceType = %q, want _airtty-mesh._udp", BonjourServiceType)
	}
	if ShareCodePrefix != "AT-" || !strings.HasSuffix(ShareCodePrefix, "-") {
		t.Fatalf("ShareCodePrefix = %q, want AT-", ShareCodePrefix)
	}
	if ConfigFileName != "airtty.yaml" {
		t.Fatalf("ConfigFileName = %q, want airtty.yaml", ConfigFileName)
	}
	if ControlSocketName != "c.sock" {
		t.Fatalf("ControlSocketName = %q, want c.sock", ControlSocketName)
	}
	if DefaultIOSBundleID != "com.airtty.ios" {
		t.Fatalf("DefaultIOSBundleID = %q, want com.airtty.ios", DefaultIOSBundleID)
	}
	// macOS Unix domain socket sun_path limit is 104 bytes including NUL terminator.
	const fixedTemplate = "/Users//Library/Application Support/" + BrandDisplayName + "/run/" + ControlSocketName
	if len(fixedTemplate) >= 64 {
		t.Fatalf("socket template unexpectedly long (%d bytes): %q", len(fixedTemplate), fixedTemplate)
	}
}
