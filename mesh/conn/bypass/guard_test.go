package bypass

import (
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestUDPBypassGuardAtomicsConcurrencyAndIdleFirstProbe(t *testing.T) {
	t0 := time.Now()
	var clockNs atomic.Int64
	clockNs.Store(t0.UnixNano())

	g := UDPGuard{
		now: func() time.Time { return time.Unix(0, clockNs.Load()) },
	}
	wan := &net.UDPAddr{IP: net.IPv4(1, 1, 1, 1), Port: 3478}
	g.OnBindStateChanged(true)

	// Idle socket bound at T0 sends its first probe burst at T0 + 30s:
	// CheckBlackhole 100ms later MUST NOT false-trip because the window starts at firstProbeAt!
	tFirstBurst := t0.Add(BlackholeWindow + 5*time.Second)
	clockNs.Store(tFirstBurst.UnixNano())
	for i := 0; i < MinProbesForHole; i++ {
		g.OnSendResult(wan, nil, true)
	}
	clockNs.Store(tFirstBurst.Add(100 * time.Millisecond).UnixNano())
	if tripped, _ := g.CheckBlackhole(); tripped {
		t.Fatal("idle bound socket false-tripped blackhole 100ms after first probe burst")
	}
	// After BlackholeWindow elapses since firstProbeAt with 0 rx, it MUST trip cleanly.
	clockNs.Store(tFirstBurst.Add(BlackholeWindow + time.Second).UnixNano())
	if tripped, reason := g.CheckBlackhole(); !tripped || reason == "" {
		t.Fatalf("expected blackhole detection after window since first probe, got tripped=%v reason=%q", tripped, reason)
	}

	// Concurrent atomic hot-path stress test under -race.
	g.Reset()
	g.now = nil
	g.OnBindStateChanged(true)
	var wg sync.WaitGroup
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 200; i++ {
				g.OnSendResult(wan, nil, i%5 == 0)
				if i%3 == 0 {
					g.OnReceive(wan)
				}
				if i%50 == 0 {
					_, _ = g.CheckBlackhole()
				}
			}
		}()
	}
	wg.Wait()
	if g.rxSinceBind.Load() == 0 {
		t.Fatal("expected atomic rxSinceBind counter > 0 after concurrent receives")
	}
}
