package conn

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type stubSSHConfigResolver struct {
	calls    int
	lastHost string
	lastUser string
	onlyHost string
	result   SSHConfigResult
	err      error
}

func (s *stubSSHConfigResolver) Resolve(_ context.Context, host, username string) (SSHConfigResult, error) {
	s.calls++
	s.lastHost, s.lastUser = host, username
	if s.err != nil {
		return SSHConfigResult{}, s.err
	}
	if s.onlyHost != "" && s.onlyHost != host {
		return SSHConfigResult{}, nil
	}
	return s.result, nil
}

func TestPlannerRouteKinds(t *testing.T) {
	peers := map[string]PeerRouteState{
		"peer-lan":    {Online: true, LAN: true},
		"peer-direct": {Online: true, Direct: true},
		"peer-relay":  {Online: true, Relay: true, RelayVia: "sin-1"},
		"peer-relay0": {Online: true, Relay: true},
		"peer-all":    {Online: true, LAN: true, Direct: true, Relay: true, RelayVia: "tok-2"},
		"peer-online": {Online: true, RelayVia: "fra-1"},
	}
	planner := NewPlanner(PlannerConfig{
		Caps:       PlatformCaps{OpenSSH: true, BypassTUN: true},
		SelfNodeID: func() string { return "NODE-SELF" },
		PeerLookup: func(id string) (PeerRouteState, bool) { st, ok := peers[id]; return st, ok },
		ResolveIP: func(_ context.Context, host string) ([]net.IP, error) {
			switch host {
			case "nas.local":
				return []net.IP{net.ParseIP("192.168.10.20")}, nil
			case "dual.local":
				return []net.IP{net.ParseIP("203.0.113.9"), net.ParseIP("10.1.2.3")}, nil
			case "public.example.com":
				return []net.IP{net.ParseIP("198.51.100.7")}, nil
			default:
				return nil, errors.New("nxdomain")
			}
		},
	})

	sSSH := func(k RouteKind, svc PeerService, via ...string) RouteStep {
		return RouteStep{Kind: k, Engine: proto.EngineSSHCore, Via: via, PeerService: svc}
	}
	cases := []struct {
		name     string
		target   ConnectionTarget
		want     []RouteStep
		wantPort int
	}{
		{"local explicit", ConnectionTarget{Local: true, BypassOverride: proto.BypassOn}, []RouteStep{{Kind: proto.RouteLocal}}, 0},
		{"local self node id", ConnectionTarget{PeerNodeID: "node-self", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{{Kind: proto.RouteLocal}}, 0},
		{"direct public ipv4", ConnectionTarget{Host: "203.0.113.10", Username: "a"}, []RouteStep{sSSH(proto.RouteDirect, "")}, 22},
		{"direct public ipv6", ConnectionTarget{Host: "2606:4700::1", Port: 2222, Username: "a"}, []RouteStep{sSSH(proto.RouteDirect, "")}, 2222},
		{"direct public dns", ConnectionTarget{Host: "public.example.com", Username: "a"}, []RouteStep{sSSH(proto.RouteDirect, "")}, 22},
		{"direct unresolved dns", ConnectionTarget{Host: "unknown.example.com", Username: "a"}, []RouteStep{sSSH(proto.RouteDirect, "")}, 22},
		{"lan 10/8", ConnectionTarget{Host: "10.0.0.5", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan 172.16/12", ConnectionTarget{Host: "172.16.4.2", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan 192.168/16", ConnectionTarget{Host: "192.168.1.50", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan ipv6 ula", ConnectionTarget{Host: "[fd12:3456:789a::1]", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan ipv4 link-local", ConnectionTarget{Host: "169.254.10.20", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan ipv6 link-local zone", ConnectionTarget{Host: "[fe80::1%en0]", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan loopback", ConnectionTarget{Host: "127.0.0.1", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan resolved dns", ConnectionTarget{Host: "nas.local", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan resolved dual-stack", ConnectionTarget{Host: "dual.local", Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, "")}, 22},
		{"lan magicsock peer", ConnectionTarget{PeerNodeID: "peer-lan", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{sSSH(proto.RouteLAN, proto.PeerServiceHostSSH, "peer-lan")}, 22},
		{"meshDirect hostSSH", ConnectionTarget{PeerNodeID: "peer-direct", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{sSSH(proto.RouteMeshDirect, proto.PeerServiceHostSSH, "peer-direct")}, 22},
		{"meshDirect default subnet", ConnectionTarget{PeerNodeID: "peer-direct", Host: "10.20.0.8", Username: "a"}, []RouteStep{sSSH(proto.RouteMeshDirect, proto.PeerServiceSubnet, "peer-direct")}, 22},
		{"meshRelay with region", ConnectionTarget{PeerNodeID: "peer-relay", PeerService: proto.PeerServiceSubnet, Host: "10.20.0.9", Username: "a"}, []RouteStep{sSSH(proto.RouteMeshRelay, proto.PeerServiceSubnet, "sin-1", "peer-relay")}, 22},
		{"meshRelay no region", ConnectionTarget{PeerNodeID: "peer-relay0", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{sSSH(proto.RouteMeshRelay, proto.PeerServiceHostSSH, "peer-relay0")}, 22},
		{"mesh lan->direct->relay", ConnectionTarget{PeerNodeID: "peer-all", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{
			sSSH(proto.RouteLAN, proto.PeerServiceHostSSH, "peer-all"),
			sSSH(proto.RouteMeshDirect, proto.PeerServiceHostSSH, "peer-all"),
			sSSH(proto.RouteMeshRelay, proto.PeerServiceHostSSH, "tok-2", "peer-all"),
		}, 22},
		{"mesh online unprobed", ConnectionTarget{PeerNodeID: "peer-online", PeerService: proto.PeerServiceHostSSH, Username: "a"}, []RouteStep{
			sSSH(proto.RouteMeshDirect, proto.PeerServiceHostSSH, "peer-online"),
			sSSH(proto.RouteMeshRelay, proto.PeerServiceHostSSH, "fra-1", "peer-online"),
		}, 22},
		{"mesh native peer service", ConnectionTarget{PeerNodeID: "peer-direct", PeerService: proto.PeerServicePeer, BypassOverride: proto.BypassOn}, []RouteStep{
			{Kind: proto.RouteMeshDirect, Engine: proto.EngineNetd, Via: []string{"peer-direct"}, BypassTUN: false, PeerService: proto.PeerServicePeer},
		}, 0},
		{"jump single hop", ConnectionTarget{Host: "10.0.1.5", Username: "app", JumpChain: []ConnectionHop{{ID: "hop-1", Host: "bastion.example.com", Username: "ops"}}}, []RouteStep{
			sSSH(proto.RouteJump, "", "bastion.example.com:22"),
		}, 22},
		{"jump multi hop outer->inner", ConnectionTarget{Host: "db.internal", Port: 2202, Username: "dba", JumpChain: []ConnectionHop{
			{ID: "hop-1", Host: "edge.example.com", Port: 2222, Username: "u1"},
			{ID: "hop-2", Host: "core.internal", Username: "u2"},
			{ID: "hop-3", Host: "[fd00::10]", Port: 2200, Username: "u3"},
		}}, []RouteStep{
			sSSH(proto.RouteJump, "", "edge.example.com:2222", "core.internal:22", "[fd00::10]:2200"),
		}, 2202},
		{"jump via hostSSH empty hop0", ConnectionTarget{PeerNodeID: "peer-gw", PeerService: proto.PeerServiceHostSSH, Host: "10.0.9.9", Username: "app", JumpChain: []ConnectionHop{
			{ID: "hop-gw", Username: "gw"},
			{ID: "hop-mid", Host: "inner.internal", Port: 2222, Username: "mid"},
		}}, []RouteStep{
			sSSH(proto.RouteJump, proto.PeerServiceHostSSH, "peer-gw", "inner.internal:2222"),
		}, 22},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			plan, err := planner.Plan(context.Background(), tc.target)
			if err != nil {
				t.Fatalf("Plan() error: %v", err)
			}
			if !reflect.DeepEqual(plan.Candidates, tc.want) {
				t.Fatalf("candidates = %+v, want %+v", plan.Candidates, tc.want)
			}
			if plan.Target.Port != tc.wantPort || strings.TrimSpace(plan.Reason) == "" {
				t.Fatalf("port=%d (want %d) reason=%q", plan.Target.Port, tc.wantPort, plan.Reason)
			}
		})
	}

	// nil PeerLookup defaults to meshDirect -> meshRelay.
	plan, err := NewPlanner(PlannerConfig{}).Plan(context.Background(), ConnectionTarget{PeerNodeID: "peer-x", PeerService: proto.PeerServiceHostSSH, Username: "a"})
	if err != nil {
		t.Fatalf("nil PeerLookup error: %v", err)
	}
	wantDef := []RouteStep{
		sSSH(proto.RouteMeshDirect, proto.PeerServiceHostSSH, "peer-x"),
		sSSH(proto.RouteMeshRelay, proto.PeerServiceHostSSH, "peer-x"),
	}
	if !reflect.DeepEqual(plan.Candidates, wantDef) {
		t.Fatalf("nil PeerLookup = %+v, want %+v", plan.Candidates, wantDef)
	}
	if IsPrivateOrLANIP(nil) || IsPrivateOrLANIP(net.ParseIP("8.8.8.8")) || !IsPrivateOrLANIP(net.ParseIP("fc00::1")) {
		t.Fatal("unexpected IsPrivateOrLANIP result")
	}
}

func TestPlannerOpenSSHFallback(t *testing.T) {
	t.Setenv("SSH_SK_PROVIDER", "")

	tmpDir := t.TempDir()
	sidecarBase := filepath.Join(tmpDir, "custom_key")
	if err := os.WriteFile(sidecarBase+".pub", []byte("sk-ssh-ed25519@openssh.com AAAAtest u@h\n"), 0o600); err != nil {
		t.Fatalf("write sidecar pub: %v", err)
	}
	managed := func(h string) bool { return h == "bastion1.corp" || h == "fd00::2" }

	triggers := []struct {
		name        string
		target      ConnectionTarget
		cfgRes      SSHConfigResult
		managedFn   func(string) bool
		wantTrigger EngineReason
	}{
		{"ProxyJump unmanaged", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", ProxyJump: "ops@unmanaged.corp:2222"}, managed, EngineReasonProxyJump},
		{"ProxyJump nil ManagedHosts", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", ProxyJump: "bastion1.corp"}, nil, EngineReasonProxyJump},
		{"ProxyJump mixed hops", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", ProxyJump: "bastion1.corp,ssh://ops@[fd00::99]:2222"}, managed, EngineReasonProxyJump},
		{"SK path id_ed25519_sk", ConnectionTarget{Host: "203.0.113.1", Username: "u", PrivateKeyPath: "~/.ssh/id_ed25519_sk"}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"SK IdentityFiles _sk", ConnectionTarget{Host: "203.0.113.1", Username: "u", IdentityFiles: []string{"/keys/yubikey_sk"}}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"SK ssh_config id_ecdsa_sk", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", IdentityFiles: []string{"~/.ssh/id_ecdsa_sk"}}, nil, EngineReasonFIDO2},
		{"SK InlineIdentity ed25519_sk", ConnectionTarget{Host: "203.0.113.1", Username: "u", IdentityAgent: "none", InlineIdentity: &InlineIdentity{Kind: InlineIdentityPrivateKey, KeyType: "sk-ssh-ed25519@openssh.com", PublicKey: "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo="}}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"SK InlineIdentity ecdsa_sk", ConnectionTarget{Host: "203.0.113.1", Username: "u", IdentityAgent: "none", InlineIdentity: &InlineIdentity{Kind: InlineIdentityNone, KeyType: "sk-ecdsa-sha2-nistp256@openssh.com", HasCertificate: true, CertificateFingerprint: "SHA256:GVOl36vdibt4iCp/DHr/WYKGBJCwSptJZcp31hzSlQw"}}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"SK InlineIdentity cert-only", ConnectionTarget{Host: "203.0.113.1", Username: "u", IdentityAgent: "none", InlineIdentity: &InlineIdentity{Kind: InlineIdentityNone, KeyType: "sk-ssh-ed25519@openssh.com", HasCertificate: true, CertificateFingerprint: "SHA256:GVOl36vdibt4iCp/DHr/WYKGBJCwSptJZcp31hzSlQw"}}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"SK pub sidecar", ConnectionTarget{Host: "203.0.113.1", Username: "u", PrivateKeyPath: sidecarBase}, SSHConfigResult{}, nil, EngineReasonFIDO2},
		{"GSSAPI", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", GSSAPIAuthentication: true}, nil, EngineReasonGSSAPI},
		{"PKCS11", ConnectionTarget{SSHConfigAlias: "c", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.1", PKCS11Provider: "/usr/lib/opensc-pkcs11.so"}, nil, EngineReasonPKCS11},
	}

	for _, tc := range triggers {
		for _, capsOpenSSH := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s/openssh=%t", tc.name, capsOpenSSH), func(t *testing.T) {
				p := NewPlanner(PlannerConfig{
					Caps:         PlatformCaps{OpenSSH: capsOpenSSH, BypassTUN: true},
					SSHConfig:    &stubSSHConfigResolver{result: tc.cfgRes, onlyHost: tc.target.SSHConfigAlias},
					ManagedHosts: tc.managedFn,
				})
				plan, err := p.Plan(context.Background(), tc.target)
				if capsOpenSSH {
					if err != nil || plan.Candidates[0].Engine != proto.EngineOpenSSH || !strings.Contains(plan.Reason, string(tc.wantTrigger)) {
						t.Fatalf("got plan=%+v err=%v, want EngineOpenSSH with %q", plan, err, tc.wantTrigger)
					}
				} else if !errors.Is(err, ErrOpenSSHUnsupported) || !reflect.DeepEqual(ToAPIError(err, "").EngineReasons(), []EngineReason{tc.wantTrigger, EngineReasonPlatformUnsupported}) {
					t.Fatalf("got err=%v reason=%q, want ErrOpenSSHUnsupported", err, plan.Reason)
				}
			})
		}
	}

	// Non-trigger cases stay on sshcore (use empty HOME so default ~/.ssh/id_*_sk do not exist).
	t.Setenv("HOME", tmpDir)
	staySSHCore := []struct {
		name   string
		target ConnectionTarget
		cfgRes SSHConfigResult
	}{
		{"directives none", ConnectionTarget{SSHConfigAlias: "p", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.2", ProxyCommand: "none", ProxyJump: "NONE", SecurityKeyProvider: "None", PKCS11Provider: "none"}},
		{"provider without sk key", ConnectionTarget{SSHConfigAlias: "p", Username: "u"}, SSHConfigResult{Hostname: "203.0.113.2", SecurityKeyProvider: "/usr/local/lib/libsk.dylib"}},
		{"managed ProxyJump", ConnectionTarget{SSHConfigAlias: "m", Username: "u"}, SSHConfigResult{Hostname: "10.0.0.5", ProxyJump: "alice@bastion1.corp:22,bob@[fd00::2]:2222"}},
		{"ExternalKeys skips sk", ConnectionTarget{Host: "203.0.113.3", Username: "u", PrivateKeyPath: "~/.ssh/id_ed25519_sk", ExternalKeys: []ExternalKey{{KeyRef: "se-1", PublicKey: "ssh-ed25519 AAAA"}}}, SSHConfigResult{}},
		{"non-SK InlineIdentity", ConnectionTarget{Host: "203.0.113.3", Username: "u", InlineIdentity: &InlineIdentity{Kind: InlineIdentityPrivateKey, KeyType: "ssh-ed25519", PublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"}}, SSHConfigResult{}},
		{"default ssh -G placeholders", ConnectionTarget{SSHConfigAlias: "d", Username: "u"}, SSHConfigResult{
			Hostname:            "203.0.113.4",
			SecurityKeyProvider: "$SSH_SK_PROVIDER",
			IdentityFiles:       []string{"~/.ssh/id_rsa", "~/.ssh/id_ecdsa", "~/.ssh/id_ecdsa_sk", "~/.ssh/id_ed25519", "~/.ssh/id_ed25519_sk"},
		}},
	}
	for _, tc := range staySSHCore {
		t.Run("stay/"+tc.name, func(t *testing.T) {
			p := NewPlanner(PlannerConfig{
				Caps:         PlatformCaps{OpenSSH: false},
				SSHConfig:    &stubSSHConfigResolver{result: tc.cfgRes, onlyHost: tc.target.SSHConfigAlias},
				ManagedHosts: managed,
			})
			plan, err := p.Plan(context.Background(), tc.target)
			if err != nil || plan.Candidates[0].Engine != proto.EngineSSHCore {
				t.Fatalf("got plan=%+v err=%v, want sshcore", plan, err)
			}
		})
	}

	// PeerServicePeer ignores OpenSSH fallback triggers even when OpenSSH is unsupported.
	peerPlanner := NewPlanner(PlannerConfig{
		Caps:       PlatformCaps{OpenSSH: false},
		SSHConfig:  &stubSSHConfigResolver{result: SSHConfigResult{ProxyCommand: "nc %h %p"}},
		PeerLookup: func(string) (PeerRouteState, bool) { return PeerRouteState{Online: true, Direct: true}, true },
	})
	plan, err := peerPlanner.Plan(context.Background(), ConnectionTarget{PeerNodeID: "peer-1", PeerService: proto.PeerServicePeer, SSHConfigAlias: "ignored"})
	if err != nil || plan.Candidates[0].Engine != proto.EngineNetd {
		t.Fatalf("PeerServicePeer got plan=%+v err=%v, want netd", plan, err)
	}
}

func TestResolveBypassTUNPrecedence(t *testing.T) {
	states := []BypassOverride{"", proto.BypassInherit, proto.BypassOn, proto.BypassOff}
	for _, capBypass := range []bool{false, true} {
		for _, globalBypass := range []bool{false, true} {
			for _, perHost := range states {
				for _, override := range states {
					prefs := Preferences{BypassTUN: globalBypass, PerHost: map[string]BypassOverride{"srv-1": perHost}}
					got := ResolveBypassTUN(PlatformCaps{BypassTUN: capBypass}, prefs, "srv-1", override)
					want := globalBypass
					if perHost == proto.BypassOn {
						want = true
					} else if perHost == proto.BypassOff {
						want = false
					}
					if override == proto.BypassOn {
						want = true
					} else if override == proto.BypassOff {
						want = false
					}
					if !capBypass {
						want = false
					}
					if got != want {
						t.Fatalf("cap=%t global=%t perHost=%q override=%q: got %t want %t", capBypass, globalBypass, perHost, override, got, want)
					}
				}
			}
		}
	}

	p := NewPlanner(PlannerConfig{
		Caps: PlatformCaps{BypassTUN: true},
		Preferences: func() Preferences {
			return Preferences{BypassTUN: true, PerHost: map[string]BypassOverride{"srv-off": proto.BypassOff}}
		},
	})
	plan, err := p.Plan(context.Background(), ConnectionTarget{ServerID: "srv-off", Host: "203.0.113.1", Username: "u"})
	if err != nil || plan.Candidates[0].BypassTUN {
		t.Fatalf("want perHost BypassTUN=false, got plan=%+v err=%v", plan, err)
	}
	plan, err = p.Plan(context.Background(), ConnectionTarget{ServerID: "srv-off", Host: "203.0.113.1", Username: "u", BypassOverride: proto.BypassOn})
	if err != nil || !plan.Candidates[0].BypassTUN {
		t.Fatalf("want override BypassTUN=true, got plan=%+v err=%v", plan, err)
	}
}

func TestPlannerMonitorOffload(t *testing.T) {
	newP := func(st PeerRouteState, cfg SSHConfigResult) *RoutePlanner {
		return NewPlanner(PlannerConfig{
			Caps:        PlatformCaps{OpenSSH: true, BypassTUN: true},
			Preferences: func() Preferences { return Preferences{BypassTUN: true} },
			SSHConfig:   &stubSSHConfigResolver{result: cfg},
			PeerLookup:  func(string) (PeerRouteState, bool) { return st, true },
		})
	}
	base := ConnectionTarget{PeerNodeID: "peer-1", PeerService: proto.PeerServiceHostSSH, Username: "alice"}
	p := newP(PeerRouteState{Online: true, Direct: true, SupportsPeerMetrics: true}, SSHConfigResult{})

	// Monitor on hostSSH offloads to peer/netd/bypass=false.
	plan, err := p.PlanFor(context.Background(), base, StreamKindMonitor)
	if err != nil || plan.Candidates[0].PeerService != proto.PeerServicePeer || plan.Candidates[0].Engine != proto.EngineNetd || plan.Candidates[0].BypassTUN || !strings.Contains(plan.Reason, "offload") {
		t.Fatalf("expected monitor offload, got plan=%+v err=%v", plan, err)
	}
	// PTY stays on hostSSH/sshcore; DirectSSH BypassTUN must NOT bleed into Mesh hostSSH.
	plan, err = p.PlanFor(context.Background(), base, StreamKindPTY)
	if err != nil || plan.Candidates[0].PeerService != proto.PeerServiceHostSSH || plan.Candidates[0].Engine != proto.EngineSSHCore || plan.Candidates[0].BypassTUN {
		t.Fatalf("PTY should not offload or inherit DirectSSH bypass: plan=%+v err=%v", plan, err)
	}
	// SupportsPeerMetrics=false stays on hostSSH/sshcore.
	plan, err = newP(PeerRouteState{Online: true, Direct: true}, SSHConfigResult{}).PlanFor(context.Background(), base, StreamKindMonitor)
	if err != nil || plan.Candidates[0].PeerService != proto.PeerServiceHostSSH || plan.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("no-metrics peer should not offload: plan=%+v err=%v", plan, err)
	}
	// Subnet target does not offload.
	plan, err = p.PlanFor(context.Background(), ConnectionTarget{PeerNodeID: "peer-1", PeerService: proto.PeerServiceSubnet, Host: "10.0.0.5", Username: "alice"}, StreamKindMonitor)
	if err != nil || plan.Candidates[0].PeerService != proto.PeerServiceSubnet || plan.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("subnet should not offload: plan=%+v err=%v", plan, err)
	}
	// OpenSSH fallback does not offload.
	withAlias := base
	withAlias.SSHConfigAlias = "kerberos"
	plan, err = newP(PeerRouteState{Online: true, Direct: true, SupportsPeerMetrics: true}, SSHConfigResult{GSSAPIAuthentication: true}).PlanFor(context.Background(), withAlias, StreamKindMonitor)
	if err != nil || plan.Candidates[0].Engine != proto.EngineOpenSSH || plan.Candidates[0].PeerService != proto.PeerServiceHostSSH {
		t.Fatalf("openssh should not offload: plan=%+v err=%v", plan, err)
	}
}

func TestPlannerPeerSFTPRoutes(t *testing.T) {
	explicit := ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer}
	hostSSH := ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServiceHostSSH, Username: "alice"}
	subnet := ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServiceSubnet, Host: "192.168.1.2", Username: "alice"}
	for _, tc := range []struct {
		name       string
		target     ConnectionTarget
		advertised bool
		engine     Engine
		service    PeerService
	}{
		{"explicit peer", explicit, false, proto.EngineNetd, proto.PeerServicePeer},
		{"advertised native", hostSSH, true, proto.EngineNetd, proto.PeerServicePeer},
		{"host SSH fallback", hostSSH, false, proto.EngineSSHCore, proto.PeerServiceHostSSH},
		{"subnet SSH", subnet, true, proto.EngineSSHCore, proto.PeerServiceSubnet},
		{"ordinary SSH", ConnectionTarget{Host: "203.0.113.10", Username: "alice"}, true, proto.EngineSSHCore, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			planner := NewPlanner(PlannerConfig{PeerLookup: func(string) (PeerRouteState, bool) {
				return PeerRouteState{Online: true, Direct: true, SupportsPeerPTY: tc.advertised}, true
			}})
			plan, err := planner.PlanFor(context.Background(), tc.target, StreamKindSFTP)
			if err != nil {
				t.Fatal(err)
			}
			if step := plan.Candidates[0]; step.Engine != tc.engine || step.PeerService != tc.service {
				t.Fatalf("SFTP route = %+v, want engine %s and peerService %q", step, tc.engine, tc.service)
			}
		})
	}
}

func TestPlannerValidationAndErrors(t *testing.T) {
	maxChain := make([]ConnectionHop, sshcore.MaxJumpChainHops)
	for i := range maxChain {
		maxChain[i] = ConnectionHop{ID: fmt.Sprintf("hop-%d", i), Host: fmt.Sprintf("j%d.example", i), Username: "u"}
	}
	tooDeep := append(append([]ConnectionHop(nil), maxChain...), ConnectionHop{ID: "hop-extra", Host: "extra.example", Username: "u"})

	planner := NewPlanner(PlannerConfig{
		PeerLookup: func(id string) (PeerRouteState, bool) {
			if id == "peer-offline" {
				return PeerRouteState{}, true
			}
			return PeerRouteState{}, false
		},
	})

	cases := []struct {
		name   string
		kind   StreamKind
		target ConnectionTarget
		want   error
	}{
		{"invalid stream kind", StreamKind("bogus"), ConnectionTarget{Local: true}, ErrInvalidTarget},
		{"invalid bypassOverride", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", BypassOverride: "maybe"}, ErrInvalidTarget},
		{"invalid peerService", StreamKindPTY, ConnectionTarget{PeerNodeID: "p", PeerService: "bogus"}, ErrInvalidTarget},
		{"negative port", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Port: -1, Username: "u"}, ErrInvalidTarget},
		{"port over 65535", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Port: 70000, Username: "u"}, ErrInvalidTarget},
		{"local with host", StreamKindPTY, ConnectionTarget{Local: true, Host: "127.0.0.1"}, ErrInvalidTarget},
		{"local with peerNodeId", StreamKindPTY, ConnectionTarget{Local: true, PeerNodeID: "p1"}, ErrInvalidTarget},
		{"local with peerService", StreamKindPTY, ConnectionTarget{Local: true, PeerService: proto.PeerServiceHostSSH}, ErrInvalidTarget},
		{"local with jumpChain", StreamKindPTY, ConnectionTarget{Local: true, JumpChain: []ConnectionHop{{ID: "h1", Host: "j", Username: "u"}}}, ErrInvalidTarget},
		{"non-mesh with peerService", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", PeerService: proto.PeerServiceHostSSH}, ErrInvalidTarget},
		{"missing host and peer", StreamKindPTY, ConnectionTarget{Username: "u"}, ErrInvalidTarget},
		{"mesh without service or host", StreamKindPTY, ConnectionTarget{PeerNodeID: "p1", Username: "u"}, ErrInvalidTarget},
		{"subnet without host or jump", StreamKindPTY, ConnectionTarget{PeerNodeID: "p1", PeerService: proto.PeerServiceSubnet, Username: "u"}, ErrInvalidTarget},
		{"peer service with jumpChain", StreamKindPTY, ConnectionTarget{PeerNodeID: "p1", PeerService: proto.PeerServicePeer, JumpChain: []ConnectionHop{{ID: "h1", Host: "j", Username: "u"}}}, ErrInvalidTarget},
		{"missing username without alias", StreamKindPTY, ConnectionTarget{Host: "203.0.113.1"}, ErrInvalidTarget},
		{"host leading dash", StreamKindPTY, ConnectionTarget{Host: "-oEvil", Username: "u"}, ErrInvalidTarget},
		{"host newline", StreamKindPTY, ConnectionTarget{Host: "a\nb", Username: "u"}, ErrInvalidTarget},
		{"peerNodeId space", StreamKindPTY, ConnectionTarget{PeerNodeID: "p 1", PeerService: proto.PeerServiceHostSSH, Username: "u"}, ErrInvalidTarget},
		{"jump chain too deep", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: tooDeep}, ErrInvalidTarget},
		{"jump missing id", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: []ConnectionHop{{Host: "j.example", Username: "u"}}}, ErrInvalidTarget},
		{"jump duplicate id", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: []ConnectionHop{{ID: "dup", Host: "j1.example", Username: "u"}, {ID: "dup", Host: "j2.example", Username: "u"}}}, ErrInvalidTarget},
		{"jump empty host non-hostSSH", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: []ConnectionHop{{ID: "h1", Username: "u"}}}, ErrInvalidTarget},
		{"jump empty username", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: []ConnectionHop{{ID: "h1", Host: "j.example"}}}, ErrInvalidTarget},
		{"external key cert rejected", StreamKindPTY, ConnectionTarget{Host: "1.1.1.1", Username: "u", ExternalKeys: []ExternalKey{{KeyRef: "k1", PublicKey: "ssh-ed25519-cert-v01@openssh.com AAAA"}}}, ErrInvalidTarget},
		{"offline peer", StreamKindPTY, ConnectionTarget{PeerNodeID: "peer-offline", PeerService: proto.PeerServiceHostSSH, Username: "u"}, ErrRouteUnavailable},
		{"unknown peer", StreamKindPTY, ConnectionTarget{PeerNodeID: "peer-missing", PeerService: proto.PeerServiceHostSSH, Username: "u"}, ErrRouteUnavailable},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := planner.PlanFor(context.Background(), tc.target, tc.kind); !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
		})
	}

	if _, err := planner.Plan(context.Background(), ConnectionTarget{Host: "1.1.1.1", Username: "u", JumpChain: maxChain}); err != nil {
		t.Fatalf("MaxJumpChainHops (%d) should succeed: %v", sshcore.MaxJumpChainHops, err)
	}

	// Caller slices must not be mutated.
	origJump := []ConnectionHop{{ID: " h1 ", Host: " j.example ", Username: " u "}}
	origIDs := []string{"~/.ssh/id_ed25519"}
	origExt := []ExternalKey{{KeyRef: "k1", PublicKey: "ssh-ed25519 AAAA"}}
	plan, err := planner.Plan(context.Background(), ConnectionTarget{Host: " 203.0.113.1 ", Username: " alice ", JumpChain: origJump, IdentityFiles: origIDs, ExternalKeys: origExt})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	plan.Target.JumpChain[0].Host = "mutated"
	plan.Target.IdentityFiles[0] = "mutated"
	plan.Target.ExternalKeys[0].KeyRef = "mutated"
	if origJump[0].Host != " j.example " || origIDs[0] != "~/.ssh/id_ed25519" || origExt[0].KeyRef != "k1" {
		t.Fatal("Plan mutated caller slices")
	}
}
