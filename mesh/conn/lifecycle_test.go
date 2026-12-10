package conn

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func newFakeClock() *fakeClock               { return &fakeClock{t: time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)} }
func (c *fakeClock) Now() time.Time          { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *fakeClock) Advance(d time.Duration) { c.mu.Lock(); c.t = c.t.Add(d); c.mu.Unlock() }

type stubTimeoutErr struct{}

func (stubTimeoutErr) Error() string   { return "net timeout" }
func (stubTimeoutErr) Timeout() bool   { return true }
func (stubTimeoutErr) Temporary() bool { return true }

func must(t *testing.T, ok bool, msg string, args ...any) {
	t.Helper()
	if !ok {
		t.Fatalf(msg, args...)
	}
}

func waitState(t *testing.T, ch <-chan StateEvent, want SessionState) StateEvent {
	t.Helper()
	timer := time.NewTimer(2 * time.Second)
	defer timer.Stop()
	for {
		select {
		case ev, ok := <-ch:
			must(t, ok, "state chan closed waiting for %q", want)
			if ev.State == want {
				return ev
			}
		case <-timer.C:
			t.Fatalf("timed out waiting for state %q", want)
		}
	}
}

func requireSignal(t *testing.T, ch <-chan struct{}, timeout time.Duration, msg string) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(timeout):
		t.Fatal(msg)
	}
}

func TestBackoffDelayAndPolicyCopy(t *testing.T) {
	lc := NewLifecycle(LifecycleConfig{})
	defer lc.Close()
	p := lc.Policy()
	forwards := lc.ForwardReconnectPolicy()
	must(t, slices.Equal(p.BackoffSeconds, []int{1, 2, 4, 8, 16}) && p.StableResetSeconds == 30, "unexpected policy: %+v", p)
	must(t, forwards.StableReset == 30*time.Second, "forward stable reset = %v", forwards.StableReset)
	p.BackoffSeconds[0] = 999
	must(t, lc.Policy().BackoffSeconds[0] == 1, "Policy() aliased BackoffSeconds")
	for i, sec := range []int{1, 2, 4, 8, 16, 16, 16} {
		want := time.Duration(sec) * time.Second
		lifecycleDelay, forwardDelay := lc.BackoffDelay(i+1), forwards.BackoffDelay(i+1)
		must(t, lifecycleDelay == want && forwardDelay == want, "attempt %d: lifecycle %v, forwards %v, want %v", i+1, lifecycleDelay, forwardDelay, want)
	}
	must(t, lc.BackoffDelay(0) == time.Second && !lc.ShouldResetBackoff(29*time.Second) && lc.ShouldResetBackoff(30*time.Second), "clamp/reset boundary failed")
}

func TestStableResetAndShortDropBackoff(t *testing.T) {
	clk := newFakeClock()
	lc := NewLifecycle(LifecycleConfig{Now: clk.Now})
	defer lc.Close()
	rt := RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 10}
	lc.RegisterSession("s1", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { return rt, nil }})
	stCh, unsub := lc.States("s1")
	defer unsub()
	lc.MarkConnected("s1", rt)
	waitState(t, stCh, SessionStateConnected)

	for _, s := range []struct {
		wait             time.Duration
		attempt, retryIn int
	}{{5 * time.Second, 1, 1}, {5 * time.Second, 2, 2}, {5 * time.Second, 3, 4}, {30 * time.Second, 1, 1}} {
		clk.Advance(s.wait)
		done := make(chan error, 1)
		go func() { done <- lc.RunReconnect(context.Background(), "s1", io.EOF, nil) }()
		ev := waitState(t, stCh, SessionStateReconnecting)
		must(t, ev.Attempt == s.attempt && ev.RetryInSeconds == s.retryIn, "after %v: got %d/%ds want %d/%ds", s.wait, ev.Attempt, ev.RetryInSeconds, s.attempt, s.retryIn)
		must(t, lc.ReconnectNow("s1"), "ReconnectNow returned false")
		waitState(t, stCh, SessionStateConnecting)
		waitState(t, stCh, SessionStateConnected)
		must(t, <-done == nil, "RunReconnect failed")
	}
}

func TestErrorClassificationAndNoRetry(t *testing.T) {
	for _, tc := range []struct {
		err   error
		class ErrorClass
		retry bool
	}{
		{nil, ErrorClassTransient, false},
		{sshcore.ErrAuthFailed, ErrorClassAuth, false},
		{sshcore.ErrPassphraseRequired, ErrorClassAuth, false},
		{&ssh.PassphraseMissingError{}, ErrorClassAuth, false},
		{errors.New("ssh: unable to authenticate"), ErrorClassAuth, false},
		{errors.New("ssh: no supported methods remain"), ErrorClassAuth, false},
		{APIError{Code: ErrCodeAuthRequired}, ErrorClassAuth, false},
		{sshcore.ErrHostKeyUnknown, ErrorClassHostIdentity, false},
		{sshcore.ErrHostKeyChanged, ErrorClassHostIdentity, false},
		{ErrHostKeyRevoked, ErrorClassHostIdentity, false},
		{sshcore.ErrHostTrustRejected, ErrorClassHostIdentity, false},
		{&knownhosts.RevokedError{}, ErrorClassHostIdentity, false},
		{&knownhosts.KeyError{}, ErrorClassHostIdentity, false},
		{&knownhosts.KeyError{Want: []knownhosts.KnownKey{{Filename: "kh"}}}, ErrorClassHostIdentity, false},
		{&APIError{Code: ErrCodeHostKeyChanged}, ErrorClassHostIdentity, false},
		{context.Canceled, ErrorClassTransient, false},
		{ErrOpenSSHUnsupported, ErrorClassTransient, false},
		{io.EOF, ErrorClassTransient, true},
		{context.DeadlineExceeded, ErrorClassTransient, true},
		{ErrRouteUnavailable, ErrorClassTransient, true},
	} {
		must(t, ClassifyError(tc.err) == tc.class && ShouldRetry(tc.err) == tc.retry, "%v: got (%q,%v) want (%q,%v)", tc.err, ClassifyError(tc.err), ShouldRetry(tc.err), tc.class, tc.retry)
	}

	lc := NewLifecycle(LifecycleConfig{})
	defer lc.Close()
	var calls atomic.Int32
	lc.RegisterSession("auth", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { calls.Add(1); return RouteInfo{}, nil }})
	stCh, unsub := lc.States("auth")
	defer unsub()
	for _, e := range []error{sshcore.ErrAuthFailed, sshcore.ErrPassphraseRequired, sshcore.ErrHostKeyUnknown, sshcore.ErrHostKeyChanged, ErrHostKeyRevoked, sshcore.ErrHostTrustRejected, &knownhosts.RevokedError{}} {
		must(t, errors.Is(lc.RunReconnect(context.Background(), "auth", e, nil), e), "expected %v", e)
		ev := waitState(t, stCh, SessionStateFailed)
		must(t, ev.Error != nil && !ev.Error.Retryable, "expected non-retryable failed state: %+v", ev)
	}
	must(t, calls.Load() == 0, "expected 0 reconnect calls, got %d", calls.Load())
}

func TestExitCodeAndCloseDuringReconnect(t *testing.T) {
	lc := NewLifecycle(LifecycleConfig{})
	defer lc.Close()
	var calls atomic.Int32
	lc.RegisterSession("z", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { calls.Add(1); return RouteInfo{}, nil }})
	zCh, uz := lc.States("z")
	defer uz()
	zero, nonZero := 0, 137
	must(t, lc.RunReconnect(context.Background(), "z", io.EOF, &zero) == nil, "exit 0 returned error")
	ev := waitState(t, zCh, SessionStateClosed)
	must(t, ev.ExitCode != nil && *ev.ExitCode == 0 && calls.Load() == 0 && !lc.ReconnectNow("z"), "exit 0 mismatch: %+v", ev)

	rt := RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 5}
	lc.RegisterSession("nz", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { calls.Add(1); return rt, nil }})
	nzCh, unz := lc.States("nz")
	defer unz()
	done := make(chan error, 1)
	go func() { done <- lc.RunReconnect(context.Background(), "nz", io.EOF, &nonZero) }()
	waitState(t, nzCh, SessionStateReconnecting)
	lc.ReconnectNow("nz")
	waitState(t, nzCh, SessionStateConnected)
	must(t, <-done == nil && calls.Load() == 1, "non-zero exit reconnect failed")

	lc.RegisterSession("cl", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { return rt, nil }})
	clCh, ucl := lc.States("cl")
	defer ucl()
	go func() { done <- lc.RunReconnect(context.Background(), "cl", io.EOF, nil) }()
	waitState(t, clCh, SessionStateReconnecting)
	lc.CloseSession("cl", nil)
	waitState(t, clCh, SessionStateClosed)
	must(t, errors.Is(<-done, context.Canceled), "expected context.Canceled on close")
}

func TestEnvironmentSleepWakeAndNetworkChanged(t *testing.T) {
	clk := newFakeClock()
	var slept, woke, netChg, probes, recCalls atomic.Int32
	probedCh := make(chan struct{}, 8)
	var lc *SessionLifecycle
	lc = NewLifecycle(LifecycleConfig{
		WakeSettle: 50 * time.Millisecond, RecentOutputGrace: 5 * time.Second, Now: clk.Now,
		OnSleep:          func() { _ = lc.IsSleeping(); slept.Add(1) },
		OnWake:           func() { _ = lc.IsSleeping(); woke.Add(1) },
		OnNetworkChanged: func() { _ = lc.IsSleeping(); netChg.Add(1) },
	})
	defer lc.Close()

	rt := RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 20}
	lc.RegisterSession("active", SessionHooks{Probe: func(context.Context) (int, error) { probes.Add(1); probedCh <- struct{}{}; return 12, nil }})
	lc.MarkConnected("active", rt)
	clk.Advance(10 * time.Second)

	lc.NotifyEnvironment(EnvWake)
	time.Sleep(15 * time.Millisecond)
	lc.NotifyEnvironment(EnvSleep)
	time.Sleep(70 * time.Millisecond)
	probed, _ := lc.ProbeSession(context.Background(), "active")
	lc.NotifyEnvironment(EnvNetworkChanged)
	time.Sleep(15 * time.Millisecond)
	must(t, lc.IsSleeping() && !probed && probes.Load() == 0, "sleep failed to cancel/block probing: %d", probes.Load())

	lc.RegisterSession("rec", SessionHooks{Reconnect: func(context.Context) (RouteInfo, error) { recCalls.Add(1); return rt, nil }})
	recDone := make(chan error, 1)
	go func() { recDone <- lc.RunReconnect(context.Background(), "rec", io.EOF, nil) }()
	time.Sleep(25 * time.Millisecond)
	must(t, recCalls.Load() == 0, "reconnect ran during sleep")
	wakeAt := time.Now()
	lc.NotifyEnvironment(EnvWake)
	select {
	case err := <-recDone:
		must(t, err == nil, "recDone err: %v", err)
	case <-time.After(300 * time.Millisecond):
		t.Fatal("EnvWake did not immediately nudge reconnecting session")
	}
	requireSignal(t, probedCh, time.Second, "wake-settle probe did not fire")
	must(t, time.Since(wakeAt) >= 35*time.Millisecond, "wake-settle probe fired early")

	// Mid-backoff EnvSleep pauses an awake backoff timer until EnvWake.
	stCh, us := lc.States("rec")
	defer us()
	recCalls.Store(0)
	go func() { recDone <- lc.RunReconnect(context.Background(), "rec", io.EOF, nil) }()
	waitState(t, stCh, SessionStateReconnecting)
	lc.NotifyEnvironment(EnvSleep)
	time.Sleep(50 * time.Millisecond)
	must(t, recCalls.Load() == 0, "mid-backoff reconnect fired while sleeping")
	lc.NotifyEnvironment(EnvWake)
	must(t, <-recDone == nil && recCalls.Load() == 1, "post-sleep wake reconnect failed")

	clk.Advance(10 * time.Second)
	lc.NotifyEnvironment(EnvNetworkChanged)
	requireSignal(t, probedCh, 300*time.Millisecond, "networkChanged did not probe immediately")
	must(t, slept.Load() == 2 && woke.Load() == 3 && netChg.Load() == 2, "hook counts: %d/%d/%d", slept.Load(), woke.Load(), netChg.Load())
}

func TestProbeGraceFailuresCoalesceAndOpenSSHRTT(t *testing.T) {
	clk := newFakeClock()
	lc := NewLifecycle(LifecycleConfig{RecentOutputGrace: 5 * time.Second, ProbeTimeout: 25 * time.Millisecond, ProbeMaxFailures: 2, Now: clk.Now})
	defer lc.Close()

	var failNext, blockOnProbe atomic.Bool
	var needCalls, probeCount atomic.Int32
	block := make(chan struct{})
	lc.RegisterSession("s1", SessionHooks{
		Probe: func(ctx context.Context) (int, error) {
			probeCount.Add(1)
			if blockOnProbe.Load() {
				<-block
			}
			if failNext.Load() {
				return -1, io.EOF
			}
			return 27, nil
		},
		OnNeedReconnect: func(error) { needCalls.Add(1) },
	})
	rtCh, ur := lc.Routes("s1")
	defer ur()
	stCh, us := lc.States("s1")
	defer us()
	lc.MarkConnected("s1", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 15})
	<-rtCh
	waitState(t, stCh, SessionStateConnected)

	clk.Advance(4 * time.Second)
	p, _ := lc.ProbeSession(context.Background(), "s1")
	must(t, !p, "expected skip during RecentOutputGrace")

	clk.Advance(2 * time.Second)
	blockOnProbe.Store(true)
	go lc.ProbeSession(context.Background(), "s1")
	time.Sleep(15 * time.Millisecond)
	p, _ = lc.ProbeSession(context.Background(), "s1")
	must(t, !p, "expected concurrent probe coalesced")
	blockOnProbe.Store(false)
	close(block)
	must(t, (<-rtCh).RTTms == 27 && probeCount.Load() == 1, "unexpected rtt or probe count %d", probeCount.Load())

	failNext.Store(true)
	clk.Advance(6 * time.Second)
	_, _ = lc.ProbeSession(context.Background(), "s1")
	must(t, needCalls.Load() == 0, "triggered on 1st failure")
	lc.RecordOutput("s1")
	clk.Advance(6 * time.Second)
	cCtx, cancel := context.WithCancel(context.Background())
	cancel()
	_, _ = lc.ProbeSession(cCtx, "s1")
	_, _ = lc.ProbeSession(context.Background(), "s1")
	must(t, needCalls.Load() == 0, "RecordOutput/cancel did not reset streak")
	_, _ = lc.ProbeSession(context.Background(), "s1")
	ev := waitState(t, stCh, SessionStateReconnecting)
	must(t, needCalls.Load() == 1 && ev.Attempt == 1 && ev.RetryInSeconds == 1, "bad reconnect event: %+v", ev)

	// Probe timeout counts as failure; non-retryable probe error transitions to failed without OnNeedReconnect.
	lc.RegisterSession("to", SessionHooks{
		Probe: func(ctx context.Context) (int, error) { <-ctx.Done(); return -1, ctx.Err() },
	})
	lc.MarkConnected("to", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 5})
	toCh, uto := lc.States("to")
	defer uto()
	clk.Advance(6 * time.Second)
	_, _ = lc.ProbeSession(context.Background(), "to")
	_, _ = lc.ProbeSession(context.Background(), "to")
	waitState(t, toCh, SessionStateReconnecting)

	var nrNeed atomic.Int32
	lc.RegisterSession("nr", SessionHooks{
		Probe:           func(context.Context) (int, error) { return -1, sshcore.ErrAuthFailed },
		OnNeedReconnect: func(error) { nrNeed.Add(1) },
	})
	lc.MarkConnected("nr", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 5})
	nrCh, unr := lc.States("nr")
	defer unr()
	clk.Advance(6 * time.Second)
	_, _ = lc.ProbeSession(context.Background(), "nr")
	_, _ = lc.ProbeSession(context.Background(), "nr")
	waitState(t, nrCh, SessionStateFailed)
	must(t, nrNeed.Load() == 0, "OnNeedReconnect called for auth error")

	// OpenSSH and RouteLocal always keep RTTms = -1.
	lc.RegisterSession("ssh", SessionHooks{Probe: func(context.Context) (int, error) { return 42, nil }})
	lc.MarkConnected("ssh", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineOpenSSH, RTTms: 99})
	sshCh, ussh := lc.Routes("ssh")
	defer ussh()
	must(t, (<-sshCh).RTTms == -1, "openssh initial RTTms != -1")
	clk.Advance(6 * time.Second)
	_, _ = lc.ProbeSession(context.Background(), "ssh")
	must(t, (<-sshCh).RTTms == -1, "openssh probed RTTms != -1")
	lc.PublishRoute("loc", RouteInfo{Kind: proto.RouteLocal, RTTms: 3})
	locCh, uloc := lc.Routes("loc")
	defer uloc()
	must(t, (<-locCh).RTTms == -1, "local RTTms != -1")
}

func TestPubSubReplayIsolationSlowEvictionAndRTTRefresh(t *testing.T) {
	clk := newFakeClock()
	lc := NewLifecycle(LifecycleConfig{SubscriberBuffer: 2, RTTInterval: 15 * time.Millisecond, RecentOutputGrace: 5 * time.Second, Now: clk.Now})
	defer lc.Close()

	var obsMu sync.Mutex
	var allR []RouteEvent
	var allS []StateEvent
	stopObs := lc.ObserveSessionEvents(
		func(ev RouteEvent) { obsMu.Lock(); allR = append(allR, ev); obsMu.Unlock() },
		func(ev StateEvent) { obsMu.Lock(); allS = append(allS, ev); obsMu.Unlock() },
		func(string) {},
	)
	defer stopObs()
	via := []string{"jump1"}
	lc.MarkConnected("b", RouteInfo{Kind: proto.RouteJump, Engine: proto.EngineSSHCore, Via: via, RTTms: 8})
	via[0] = "mutated"
	lc.MarkConnected("a", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 4})

	rb, urb := lc.Routes("b")
	defer urb()
	sb, usb := lc.States("b")
	defer usb()
	r := <-rb
	s := <-sb
	must(t, r.RTTms == 8 && slices.Equal(r.Via, []string{"jump1"}), "bad replayed route: %+v", r)
	must(t, s.State == SessionStateConnected && s.SessionID == "b", "bad replayed state: %+v", s)
	obsMu.Lock()
	must(t, len(allS) == 2 && allS[0].SessionID == "b" && allS[1].SessionID == "a", "observed states: %+v", allS)
	must(t, len(allR) == 2 && allR[0].SessionID == "b" && slices.Equal(allR[0].Route.Via, []string{"jump1"}), "observed routes: %+v", allR)
	obsMu.Unlock()

	slow, uslow := lc.Routes("a")
	for i := range 5 {
		lc.PublishRoute("a", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: i})
	}
	for range slow {
	}
	uslow()
	uslow()
	select {
	case leak := <-rb:
		t.Fatalf("session isolation broken: %+v", leak)
	default:
	}

	var rttCalls atomic.Int32
	lc.RegisterSession("rtt", SessionHooks{Probe: func(context.Context) (int, error) { rttCalls.Add(1); clk.Advance(6 * time.Second); return 19, nil }})
	lc.MarkConnected("rtt", RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: 5})
	clk.Advance(6 * time.Second)
	done := make(chan struct{})
	go func() { lc.RunRTTRefresh(context.Background(), "rtt"); close(done) }()
	time.Sleep(55 * time.Millisecond)
	lc.CloseSession("rtt", nil)
	<-done
	must(t, rttCalls.Load() > 0, "RunRTTRefresh did not probe")
	lc.UnregisterSession("a")
	must(t, !lc.ReconnectNow("a"), "ReconnectNow true after UnregisterSession")
	lc.Close()
	lc.Close()
}

func TestToAPIErrorAndSanitize(t *testing.T) {
	wrapped := fmt.Errorf("wrap: %w", APIError{Code: ErrCodeAuthFailed, Message: "bad password=hunter2", Retryable: true})
	g := ToAPIError(wrapped, StageAuth)
	must(t, g.Code == ErrCodeAuthFailed && !g.Retryable && g.Stage == StageAuth && !strings.Contains(g.Message, "hunter2"), "wrapped: %+v", g)
	must(t, ToAPIError(APIError{Code: ErrCodeAuthFailed, Stage: StageHandshake, Message: "x"}, StageAuth).Stage == StageHandshake, "existing stage overwritten")
	must(t, SanitizeErrorMessage("permission denied (publickey,password)") == "permission denied (publickey,password)", "plain auth msg mangled")
	for _, c := range []struct {
		err   error
		code  ErrorCode
		stage ErrorStage
	}{
		{ErrHostKeyRevoked, ErrCodeHostKeyRevoked, StageHostIdentity},
		{&knownhosts.RevokedError{}, ErrCodeHostKeyRevoked, StageHostIdentity},
		{sshcore.ErrHostKeyChanged, ErrCodeHostKeyChanged, StageHostIdentity},
		{sshcore.ErrHostKeyUnknown, ErrCodeHostKeyUnknown, StageHostIdentity},
		{&knownhosts.KeyError{Want: []knownhosts.KnownKey{{Filename: "k"}}}, ErrCodeHostKeyChanged, StageHostIdentity},
		{&knownhosts.KeyError{}, ErrCodeHostKeyUnknown, StageHostIdentity},
		{fmt.Errorf("%w: changed", sshcore.ErrHostTrustRejected), ErrCodeHostKeyChanged, StageHostIdentity},
		{fmt.Errorf("%w: revoked", sshcore.ErrHostTrustRejected), ErrCodeHostKeyRevoked, StageHostIdentity},
		{sshcore.ErrHostTrustRejected, ErrCodeHostKeyUnknown, StageHostIdentity},
		{sshcore.ErrPassphraseRequired, ErrCodeAuthRequired, StageAuth},
		{sshcore.ErrAuthFailed, ErrCodeAuthFailed, StageAuth},
		{sshcore.ErrPromptCancelled, ErrCodeCancelled, ""},
		{context.Canceled, ErrCodeCancelled, ""},
		{sshcore.ErrPromptTimedOut, ErrCodeTimedOut, ""},
		{context.DeadlineExceeded, ErrCodeTimedOut, ""},
		{stubTimeoutErr{}, ErrCodeTimedOut, ""},
		{ErrOpenSSHUnsupported, ErrCodeOpenSSHUnsupported, StageRoute},
		{ErrRouteUnavailable, ErrCodeRouteUnavailable, StageRoute},
		{ErrTrustReadOnly, ErrCodeTrustReadOnly, StageHostIdentity},
		{ErrTrustHashed, ErrCodeTrustReadOnly, StageHostIdentity},
		{ErrInvalidTarget, ErrCodeInvalidRequest, ""},
		{sshcore.ErrInvalidRequest, ErrCodeInvalidRequest, ""},
		{ErrPromptIDMismatch, ErrCodeInvalidRequest, ""},
		{ErrInvalidPromptReason, ErrCodeInvalidRequest, ""},
		{&net.OpError{Op: "dial", Err: errors.New("refused")}, ErrCodeUnreachable, StageTCP},
		{&net.DNSError{Err: "no such host"}, ErrCodeUnreachable, StageTCP},
		{io.EOF, ErrCodeUnreachable, StageTCP},
		{net.ErrClosed, ErrCodeUnreachable, StageTCP},
		{errors.New("boom"), ErrCodeInternal, ""},
	} {
		got := ToAPIError(c.err, "")
		must(t, got.Code == c.code && got.Stage == c.stage && got.Retryable == c.code.Retryable(), "%v: got %+v want %q/%q", c.err, got, c.code, c.stage)
	}
	raw := "Bearer tok.abc-123 password=pw1 password: pw2 PASSPHRASE: \"my phrase\" secret='s1' key=supersecret2 " +
		"-----BEGIN OPENSSH PRIVATE KEY-----\nSECRETBODY\n-----END OPENSSH PRIVATE KEY----- " +
		"-----BEGIN RSA PRIVATE KEY-----\nTRUNCATEDBODY"
	san := SanitizeErrorMessage(raw, "", "supersecret", "supersecret2", "pw1")
	for _, leak := range []string{"tok.abc-123", "pw1", "pw2", "my phrase", "s1", "supersecret", "SECRETBODY", "TRUNCATEDBODY", "REDACTED]]"} {
		must(t, !strings.Contains(san, leak), "leaked %q in: %s", leak, san)
	}
}

func TestLifecycleConcurrentStress(t *testing.T) {
	lc := NewLifecycle(LifecycleConfig{SubscriberBuffer: 4, WakeSettle: 5 * time.Millisecond, RecentOutputGrace: time.Millisecond})
	defer lc.Close()
	var wg sync.WaitGroup
	for g := range 8 {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			sid := fmt.Sprintf("s-%d", idx%3)
			rt := RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: idx, Via: []string{"h"}}
			lc.RegisterSession(sid, SessionHooks{
				Probe:     func(context.Context) (int, error) { return idx, nil },
				Reconnect: func(context.Context) (RouteInfo, error) { return rt, nil },
			})
			rch, ur := lc.Routes(sid)
			sch, us := lc.States(sid)
			defer ur()
			defer us()
			evs := []EnvEvent{EnvSleep, EnvWake, EnvNetworkChanged}
			for i := range 20 {
				lc.MarkConnected(sid, rt)
				lc.RecordOutput(sid)
				lc.PublishRoute(sid, rt)
				_, _ = lc.ProbeSession(context.Background(), sid)
				lc.ObserveSessionEvents(func(RouteEvent) {}, func(StateEvent) {}, func(string) {})()
				lc.ReconnectNow(sid)
				lc.NotifyEnvironment(evs[i%3])
				select {
				case <-rch:
				default:
				}
				select {
				case <-sch:
				default:
				}
			}
		}(g)
	}
	wg.Wait()
	lc.Close()
}
