package bypass

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
)

type mutationPattern struct {
	name   string
	re     *regexp.Regexp
	sample string
}

var osNetworkMutationPatterns = []mutationPattern{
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

// Match both shell commands and argument lists embedded in the scripts.
var scriptNetworkMutationPatterns = []mutationPattern{
	{
		"route mutation",
		regexp.MustCompile("(?i)(?:^|[\\s/'\"])route(?:\\.exe)?[\\s,'\"]+(?:-[a-z4-6]+[\\s,'\"]+)*(?:add|change|delete|del|flush|replace)\\b"),
		"route -n delete default",
	},
	{
		"ip routing mutation",
		regexp.MustCompile("(?i)(?:^|[\\s/'\"])ip[\\s,'\"]+(?:-[a-z4-6]+[\\s,'\"]+)*(?:route|addr(?:ess)?|link|rule)[\\s,'\"]+(?:add|change|delete|del|flush|replace|set)\\b"),
		`["ip", "route", "replace", "default"]`,
	},
	{
		"system network configuration",
		regexp.MustCompile("(?i)(?:^|[\\s/'\"])(?:netsh(?:\\.exe)?|ifconfig|pfctl|iptables|ip6tables|nft|resolvectl|systemd-resolve|nmcli|firewall-cmd)\\b|\\b(?:networksetup|scutil)[^\\n]*[\\s,'\"]--?set"),
		"networksetup -setwebproxy en0 localhost 8080",
	},
	{
		"write resolv.conf/hosts",
		regexp.MustCompile(`(?:>|\b(?:tee|mv|cp|touch|rm|truncate|sed)\b)[^\n]*/etc/(?:resolv\.conf|hosts)\b`),
		"printf 'nameserver 192.0.2.1' > /etc/resolv.conf",
	},
}

// TestNoOSNetworkMutation checks production Go sources and E2E scripts.
// AirTTY may read routes and DNS and bind individual sockets. It must never
// change the host's routing table, DNS, proxy or firewall configuration.
func TestNoOSNetworkMutation(t *testing.T) {
	_, self, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate test file")
	}
	meshRoot := filepath.Clean(filepath.Join(filepath.Dir(self), "..", ".."))
	scriptsRoot := filepath.Join(filepath.Dir(meshRoot), "scripts", "e2e")
	scanned := scanNetworkSources(t, meshRoot, ".go", "//", osNetworkMutationPatterns)
	if scanned < 250 {
		t.Fatalf("scanned only %d Go files; scanner is not looking at the right tree", scanned)
	}
	scripts := scanNetworkSources(t, scriptsRoot, ".sh", "#", scriptNetworkMutationPatterns)
	if scripts < 9 {
		t.Fatalf("scanned only %d E2E scripts; scanner is not looking at the right tree", scripts)
	}
	t.Logf("scanned %d production Go files under mesh and %d E2E scripts", scanned, scripts)
}

func scanNetworkSources(t *testing.T, root, suffix, comment string, patterns []mutationPattern) int {
	t.Helper()
	var scanned int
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
		if !strings.HasSuffix(path, suffix) || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		scanned++
		for i, line := range strings.Split(string(data), "\n") {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, comment) {
				continue
			}
			for _, f := range patterns {
				if f.re.MatchString(line) {
					t.Errorf("%s:%d: forbidden OS network mutation (%s): %s", path, i+1, f.name, trimmed)
				}
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk %s: %v", root, err)
	}
	return scanned
}

// TestNoOSNetworkMutationDetector proves the patterns above actually fire.
func TestNoOSNetworkMutationDetector(t *testing.T) {
	for _, patterns := range [][]mutationPattern{osNetworkMutationPatterns, scriptNetworkMutationPatterns} {
		for _, pattern := range patterns {
			if !pattern.re.MatchString(pattern.sample) {
				t.Errorf("detector for %s did not match sample %q", pattern.name, pattern.sample)
			}
		}
	}
	for _, sample := range []string{"netstat -rn", "route print", `["route", "print"]`} {
		for _, pattern := range scriptNetworkMutationPatterns {
			if pattern.re.MatchString(sample) {
				t.Errorf("detector for %s matched read-only command %q", pattern.name, sample)
			}
		}
	}
}
