package ptyhost

import (
	"errors"
	"testing"

	"sshmon/mesh/internal/testkit"
)

func sealTestHost(t *testing.T) *Host {
	t.Helper()
	host := NewHost(WithRingCapacity(4096), WithStarter(func(_, _ uint16, _ LaunchSpec) (Handle, error) {
		return testkit.NewFakePTYHandle(), nil
	}))
	t.Cleanup(host.CloseAll)
	return host
}

// An idle host seals (SealIfSessionsAre(nil)) and then refuses every launch,
// so no session can start after the decision; a busy host refuses to seal.
func TestSealIfSessionsAreNilSealsOnlyAnIdleHost(t *testing.T) {
	host := sealTestHost(t)
	caller := Caller{Local: true}
	if _, _, err := host.GetOrCreate("busy", caller, CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if host.SealIfSessionsAre(nil) {
		t.Fatal("sealed a host with a live session as idle")
	}
	if _, _, err := host.GetOrCreate("still-open", caller, CreateOptions{}); err != nil {
		t.Fatalf("busy host refused a launch: %v", err)
	}

	host.CloseAll()
	if !host.SealIfSessionsAre(nil) {
		t.Fatal("refused to seal an idle host")
	}
	if _, _, err := host.GetOrCreate("late", caller, CreateOptions{}); !errors.Is(err, ErrHostSealed) {
		t.Fatalf("launch after the seal: %v, want ErrHostSealed", err)
	}
	if n := host.ActiveCount(); n != 0 {
		t.Fatalf("sealed host has %d sessions", n)
	}
}

// A confirmed restart seals only when the live sessions are exactly the ones
// the user confirmed, in any order; one more, one fewer or another one refuses.
func TestSealIfSessionsAreMatchesTheExactSet(t *testing.T) {
	host := sealTestHost(t)
	caller := Caller{Local: true}
	for _, id := range []string{"one", "two"} {
		if _, _, err := host.GetOrCreate(id, caller, CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	for _, confirmed := range [][]string{{"one"}, {"one", "two", "three"}, {"one", "three"}, {"one", "one"}, nil} {
		if host.SealIfSessionsAre(confirmed) {
			t.Fatalf("sealed for confirmed %v with live [one two]", confirmed)
		}
	}
	if _, _, err := host.GetOrCreate("three", caller, CreateOptions{}); err != nil {
		t.Fatalf("refused seals must leave the host open: %v", err)
	}
	host.TerminateSession("three")
	if got := host.SessionIDs(); len(got) != 2 || got[0] != "one" || got[1] != "two" {
		t.Fatalf("SessionIDs = %v, want sorted [one two]", got)
	}
	if !host.SealIfSessionsAre([]string{"two", "one"}) {
		t.Fatal("refused the exact confirmed set")
	}
	if _, _, err := host.GetOrCreate("late", caller, CreateOptions{}); !errors.Is(err, ErrHostSealed) {
		t.Fatalf("launch after the seal: %v, want ErrHostSealed", err)
	}
}

// A launch in progress is a session the user has not confirmed: no seal.
func TestSealIfSessionsAreRefusesWhileALaunchIsReserved(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	host := NewHost(WithRingCapacity(4096), WithStarter(func(_, _ uint16, _ LaunchSpec) (Handle, error) {
		close(started)
		<-release
		return testkit.NewFakePTYHandle(), nil
	}))
	t.Cleanup(host.CloseAll)
	done := make(chan error, 1)
	go func() {
		_, _, err := host.GetOrCreate("launching", Caller{Local: true}, CreateOptions{})
		done <- err
	}()
	<-started
	if host.SealIfSessionsAre(nil) {
		t.Fatal("sealed while a launch held a reservation")
	}
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}
