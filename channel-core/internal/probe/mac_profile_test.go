package probe

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const fixtureXML = `<?xml version="1.0"?><plist version="1.0"><dict><key>NetworkServices</key><dict><key>test-service</key><dict><key>UserDefinedName</key><string>Fixture</string><key>Interface</key><dict><key>Type</key><string>IPSec</string></dict><key>IPSec</key><dict><key>AuthenticationMethod</key><string>SharedSecret</string><key>XAuthEnabled</key><integer>1</integer><key>RemoteAddress</key><string>gateway.example.test</string><key>LocalIdentifier</key><string>engineering</string><key>XAuthName</key><string>alice</string><key>SharedSecret</key><string>must-not-import-this-secret</string><key>XAuthPassword</key><string>must-not-import-this-password</string></dict></dict></dict></dict></plist>`

func TestMacMetadataDoesNotImportStoredSecrets(t *testing.T) {
	p, err := macProfileXML([]byte(fixtureXML), "Fixture")
	if err != nil {
		t.Fatal(err)
	}
	if p.Gateway != "gateway.example.test" || p.Group != "engineering" || p.Username != "alice" {
		t.Fatal("missing public metadata")
	}
	if p.GroupPSK != "" || p.Password != "" {
		t.Fatal("imported secrets")
	}
	for _, test := range []struct{ name, xml string }{
		{"other VPN", strings.Replace(fixtureXML, "<string>IPSec</string>", "<string>VPN</string>", 1)},
		{"certificate auth", strings.Replace(fixtureXML, "<string>SharedSecret</string>", "<string>Certificate</string>", 1)},
		{"no XAuth", strings.Replace(fixtureXML, "<integer>1</integer>", "<integer>0</integer>", 1)},
	} {
		t.Run(test.name, func(t *testing.T) {
			if _, err := macProfileXML([]byte(test.xml), "Fixture"); err == nil {
				t.Fatal("unsupported profile accepted")
			}
		})
	}
	if _, err := macProfileXML([]byte(fixtureXML), "Missing"); err == nil {
		t.Fatal("unknown service accepted")
	}
}

func TestPrivateProfilePermissionsAndSymlink(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "profile.json")
	body := []byte(`{"gateway":"192.0.2.1","group":"test","username":"test","group_psk":"fixture","password":"fixture"}`)
	if err := os.WriteFile(path, body, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadProfile(path, nil); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadProfile(path, nil); err == nil {
		t.Fatal("public secrets file accepted")
	}
	if err := os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "symlink.json")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadProfile(link, nil); err == nil {
		t.Fatal("symlink accepted")
	}
}

func TestClosedDeviceUnblocksReceiveAndFullOutboundQueue(t *testing.T) {
	device := NewPacketDevice()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	for i := 0; i < 64; i++ {
		if err := device.Send(ctx, []byte{1}); err != nil {
			t.Fatal(err)
		}
	}
	sendDone, receiveDone := make(chan error, 1), make(chan error, 1)
	go func() { sendDone <- device.Send(ctx, []byte{2}) }()
	go func() { _, err := device.Receive(ctx); receiveDone <- err }()
	_ = device.Close()
	for _, done := range []chan error{sendDone, receiveDone} {
		select {
		case err := <-done:
			if err == nil {
				t.Fatal("closed device operation succeeded")
			}
		case <-ctx.Done():
			t.Fatal("blocked operation leaked")
		}
	}
}
