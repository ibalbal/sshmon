package adapters_test

import (
	"reflect"
	"sync"
	"testing"

	"sshmon/mesh/agent"
	"sshmon/mesh/agent/adapters"
	"sshmon/mesh/agent/adapters/claude"
	"sshmon/mesh/proto"
)

func TestNewDefaultRegistry(t *testing.T) {
	reg, err := adapters.NewDefaultRegistry()
	if err != nil {
		t.Fatalf("NewDefaultRegistry() error = %v", err)
	}

	wantIDs := []string{"agy", "claude", "codex", "gemini", "opencode"}
	if got := reg.IDs(); !reflect.DeepEqual(got, wantIDs) {
		t.Fatalf("IDs() = %v, want %v", got, wantIDs)
	}

	cases := []struct {
		id     string
		binary string
		kind   proto.AgentKind
	}{
		{id: "claude", binary: "claude", kind: proto.AgentKind("claude")},
		{id: "codex", binary: "codex", kind: proto.AgentKind("codex")},
		{id: "gemini", binary: "gemini", kind: proto.AgentKind("gemini")},
		{id: "agy", binary: "agy", kind: proto.AgentKind("agy")},
		{id: "opencode", binary: "opencode", kind: proto.AgentKind("opencode")},
	}
	for _, tc := range cases {
		a, ok := reg.Get(tc.id)
		if !ok || a == nil {
			t.Fatalf("Get(%q) not found", tc.id)
		}
		m := a.Manifest()
		if err := m.Validate(); err != nil {
			t.Fatalf("Manifest(%q).Validate() error = %v", tc.id, err)
		}
		if !m.Capabilities.BlockingApproval {
			t.Fatalf("Manifest(%q).Capabilities.BlockingApproval = false, want true", tc.id)
		}
		byBin, ok := reg.FindByBinary(tc.binary)
		if !ok || byBin.Manifest().ID != tc.id {
			t.Fatalf("FindByBinary(%q) = (%v, %v), want id %q", tc.binary, byBin, ok, tc.id)
		}
		byKind := reg.FindByAgentKind(tc.kind)
		if len(byKind) != 1 || byKind[0].Manifest().ID != tc.id {
			t.Fatalf("FindByAgentKind(%q) returned %d adapter(s), want 1 with id %q", tc.kind, len(byKind), tc.id)
		}
	}
}

func TestRegisterBuiltinsErrors(t *testing.T) {
	if err := adapters.RegisterBuiltins(nil); err == nil {
		t.Fatal("RegisterBuiltins(nil) = nil, want error")
	}

	reg, err := adapters.NewDefaultRegistry()
	if err != nil {
		t.Fatalf("NewDefaultRegistry() error = %v", err)
	}
	if err := adapters.RegisterBuiltins(reg); err == nil {
		t.Fatal("second RegisterBuiltins(reg) = nil, want duplicate error")
	}

	partial := agent.NewRegistry()
	ca, err := claude.New()
	if err != nil {
		t.Fatalf("claude.New() error = %v", err)
	}
	if err := partial.Register(ca); err != nil {
		t.Fatalf("partial.Register(claude) error = %v", err)
	}
	if err := adapters.RegisterBuiltins(partial); err == nil {
		t.Fatal("RegisterBuiltins(partial) = nil, want duplicate error")
	}
	if got, want := partial.IDs(), []string{"claude"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("partial.IDs() after conflict = %v, want %v (no partial insert)", got, want)
	}
}

func TestNewDefaultRegistryConcurrent(t *testing.T) {
	var wg sync.WaitGroup
	errs := make(chan error, 8)
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			reg, err := adapters.NewDefaultRegistry()
			if err != nil {
				errs <- err
				return
			}
			if len(reg.IDs()) != 5 {
				t.Errorf("len(reg.IDs()) = %d, want 5", len(reg.IDs()))
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent NewDefaultRegistry() error = %v", err)
	}
}
