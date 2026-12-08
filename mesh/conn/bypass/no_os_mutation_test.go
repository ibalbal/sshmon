package bypass

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
)

// TestNoOSNetworkMutation is a static invariant: AirTTY's connection layer
// and daemon may read routes/DNS and bind individual sockets, but must never
// change the host's routing table, DNS, proxy or firewall configuration.
func TestNoOSNetworkMutation(t *testing.T) {
	_, self, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate test file")
	}
	meshRoot := filepath.Clean(filepath.Join(filepath.Dir(self), "..", ".."))
	roots := []string{
		filepath.Join(meshRoot, "conn"),
		filepath.Join(meshRoot, "netd"),
	}

	forbidden := []struct {
		name string
		re   *regexp.Regexp
	}{
		{"exec route", regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/sbin/)?route"`)},
		{"networksetup -set*", regexp.MustCompile(`"-set[A-Za-z]*"|networksetup[^"\n]*-set`)},
		{"pfctl", regexp.MustCompile(`"(/sbin/)?pfctl"`)},
		{"netsh", regexp.MustCompile(`"netsh(\.exe)?"`)},
		{"scutil --set", regexp.MustCompile(`"--set"|scutil[^"\n]*--set`)},
		{"ifconfig", regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/sbin/)?ifconfig"`)},
		{"ip route/addr", regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/s?bin/)?ip",\s*"(route|addr|link|rule)"`)},
		{"Windows route write API", regexp.MustCompile(`\b(CreateIpForwardEntry2?|SetIpForwardEntry2?|DeleteIpForwardEntry2?|SetInterfaceDnsSettings)\b`)},
		{"write resolv.conf/hosts", regexp.MustCompile(`(WriteFile|OpenFile|Create)\([^)]*"/etc/(resolv\.conf|hosts)"`)},
	}

	var scanned int
	for _, root := range roots {
		err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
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
				for _, f := range forbidden {
					if f.re.MatchString(line) {
						rel, _ := filepath.Rel(meshRoot, path)
						t.Errorf("%s:%d: forbidden OS network mutation (%s): %s", rel, i+1, f.name, trimmed)
					}
				}
			}
			return nil
		})
		if err != nil {
			t.Fatalf("walk %s: %v", root, err)
		}
	}
	if scanned < 20 {
		t.Fatalf("scanned only %d files; scanner is not looking at the right tree", scanned)
	}
}

// TestNoOSNetworkMutationDetector proves the patterns above actually fire.
func TestNoOSNetworkMutationDetector(t *testing.T) {
	samples := []string{
		`exec.Command("route", "add", "default", gw)`,
		`exec.CommandContext(ctx, "/sbin/pfctl", "-e")`,
		`exec.Command("networksetup", "-setdnsservers", "Wi-Fi", "1.1.1.1")`,
		`exec.Command("netsh", "interface", "ip", "set")`,
		`proc := iphlpapi.NewProc("CreateIpForwardEntry2")`,
		`os.WriteFile("/etc/resolv.conf", b, 0644)`,
	}
	pats := []*regexp.Regexp{
		regexp.MustCompile(`exec\.Command(Context)?\([^)]*"(/sbin/)?route"`),
		regexp.MustCompile(`"(/sbin/)?pfctl"`),
		regexp.MustCompile(`networksetup[^"\n]*-set|"-set[A-Za-z]*"`),
		regexp.MustCompile(`"netsh(\.exe)?"`),
		regexp.MustCompile(`\b(CreateIpForwardEntry2?|SetIpForwardEntry2?)\b`),
		regexp.MustCompile(`(WriteFile|OpenFile|Create)\([^)]*"/etc/(resolv\.conf|hosts)"`),
	}
	for i, s := range samples {
		if !pats[i].MatchString(s) {
			t.Errorf("detector %d did not match sample %q", i, s)
		}
	}
}
