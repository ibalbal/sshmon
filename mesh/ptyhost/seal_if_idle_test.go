package ptyhost

import (
	"errors"
	"testing"

	"sshmon/mesh/internal/testkit"
)

// A host with a session refuses to seal; an idle host seals and then refuses
// every launch, so no session can start after the idle decision.
func TestSealIfIdleRefusesWhileBusyAndBlocksLaunchesOnceSealed(t *testing.T) {
	host := NewHost(WithRingCapacity(4096), WithStarter(func(_, _ uint16, _ LaunchSpec) (Handle, error) {
		return testkit.NewFakePTYHandle(), nil
	}))
	t.Cleanup(host.CloseAll)
	caller := Caller{Local: true}

	if _, _, err := host.GetOrCreate("busy", caller, CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if host.SealIfIdle() {
		t.Fatal("SealIfIdle sealed a host with a live session")
	}
	if _, _, err := host.GetOrCreate("still-open", caller, CreateOptions{}); err != nil {
		t.Fatalf("busy host refused a launch: %v", err)
	}

	host.CloseAll()
	if !host.SealIfIdle() {
		t.Fatal("SealIfIdle refused an idle host")
	}
	if _, _, err := host.GetOrCreate("late", caller, CreateOptions{}); !errors.Is(err, ErrHostSealed) {
		t.Fatalf("launch after SealIfIdle: %v, want ErrHostSealed", err)
	}
	if n := host.ActiveCount(); n != 0 {
		t.Fatalf("sealed host has %d sessions", n)
	}
}
