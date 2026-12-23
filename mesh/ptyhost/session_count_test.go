package ptyhost

import (
	"errors"
	"slices"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
)

func TestHostSessionCountChanged(t *testing.T) {
	var counts []int
	var host *Host
	startErr := errors.New("launch failed")
	host = NewHost(
		WithRingCapacity(4096),
		WithStarter(func(_, _ uint16, spec LaunchSpec) (Handle, error) {
			if spec.Command == "/failed" {
				return nil, startErr
			}
			return testkit.NewFakePTYHandle(), nil
		}),
		WithSessionCountChanged(func() {
			counts = append(counts, host.ActiveCount())
		}),
	)
	t.Cleanup(host.CloseAll)

	caller := Caller{Local: true}
	first, reused, err := host.GetOrCreate("first", caller, CreateOptions{})
	if err != nil || reused {
		t.Fatalf("create first session: reused=%v, err=%v", reused, err)
	}
	if got, reused, err := host.GetOrCreate("first", caller, CreateOptions{}); err != nil || !reused || got != first {
		t.Fatalf("reuse first session: reused=%v, err=%v, same=%v", reused, err, got == first)
	}
	if _, _, err := host.GetOrCreate("failed", caller, CreateOptions{Spec: LaunchSpec{Command: "/failed"}}); !errors.Is(err, startErr) {
		t.Fatalf("failed launch: got %v, want %v", err, startErr)
	}
	// A failed launch releases its reservation, which notifies too: a waiter
	// for an idle host (netd's restart) must see the launch end.
	if !slices.Equal(counts, []int{1, 1}) {
		t.Fatalf("create, reuse and failed launch notifications = %v, want [1 1]", counts)
	}

	second, reused, err := host.GetOrCreate("second", caller, CreateOptions{})
	if err != nil || reused {
		t.Fatalf("create second session: reused=%v, err=%v", reused, err)
	}
	host.TerminateSession("absent")
	host.CloseSessionClean("first", second)
	host.Remove("first", second)
	if !slices.Equal(counts, []int{1, 1, 2}) {
		t.Fatalf("mismatched or missing removals emitted notifications: %v", counts)
	}

	host.CloseAll()
	host.CloseAll()
	host.TerminateIfMatch("first", first)
	if !slices.Equal(counts, []int{1, 1, 2, 0}) {
		t.Fatalf("batch removal and repeated cleanup notifications = %v, want [1 1 2 0]", counts)
	}
}

func TestHostSessionCountChangedOnExitExpiry(t *testing.T) {
	process := testkit.NewFakePTYHandle()
	counts := make(chan int, 4)
	var host *Host
	host = NewHost(
		WithRingCapacity(4096),
		WithStarter(func(_, _ uint16, _ LaunchSpec) (Handle, error) { return process, nil }),
		WithSessionCountChanged(func() { counts <- host.ActiveCount() }),
	)
	host.exitedTTL = time.Millisecond
	t.Cleanup(host.CloseAll)

	if _, reused, err := host.GetOrCreate("exits", Caller{Local: true}, CreateOptions{}); err != nil || reused {
		t.Fatalf("create: reused=%v, err=%v", reused, err)
	}
	select {
	case got := <-counts:
		if got != 1 {
			t.Fatalf("session count after creation = %d, want 1", got)
		}
	default:
		t.Fatal("missing notification for session creation")
	}
	process.Finish(0)
	select {
	case got := <-counts:
		if got != 0 {
			t.Fatalf("session count after expiry = %d, want 0", got)
		}
	case <-time.After(time.Second):
		t.Fatal("missing notification for exit expiry")
	}
	host.CloseAll()
	select {
	case got := <-counts:
		t.Fatalf("duplicate removal notification: %d", got)
	default:
	}
}
