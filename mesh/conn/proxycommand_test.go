package conn

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestProxyCommandExpansion(t *testing.T) {
	target := Target{Host: "[2001:db8::8]", Port: 2201, Username: "alice", SSHConfigAlias: "origin"}
	got, err := expandProxyCommand("proxy %h %p %r %n %% %%h", target)
	if err != nil || got != "proxy 2001:db8::8 2201 alice origin % %h" {
		t.Fatalf("expanded %q, %v", got, err)
	}
	for _, bad := range []string{"proxy %", "proxy %Z", "proxy %r"} {
		target.Username = "alice$(unexpected)"
		if _, err := expandProxyCommand(bad, target); !errors.Is(err, ErrInvalidTarget) {
			t.Errorf("accepted invalid expansion %q: %v", bad, err)
		}
	}
}

func TestPlanNativeProxyCommand(t *testing.T) {
	const command = "nc %h %p"
	for _, caps := range []PlatformCaps{{OpenSSH: true, BypassTUN: true}, {OpenSSH: false}} {
		planner := NewPlanner(PlannerConfig{
			Caps: caps,
			SSHConfig: &stubSSHConfigResolver{result: SSHConfigResult{
				Hostname: "10.5.5.5", Port: 2022, ProxyCommand: command, User: "alice",
			}},
			Preferences: func() Preferences { return Preferences{BypassTUN: true} },
		})
		plan, err := planner.Plan(context.Background(), Target{SSHConfigAlias: "alias"})
		if !caps.OpenSSH {
			if !errors.Is(err, ErrOpenSSHUnsupported) || !slices.Equal(ToAPIError(err, "").EngineReasons(), []EngineReason{EngineReasonProxyCommand, EngineReasonPlatformUnsupported}) {
				t.Errorf("unsupported platform: got %q, %v", plan.Reason, err)
			}
			options, err := planner.EngineOptions(context.Background(), Target{SSHConfigAlias: "alias"})
			if err != nil {
				t.Fatal(err)
			}
			if options.SSHCore.Available || !slices.Equal(options.SSHCore.Reasons, []EngineReason{EngineReasonProxyCommand}) {
				t.Errorf("sshcore availability: %+v", options.SSHCore)
			}
			if options.OpenSSH.Available || !slices.Equal(options.OpenSSH.Reasons, []EngineReason{EngineReasonPlatformUnsupported}) {
				t.Errorf("OpenSSH availability: %+v", options.OpenSSH)
			}
			_, err = planner.Plan(context.Background(), Target{SSHConfigAlias: "alias", Engine: EnginePreferSSHCore})
			if ToAPIError(err, "").Code != ErrCodeOpenSSHRequired || !slices.Equal(ToAPIError(err, "").EngineReasons(), []EngineReason{EngineReasonProxyCommand}) {
				t.Errorf("forced sshcore: %v", err)
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		step := plan.Candidates[0]
		if step.Kind != proto.RouteDirect || step.Engine != proto.EngineSSHCore || step.BypassTUN || len(step.Via) != 0 {
			t.Fatalf("unexpected native proxy route %+v", step)
		}
		req := plan.Target.ToConnectionRequest(step)
		if req.DialCommand != "nc 10.5.5.5 2022" {
			t.Fatalf("lost resolved command: %q", req.DialCommand)
		}
		fp := sshcore.ConnectionFingerprint(req)
		req.DialCommand = ""
		if fp == sshcore.ConnectionFingerprint(req) {
			t.Fatal("direct and proxied connections share a pool fingerprint")
		}
		wire, err := json.Marshal(plan)
		if err != nil || strings.Contains(string(wire), "nc 10.5.5.5") || strings.Contains(string(wire), "DialCommand") {
			t.Fatalf("local proxy command leaked into JSON: %s, %v", wire, err)
		}
	}
}

type proxyJumpConfig map[string]SSHConfigResult

func (c proxyJumpConfig) Resolve(_ context.Context, host, _ string) (SSHConfigResult, error) {
	return c[host], nil
}

func TestPlannerNestedProxyJump(t *testing.T) {
	config := proxyJumpConfig{
		"destination": {Hostname: "192.0.2.3", ProxyJump: "alias1,ops@alias2:2222"},
		"alias1":      {Hostname: "192.0.2.1", User: "first", ProxyJump: "outer"},
		"alias2":      {Hostname: "192.0.2.2", User: "ignored", ProxyJump: "also-ignored"},
		"outer":       {Hostname: "192.0.2.4", User: "outer-user", ProxyCommand: "proxy %h %p %r %n"},
	}
	p := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true, BypassTUN: true}, SSHConfig: config})
	target := Target{SSHConfigAlias: "destination", Username: "dest", BypassOverride: proto.BypassOn}
	plan, err := p.Plan(context.Background(), target)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(plan.OpenSSHJumpAliases(), ","); got != "outer,alias1,alias2" {
		t.Fatalf("resolved aliases = %q", got)
	}
	if len(plan.Target.JumpChain) != 3 || plan.Target.JumpChain[2].Port != 2222 || plan.Target.JumpChain[2].Username != "ops" {
		t.Fatalf("resolved hops = %+v", plan.Target.JumpChain)
	}
	step := plan.Candidates[0]
	if step.Kind != proto.RouteJump || step.Engine != proto.EngineOpenSSH || step.BypassTUN ||
		plan.Target.DialCommand != "proxy 192.0.2.4 22 outer-user outer" {
		t.Fatalf("resolved route = %+v, command=%q", step, plan.Target.DialCommand)
	}
	config["outer"] = SSHConfigResult{ProxyJump: "alias1"}
	if _, err := p.Plan(context.Background(), target); !errors.Is(err, ErrInvalidTarget) {
		t.Fatalf("accepted ProxyJump loop: %v", err)
	}
}
