package netd

import (
	"context"
	"testing"
)

func TestDaemonCloseStopsWorkerRegistrationAndSignalRestart(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	d := &Daemon{ctx: ctx, cancel: cancel, shutdownCh: make(chan struct{}), session: &persistedSession{}}
	d.ensureSignalLoop()
	if d.sigLoopCancel == nil {
		t.Fatal("signal loop did not start")
	}

	releaseWorker := make(chan struct{})
	if !d.startWorker(func() { <-releaseWorker }) {
		t.Fatal("daemon rejected work before shutdown")
	}
	closed := make(chan error, 1)
	go func() { closed <- d.Close() }()
	<-ctx.Done()

	accepted := d.startWorker(func() {})
	select {
	case err := <-closed:
		close(releaseWorker)
		t.Fatalf("Close returned before the active worker ended: %v", err)
	default:
	}
	close(releaseWorker)
	if err := <-closed; err != nil {
		t.Fatal(err)
	}
	if accepted {
		t.Fatal("daemon registered work during shutdown")
	}

	d.ensureSignalLoop()
	if d.sigLoopCancel != nil {
		t.Fatal("the signal loop restarted after daemon Close returned")
	}
}
