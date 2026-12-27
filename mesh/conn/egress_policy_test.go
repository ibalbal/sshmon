package conn

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPlannerAndDialerUseSingleEgressPolicy(t *testing.T) {
	t.Run("quick_connect_uses_normalized_host_port_key", func(t *testing.T) {
		prefs := Preferences{
			BypassTUN: false,
			PerHost: map[string]BypassOverride{
				"prod.example.com:2222": proto.BypassOn,
			},
			MeshBypassTUN: false,
			StrictEgress:  true,
		}
		policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(PlatformCaps{BypassTUN: true}, prefs)
		})
		planner := NewPlanner(PlannerConfig{
			Caps:         PlatformCaps{BypassTUN: true},
			Preferences:  func() Preferences { return prefs },
			EgressPolicy: policy,
		})
		plan, err := planner.Plan(context.Background(), ConnectionTarget{
			Host:     "PROD.EXAMPLE.COM",
			Port:     2222,
			Username: "alice",
		})
		if err != nil {
			t.Fatalf("Plan failed: %v", err)
		}
		if !plan.Candidates[0].BypassTUN {
			t.Fatalf("expected PerHost normalized host:port override to enable BypassTUN, got %+v", plan.Candidates[0])
		}

		// Dialer resolves strict mode and canonical host key through the same EgressPolicy.
		var gotOpts bypass.DialOptions
		dialer := NewNetDialer(NetDialerConfig{
			EgressPolicy: policy,
			TCP: func(_ context.Context, _, _ string, o bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				gotOpts = o
				return nil, bypass.Bound{}, bypass.RouteUnavailable(bypass.EgressDirectSSH, "strict bind rejected", nil)
			},
		})
		_, _, err = dialer.Dial(context.Background(), plan)
		if !errors.Is(err, ErrRouteUnavailable) {
			t.Fatalf("Dial err = %v, want ErrRouteUnavailable", err)
		}
		apiErr := ToAPIError(err, "")
		if apiErr.Code != ErrCodeRouteUnavailable || apiErr.Stage != StageRoute {
			t.Fatalf("ToAPIError(strict fail) = %+v, want routeUnavailable/route", apiErr)
		}
		if gotOpts.Purpose != bypass.EgressDirectSSH ||
			gotOpts.Decision.Mode != bypass.EgressBypassStrict ||
			gotOpts.Decision.AllowPublicDNSFallback ||
			gotOpts.Decision.CanonicalHostKey != "prod.example.com:2222" {
			t.Fatalf("unexpected DialOptions = %+v", gotOpts)
		}
	})

	t.Run("mesh_bypass_does_not_enable_direct_ssh_and_per_request_override_honors_strict", func(t *testing.T) {
		prefs := Preferences{
			BypassTUN:     false,
			MeshBypassTUN: true,
			StrictEgress:  true,
		}
		policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(PlatformCaps{BypassTUN: true}, prefs)
		})
		planner := NewPlanner(PlannerConfig{
			Caps:         PlatformCaps{BypassTUN: true},
			Preferences:  func() Preferences { return prefs },
			EgressPolicy: policy,
		})

		plainPlan, err := planner.Plan(context.Background(), ConnectionTarget{
			ServerID: "srv-plain",
			Host:     "203.0.113.10",
			Port:     22,
			Username: "alice",
		})
		if err != nil {
			t.Fatal(err)
		}
		if plainPlan.Candidates[0].BypassTUN {
			t.Fatalf("MeshBypassTUN must not enable direct-SSH BypassTUN: %+v", plainPlan.Candidates[0])
		}

		// Per-request BypassOverride=on under StrictEgress=true must dial in EgressBypassStrict.
		overridePlan, err := planner.Plan(context.Background(), ConnectionTarget{
			ServerID:       "srv-plain",
			Host:           "203.0.113.10",
			Port:           22,
			Username:       "alice",
			BypassOverride: proto.BypassOn,
		})
		if err != nil || !overridePlan.Candidates[0].BypassTUN {
			t.Fatalf("expected BypassOverride=on to enable BypassTUN, got plan=%+v err=%v", overridePlan, err)
		}

		req := BuildConnectionRequest(overridePlan, overridePlan.Candidates[0])
		if req.EgressMode != bypass.EgressBypassStrict || req.AllowPublicDNSFallback {
			t.Fatalf("BuildConnectionRequest did not stamp immutable egress decision: %+v", req)
		}
		var gotDecision bypass.DialEgressDecision
		dialer := NewNetDialer(NetDialerConfig{
			EgressPolicy: policy,
			TCP: func(_ context.Context, _, _ string, o bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				gotDecision = o.Decision
				c1, c2 := net.Pipe()
				_ = c2.Close()
				return c1, bypass.Bound{Index: 6, Name: "en0"}, nil
			},
		})
		c, info, err := dialer.Dial(context.Background(), overridePlan)
		if err != nil {
			t.Fatalf("Dial failed: %v", err)
		}
		_ = c.Close()
		if gotDecision.Mode != bypass.EgressBypassStrict || gotDecision.AllowPublicDNSFallback || !info.BypassTUN || info.Interface != "en0" {
			t.Fatalf("unexpected strict override dial decision=%+v route=%+v", gotDecision, info)
		}
	})

	t.Run("strict_rejects_proxy_command_and_unsupported_platform_without_spawning", func(t *testing.T) {
		sentinel := filepath.Join(t.TempDir(), "proxy-ran")
		prefs := Preferences{
			BypassTUN:    true,
			StrictEgress: true,
		}
		policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(PlatformCaps{OpenSSH: true, BypassTUN: true}, prefs)
		})
		planner := NewPlanner(PlannerConfig{
			Caps:         PlatformCaps{OpenSSH: true, BypassTUN: true},
			Preferences:  func() Preferences { return prefs },
			EgressPolicy: policy,
			SSHConfig: &stubSSHConfigResolver{result: SSHConfigResult{
				ProxyCommand: "touch " + sentinel,
			}},
		})
		if _, err := planner.Plan(context.Background(), ConnectionTarget{
			ServerID:       "srv-proxy",
			Host:           "203.0.113.10",
			Port:           22,
			Username:       "alice",
			SSHConfigAlias: "proxy-host",
		}); !errors.Is(err, ErrRouteUnavailable) {
			t.Fatalf("Planner strict ProxyCommand err = %v, want ErrRouteUnavailable", err)
		}

		// DialHop must also fail closed BEFORE spawning DialCommand.
		dialer := NewNetDialer(NetDialerConfig{EgressPolicy: policy})
		if _, _, err := dialer.DialHop(context.Background(), "203.0.113.10:22", sshcore.TransportHint{
			EgressMode:  bypass.EgressBypassStrict,
			DialCommand: "touch " + sentinel,
		}); !errors.Is(err, ErrRouteUnavailable) {
			t.Fatalf("DialHop strict ProxyCommand err = %v, want ErrRouteUnavailable", err)
		}
		if _, statErr := os.Stat(sentinel); !os.IsNotExist(statErr) {
			t.Fatalf("ProxyCommand executed despite EgressBypassStrict! statErr=%v", statErr)
		}

		// Unsupported platform (iOS: BypassTUN=false) with StrictEgress=true fails closed
		// across global, per-host, per-request BypassOn, and Mesh targets.
		iosCaps := PlatformCaps{OpenSSH: false, BypassTUN: false}
		for name, tc := range map[string]struct {
			prefs  Preferences
			target ConnectionTarget
		}{
			"global_direct_ssh": {
				prefs:  Preferences{BypassTUN: true, StrictEgress: true},
				target: ConnectionTarget{ServerID: "s1", Host: "203.0.113.10", Port: 22, Username: "u"},
			},
			"per_host_direct_ssh": {
				prefs:  Preferences{PerHost: map[string]BypassOverride{"s1": proto.BypassOn}, StrictEgress: true},
				target: ConnectionTarget{ServerID: "s1", Host: "203.0.113.10", Port: 22, Username: "u"},
			},
			"per_request_override": {
				prefs:  Preferences{StrictEgress: true},
				target: ConnectionTarget{ServerID: "s1", Host: "203.0.113.10", Port: 22, Username: "u", BypassOverride: proto.BypassOn},
			},
			"mesh_strict": {
				prefs:  Preferences{MeshBypassTUN: true, StrictEgress: true},
				target: ConnectionTarget{PeerNodeID: "peer-1", PeerService: proto.PeerServiceHostSSH, Username: "u"},
			},
		} {
			iosPolicy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
				return EgressPolicySnapshot(iosCaps, tc.prefs)
			})
			iosPlanner := NewPlanner(PlannerConfig{
				Caps:         iosCaps,
				Preferences:  func() Preferences { return tc.prefs },
				EgressPolicy: iosPolicy,
				PeerLookup:   func(string) (PeerRouteState, bool) { return PeerRouteState{Online: true, Direct: true}, true },
			})
			if _, err := iosPlanner.Plan(context.Background(), tc.target); !errors.Is(err, ErrRouteUnavailable) {
				t.Fatalf("iOS strict %s err = %v, want ErrRouteUnavailable", name, err)
			}
		}
	})

	t.Run("direct_ssh_overrides_never_bleed_into_mesh_host_ssh_or_subnet_plan", func(t *testing.T) {
		prefs := Preferences{
			BypassTUN:     true,
			PerHost:       map[string]BypassOverride{"srv-mesh": proto.BypassOn},
			MeshBypassTUN: false,
			StrictEgress:  true,
		}
		policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(PlatformCaps{BypassTUN: true}, prefs)
		})
		planner := NewPlanner(PlannerConfig{
			Caps:         PlatformCaps{BypassTUN: true},
			Preferences:  func() Preferences { return prefs },
			EgressPolicy: policy,
			PeerLookup:   func(string) (PeerRouteState, bool) { return PeerRouteState{Online: true, Direct: true}, true },
		})
		for _, target := range []ConnectionTarget{
			{ServerID: "srv-mesh", PeerNodeID: "peer-1", PeerService: proto.PeerServiceHostSSH, Username: "alice", BypassOverride: proto.BypassOn},
			{ServerID: "srv-mesh", PeerNodeID: "peer-1", PeerService: proto.PeerServiceSubnet, Host: "10.0.0.5", Port: 22, Username: "alice", BypassOverride: proto.BypassOn},
		} {
			plan, err := planner.Plan(context.Background(), target)
			if err != nil {
				t.Fatalf("mesh Plan(%s) err = %v", target.PeerService, err)
			}
			if plan.Candidates[0].BypassTUN {
				t.Fatalf("mesh %s step.BypassTUN inherited DirectSSH override: %+v", target.PeerService, plan.Candidates[0])
			}
			req := BuildConnectionRequest(plan, plan.Candidates[0])
			if req.BypassTUN || req.EgressMode != bypass.EgressDirectOS || req.CanonicalHostKey != "" {
				t.Fatalf("mesh %s request leaked DirectSSH override: %+v", target.PeerService, req)
			}
		}
	})

	t.Run("privacy_mode_conflict_maps_to_frozen_api_error_code", func(t *testing.T) {
		wrapped := fmt.Errorf("%w: direct path blocked", ErrPrivacyModeConflict)
		if !errors.Is(wrapped, ErrPrivacyModeConflict) {
			t.Fatal("wrapped error does not match ErrPrivacyModeConflict")
		}
		apiErr := ToAPIError(wrapped, "")
		if apiErr.Code != ErrCodePrivacyModeConflict || apiErr.Retryable || apiErr.Stage != StageRoute {
			t.Fatalf("ToAPIError(ErrPrivacyModeConflict) = %+v", apiErr)
		}
	})

	t.Run("unplanned_request_does_not_synthesize_best_effort_over_strict_policy", func(t *testing.T) {
		prefs := Preferences{BypassTUN: true, StrictEgress: true}
		policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(PlatformCaps{BypassTUN: true}, prefs)
		})
		// RoutePlan constructed without Planner (no stamped egress) must leave EgressMode unset
		// so NetDialer consults the single injected EgressPolicy (strict) instead of bestEffort.
		unplanned := RoutePlan{Target: ConnectionTarget{ServerID: "srv-1", Host: "203.0.113.10", Port: 22, Username: "alice"}}
		step := RouteStep{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, BypassTUN: true}
		req := BuildConnectionRequest(unplanned, step)
		if req.EgressMode != "" {
			t.Fatalf("unplanned BuildConnectionRequest synthesized EgressMode=%q, want empty", req.EgressMode)
		}
		var gotMode bypass.EgressMode
		dialer := NewNetDialer(NetDialerConfig{
			EgressPolicy: policy,
			TCP: func(_ context.Context, _, _ string, o bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				gotMode = o.Decision.Mode
				return nil, bypass.Bound{}, bypass.RouteUnavailable(bypass.EgressDirectSSH, "strict", nil)
			},
		})
		_, _, err := dialer.DialHop(context.Background(), "203.0.113.10:22", sshcore.TransportHint{
			BypassTUN:        req.BypassTUN,
			EgressMode:       req.EgressMode,
			CanonicalHostKey: req.CanonicalHostKey,
		})
		if !errors.Is(err, ErrRouteUnavailable) || gotMode != bypass.EgressBypassStrict {
			t.Fatalf("DialHop on unplanned hint: mode=%q err=%v, want bypassStrict/ErrRouteUnavailable", gotMode, err)
		}
	})

	t.Run("preferences_wire_omitempty_backwards_compatibility", func(t *testing.T) {
		base := Preferences{
			BypassTUN:          false,
			PerHost:            map[string]BypassOverride{},
			BypassTUNSupported: true,
		}
		raw, err := json.Marshal(base)
		if err != nil {
			t.Fatal(err)
		}
		var keys map[string]json.RawMessage
		if err := json.Unmarshal(raw, &keys); err != nil {
			t.Fatal(err)
		}
		for _, omitted := range []string{"meshBypassTUN", "strictEgress", "allowPublicDNSFallback"} {
			if _, present := keys[omitted]; present {
				t.Fatalf("false default field %q must be omitted for wire golden backwards compatibility: %s", omitted, raw)
			}
		}

		optIn := Preferences{
			BypassTUN:              true,
			PerHost:                map[string]BypassOverride{"srv-1": proto.BypassOn},
			BypassTUNSupported:     true,
			MeshBypassTUN:          true,
			StrictEgress:           true,
			AllowPublicDNSFallback: true,
		}
		rawOpt, err := json.Marshal(optIn)
		if err != nil {
			t.Fatal(err)
		}
		var decoded Preferences
		if err := json.Unmarshal(rawOpt, &decoded); err != nil {
			t.Fatal(err)
		}
		if !decoded.MeshBypassTUN || !decoded.StrictEgress || !decoded.AllowPublicDNSFallback || !decoded.BypassTUN {
			t.Fatalf("opt-in preferences did not round-trip: %+v", decoded)
		}
	})
}
