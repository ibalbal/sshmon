package conn

import (
	"context"
	"fmt"
	"net"
	"reflect"
	"testing"

	"sshmon/mesh/proto"
)

func TestEngineSelectionMatrix(t *testing.T) {
	for _, platform := range []bool{false, true} {
		for _, needsOpenSSH := range []bool{false, true} {
			for _, native := range []bool{false, true} {
				t.Run(fmt.Sprintf("platform=%t/needs=%t/peer=%t", platform, needsOpenSSH, native), func(t *testing.T) {
					testEngineSelection(t, platform, needsOpenSSH, native)
				})
			}
		}
	}
}

func testEngineSelection(t *testing.T, platform, needsOpenSSH, native bool) {
	t.Helper()
	resolver := &stubSSHConfigResolver{result: SSHConfigResult{GSSAPIAuthentication: needsOpenSSH}}
	planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: platform}, SSHConfig: resolver})
	target := ConnectionTarget{Host: "192.0.2.10", Username: "tester", SSHConfigAlias: "alias"}
	want := map[EnginePreference]any{
		EngineAuto: proto.EngineSSHCore, EnginePreferSSHCore: proto.EngineSSHCore,
		EnginePreferOpenSSH: proto.EngineOpenSSH,
	}
	wantReasons := map[EnginePreference][]EngineReason{}
	if needsOpenSSH {
		want[EngineAuto] = proto.EngineOpenSSH
		want[EnginePreferSSHCore] = ErrCodeOpenSSHRequired
		wantReasons[EngineAuto] = []EngineReason{EngineReasonGSSAPI}
		wantReasons[EnginePreferSSHCore] = []EngineReason{EngineReasonGSSAPI}
		wantReasons[EnginePreferOpenSSH] = []EngineReason{EngineReasonGSSAPI}
	}
	if !platform {
		want[EnginePreferOpenSSH] = ErrCodeOpenSSHUnsupported
		wantReasons[EnginePreferOpenSSH] = []EngineReason{EngineReasonPlatformUnsupported}
		if needsOpenSSH {
			want[EngineAuto] = ErrCodeOpenSSHUnsupported
			wantReasons[EngineAuto] = []EngineReason{EngineReasonGSSAPI, EngineReasonPlatformUnsupported}
		}
	}
	if native {
		target.PeerService, target.PeerNodeID = proto.PeerServicePeer, "peer1"
		want[EngineAuto] = proto.EngineNetd
		want[EnginePreferSSHCore], want[EnginePreferOpenSSH] = ErrCodeInvalidRequest, ErrCodeInvalidRequest
		for pref := range want {
			wantReasons[pref] = []EngineReason{EngineReasonMeshPeer}
		}
	}
	want[""], wantReasons[""] = want[EngineAuto], wantReasons[EngineAuto]

	for _, pref := range []EnginePreference{"", EngineAuto, EnginePreferSSHCore, EnginePreferOpenSSH} {
		target.Engine = pref
		plan, err := planner.Plan(context.Background(), target)
		if code, failure := want[pref].(ErrorCode); failure {
			api := ToAPIError(err, "")
			if err == nil || api.Code != code || api.Retryable || !reflect.DeepEqual(api.EngineReasons(), wantReasons[pref]) || len(plan.Candidates) != 0 {
				t.Errorf("engine %q: got plan %+v, error %+v (%v), want %s with %v", pref, plan, api, err, code, wantReasons[pref])
			}
		} else if err != nil || len(plan.Candidates) == 0 || plan.Candidates[0].Engine != want[pref] ||
			!equalEngineReasons(plan.EngineReasons, wantReasons[pref]) {
			t.Errorf("engine %q: got plan %+v, error %v, want %v with %v", pref, plan, err, want[pref], wantReasons[pref])
		}
	}
	if native && resolver.calls != 0 {
		t.Errorf("native peer queried ssh_config %d times", resolver.calls)
	}
}

func equalEngineReasons(a, b []EngineReason) bool {
	return len(a) == 0 && len(b) == 0 || reflect.DeepEqual(a, b)
}

func TestEngineOptionsDoNotDiscoverRoutes(t *testing.T) {
	ctx := context.Background()
	planner := NewPlanner(PlannerConfig{
		Caps:      PlatformCaps{OpenSSH: true},
		SSHConfig: proxyJumpConfig{"enterprise": {Hostname: "outside.example", GSSAPIAuthentication: true}},
		ResolveIP: func(context.Context, string) ([]net.IP, error) {
			t.Fatal("engine options resolved DNS")
			return nil, nil
		},
		PeerLookup: func(string) (PeerRouteState, bool) {
			t.Fatal("engine options looked for a Mesh route")
			return PeerRouteState{}, false
		},
	})
	target := ConnectionTarget{Host: "outside.example", Username: "tester", SSHConfigAlias: "enterprise", Engine: EnginePreferSSHCore}
	want := EngineOptions{
		Auto:    AutomaticEngine{Engine: proto.EngineOpenSSH, Reasons: []EngineReason{EngineReasonGSSAPI}},
		SSHCore: EngineAvailability{Reasons: []EngineReason{EngineReasonGSSAPI}},
		OpenSSH: EngineAvailability{Available: true, Reasons: []EngineReason{}},
	}
	if got, err := planner.EngineOptions(ctx, target); err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("options = %+v, %v, want %+v", got, err, want)
	}
	target.PeerNodeID, target.PeerService, target.Engine = "offline", proto.PeerServicePeer, EngineAuto
	want = nativeEngineOptions(proto.EngineNetd, []EngineReason{EngineReasonMeshPeer})
	if got, err := planner.EngineOptions(ctx, target); err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("native options = %+v, %v, want %+v", got, err, want)
	}
}

func TestForcedSSHCoreKeepsHostSSHForNativeOffloadKinds(t *testing.T) {
	planner := NewPlanner(PlannerConfig{PeerLookup: func(string) (PeerRouteState, bool) {
		return PeerRouteState{LAN: true, SupportsPeerMetrics: true, SupportsPeerPTY: true}, true
	}})
	for _, kind := range []StreamKind{StreamKindMonitor, StreamKindSFTP} {
		for _, engine := range []EnginePreference{EngineAuto, EnginePreferSSHCore} {
			plan, err := planner.PlanFor(context.Background(), ConnectionTarget{
				PeerNodeID: "peer", PeerService: proto.PeerServiceHostSSH, Username: "tester", Engine: engine,
			}, kind)
			want := proto.EngineNetd
			if engine == EnginePreferSSHCore {
				want = proto.EngineSSHCore
			}
			if err != nil || len(plan.Candidates) == 0 || plan.Candidates[0].Engine != want {
				t.Errorf("%s/%s: plan %+v, error %v, want %s", kind, engine, plan, err, want)
			}
		}
	}
}

func TestEngineReasonsAreOrderedAndDeduplicated(t *testing.T) {
	reasons := detectOpenSSHFallback(context.Background(), ConnectionTarget{PrivateKeyPath: "id_ed25519_sk"},
		SSHConfigResult{GSSAPIAuthentication: true, PKCS11Provider: "token.so"}, false, []string{"jump1", "jump2"}, nil, &fido2Probe{})
	want := []EngineReason{EngineReasonProxyJump, EngineReasonFIDO2, EngineReasonGSSAPI, EngineReasonPKCS11}
	if !reflect.DeepEqual(reasons, want) {
		t.Fatalf("reasons = %v, want %v", reasons, want)
	}
}
