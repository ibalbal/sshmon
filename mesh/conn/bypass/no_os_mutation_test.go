package bypass

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
)

var osNetworkMutationPatterns = []struct {
	name   string
	re     *regexp.Regexp
	sample string
}{
	{
		"exec route",
		regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/sbin/)?route"`),
		`exec.Command("route", "add", "default", gw)`,
	},
	{
		"networksetup -set*",
		regexp.MustCompile(`"-set[A-Za-z]*"|networksetup[^"\n]*-set`),
		`exec.Command("networksetup", "-setdnsservers", "Wi-Fi", "1.1.1.1")`,
	},
	{
		"pfctl",
		regexp.MustCompile(`"(/sbin/)?pfctl"`),
		`exec.CommandContext(ctx, "/sbin/pfctl", "-e")`,
	},
	{
		"netsh",
		regexp.MustCompile(`"netsh(\.exe)?"`),
		`exec.Command("netsh", "interface", "ip", "set")`,
	},
	{
		"scutil --set",
		regexp.MustCompile(`"--set"|scutil[^"\n]*--set`),
		`exec.Command("scutil", "--set", "LocalHostName", name)`,
	},
	{
		"ifconfig",
		regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/sbin/)?ifconfig"`),
		`exec.Command("ifconfig", "en0", "down")`,
	},
	{
		"ip route/addr",
		regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/s?bin/)?ip",\s*"(route|addr|link|rule)"`),
		`exec.Command("ip", "route", "replace", "default", "via", gw)`,
	},
	{
		"Windows route write API",
		regexp.MustCompile(`\b(CreateIpForwardEntry2?|SetIpForwardEntry2?|DeleteIpForwardEntry2?|SetInterfaceDnsSettings)\b`),
		`proc := iphlpapi.NewProc("CreateIpForwardEntry2")`,
	},
	{
		"write resolv.conf/hosts",
		regexp.MustCompile(`(WriteFile|OpenFile|Create)\([^)]*"/etc/(resolv\.conf|hosts)"`),
		`os.WriteFile("/etc/resolv.conf", b, 0644)`,
	},
}

// TestNoOSNetworkMutation checks production Go sources throughout mesh.
// AirTTY may read routes and DNS and bind individual sockets. It must never
// change the host's routing table, DNS, proxy or firewall configuration.
func TestNoOSNetworkMutation(t *testing.T) {
	_, self, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate test file")
	}
	meshRoot := filepath.Clean(filepath.Join(filepath.Dir(self), "..", ".."))

	var scanned int
	err := filepath.WalkDir(meshRoot, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if d.Name() == "testdata" {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		scanned++
		for i, line := range strings.Split(string(data), "\n") {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "//") {
				continue
			}
			for _, f := range osNetworkMutationPatterns {
				if f.re.MatchString(line) {
					rel, _ := filepath.Rel(meshRoot, path)
					t.Errorf("%s:%d: forbidden OS network mutation (%s): %s", rel, i+1, f.name, trimmed)
				}
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk %s: %v", meshRoot, err)
	}
	if scanned < 250 {
		t.Fatalf("scanned only %d files; scanner is not looking at the right tree", scanned)
	}
	t.Logf("scanned %d production Go files under mesh", scanned)
}

// TestNoOSNetworkMutationDetector proves the patterns above actually fire.
func TestNoOSNetworkMutationDetector(t *testing.T) {
	for _, pattern := range osNetworkMutationPatterns {
		if !pattern.re.MatchString(pattern.sample) {
			t.Errorf("detector for %s did not match sample %q", pattern.name, pattern.sample)
		}
	}
}
