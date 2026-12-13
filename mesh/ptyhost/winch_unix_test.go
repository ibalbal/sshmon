//go:build !windows

package ptyhost

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

// Local shells and OpenSSH both use StartWithSpec. Count calls as well as
// observing the signal because Unix may coalesce duplicate SIGWINCHs.
type winchProbe struct {
	Handle
	refreshes int
}

func (p *winchProbe) RefreshSize(cols, rows uint16) error {
	p.refreshes++
	return p.Handle.RefreshSize(cols, rows)
}

func TestUnixPTYRefreshSizeDeliversSIGWINCHWhenUnchanged(t *testing.T) {
	const child = "AIRTTY_TEST_WINCH_CHILD"
	if os.Getenv(child) == "1" {
		signals := make(chan os.Signal, 4)
		signal.Notify(signals, syscall.SIGWINCH)
		fmt.Print("ready!")
		n := 0
		for range signals {
			n++
			fmt.Printf("winch%d!", n)
		}
		return
	}

	bin, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	host := NewHost()
	defer host.CloseAll()
	caller := Caller{Local: true}
	probe := new(winchProbe)
	session := createSession(t, host, caller, "winch", CreateOptions{
		Cols: 80, Rows: 24,
		Spec: LaunchSpec{
			Command: bin, Args: []string{"-test.run=^" + t.Name() + "$"},
			ProcessEnv: append(os.Environ(), child+"=1"),
		},
		Starter: func(cols, rows uint16, spec LaunchSpec) (Handle, error) {
			h, err := StartWithSpec(cols, rows, spec)
			if err != nil {
				return nil, err
			}
			probe.Handle = h
			return probe, nil
		},
	})

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	// Replay from zero each time. Unchanged dimensions need an explicit
	// signal, changed dimensions should get exactly the kernel resize signal.
	var lease string
	for i, step := range []struct {
		cols uint16
		want string
	}{
		{80, "ready!"},
		{80, "ready!winch1!"},
		{100, "ready!winch1!winch2!"},
	} {
		req := proto.StreamOpenRequest{ClientInstanceID: "mac", Cols: step.cols, Rows: 24, ControlLease: lease}
		client := attachTestClient(t, ctx, session, caller, req, i > 0)
		defer client.conn.Close()
		lease = client.resp.ControlLease
		if got := client.readDataContaining(t, step.want, 3*time.Second); got != step.want {
			t.Fatalf("attach %d output = %q, want %q", i, got, step.want)
		}
		if err := client.fw.WriteDetach(); err != nil {
			t.Fatal(err)
		}
		<-client.done // Includes the output pump, so the call count is final.
		if probe.refreshes != i {
			t.Fatalf("after %d resumes, got %d refreshes", i, probe.refreshes)
		}
	}
}
