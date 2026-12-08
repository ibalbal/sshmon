package conn

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/sshcore"
)

type promptAskOutcome struct {
	ans PromptAnswer
	err error
}

func startPromptAsk(b *Broker, ctx context.Context, p Prompt) <-chan promptAskOutcome {
	ch := make(chan promptAskOutcome, 1)
	go func() { ans, err := b.Ask(ctx, p); ch <- promptAskOutcome{ans: ans, err: err} }()
	return ch
}

func mustPromptRecv[T any](t *testing.T, ch <-chan T, label string) T {
	t.Helper()
	select {
	case v, ok := <-ch:
		if !ok {
			t.Fatalf("%s channel closed unexpectedly", label)
		}
		return v
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for %s", label)
		var zero T
		return zero
	}
}

func assertPromptErrIs(t *testing.T, err, want error, label string) {
	t.Helper()
	if !errors.Is(err, want) {
		t.Fatalf("%s: got err %v, want %v", label, err, want)
	}
}
func assertPromptChanClosed[T any](t *testing.T, ch <-chan T, label string) {
	t.Helper()
	if _, ok := <-ch; ok {
		t.Fatalf("%s: expected closed channel", label)
	}
}
func assertPromptClosedEvent(t *testing.T, ch <-chan PromptClosedEvent, want PromptClosedEvent) {
	t.Helper()
	if got := mustPromptRecv(t, ch, "closed"); got != want {
		t.Fatalf("closed event = %+v, want %+v", got, want)
	}
}
func assertPromptDrained[T any](t *testing.T, ch <-chan T, want int, label string) {
	t.Helper()
	n := 0
	for range ch {
		n++
	}
	if n != want {
		t.Fatalf("%s drained %d items before close, want %d", label, n, want)
	}
}

func TestPromptBrokerAskRespondKindsAndIsolation(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	sub, unsub := b.Subscribe()
	defer unsub()
	closedSub, unsubClosed := b.SubscribeClosed()
	defer unsubClosed()

	t.Run("password_auto_id", func(t *testing.T) {
		out := startPromptAsk(b, context.Background(), Prompt{SessionID: "sess-pw", Kind: sshcore.PromptPassword, Host: "prod.example.com", Port: 22, Username: "deploy", PromptText: "Password:"})
		got := mustPromptRecv(t, sub, "prompt")
		if !strings.HasPrefix(got.PromptID, "pr-") || len(got.PromptID) != 35 {
			t.Fatalf("unexpected generated prompt id: %q", got.PromptID)
		}
		assertPromptErrIs(t, b.Respond(got.PromptID, PromptAnswer{Accepted: true, Secret: "s3cr3t", Remember: true}), nil, "respond")
		res := mustPromptRecv(t, out, "outcome")
		if res.err != nil || res.ans.PromptID != got.PromptID || !res.ans.Accepted || res.ans.Secret != "s3cr3t" || !res.ans.Remember {
			t.Fatalf("unexpected outcome: %+v", res)
		}
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: got.PromptID, SessionID: "sess-pw", Reason: PromptClosedAnswered})
	})

	t.Run("externalSign_base64_roundtrip", func(t *testing.T) {
		challenge := base64.StdEncoding.EncodeToString([]byte{0x01, 0x02, 0xfe, 0xff, 0x42})
		signature := base64.StdEncoding.EncodeToString([]byte("ecdsa-sha2-nistp256-sig-bytes"))
		out := startPromptAsk(b, context.Background(), Prompt{PromptID: "pr-sign-1", SessionID: "sess-sign", Kind: sshcore.PromptExternalSign, KeyRef: "se:key-01", Algorithm: "ecdsa-sha2-nistp256", PromptText: challenge})
		if got := mustPromptRecv(t, sub, "prompt"); got.PromptText != challenge || got.KeyRef != "se:key-01" {
			t.Fatalf("externalSign prompt mismatch: %+v", got)
		}
		assertPromptErrIs(t, b.Respond("pr-sign-1", PromptAnswer{PromptID: "pr-sign-1", Accepted: true, Secret: signature}), nil, "respond")
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || res.ans.Secret != signature {
			t.Fatalf("externalSign answer mismatch: %+v", res)
		}
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "pr-sign-1", SessionID: "sess-sign", Reason: PromptClosedAnswered})
	})

	t.Run("hostKeyChanged_q3_fields_and_isolation", func(t *testing.T) {
		hop := 1
		out := startPromptAsk(b, context.Background(), Prompt{
			PromptID: "pr-hk-1", SessionID: "sess-hk", Kind: sshcore.PromptHostKeyChanged,
			ServerID: "srv-42", Host: "bastion.internal", Port: 2222, JumpHop: &hop,
			Algorithm: "ssh-ed25519", Fingerprint: "SHA256:newfp",
			PublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewKey", PreviousAlgorithm: "ssh-rsa", PreviousFingerprint: "SHA256:oldfp",
		})
		got := mustPromptRecv(t, sub, "prompt")
		hop = 88
		if got.JumpHop == nil || *got.JumpHop != 1 || got.ServerID != "srv-42" ||
			got.PublicKey != "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewKey" ||
			got.PreviousAlgorithm != "ssh-rsa" || got.PreviousFingerprint != "SHA256:oldfp" {
			t.Fatalf("hostKeyChanged §8 Q3 fields mismatch: %+v", got)
		}
		*got.JumpHop = 99
		pending := b.pendingSnapshot()
		if len(pending) != 1 || pending[0].JumpHop == nil || *pending[0].JumpHop != 1 {
			t.Fatalf("stored JumpHop mutated: %+v", pending)
		}
		*pending[0].JumpHop = 77
		if p2 := b.pendingSnapshot(); len(p2) != 1 || *p2[0].JumpHop != 1 {
			t.Fatalf("stored JumpHop mutated via Pending(): %+v", p2)
		}
		assertPromptErrIs(t, b.Respond("pr-hk-1", PromptAnswer{Accepted: true}), nil, "respond")
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || !res.ans.Accepted {
			t.Fatalf("unexpected outcome: %+v", res)
		}
		_ = mustPromptRecv(t, closedSub, "closed")
	})

	t.Run("challenge_multi_question_and_slice_isolation", func(t *testing.T) {
		qs := []sshcore.PromptQuestion{{Text: "Token:", Echo: true}, {Text: "PIN:", Echo: false}}
		out := startPromptAsk(b, context.Background(), Prompt{PromptID: "pr-ch-1", SessionID: "sess-ch", Kind: sshcore.PromptChallenge, Questions: qs})
		got := mustPromptRecv(t, sub, "prompt")
		if !reflect.DeepEqual(got.Questions, qs) {
			t.Fatalf("questions mismatch: got=%+v want=%+v", got.Questions, qs)
		}
		got.Questions[0].Text, qs[0].Text = "sub-mutated", "caller-mutated"
		if pending := b.pendingSnapshot(); len(pending) != 1 || pending[0].Questions[0].Text != "Token:" {
			t.Fatalf("stored Questions mutated: %+v", pending)
		}
		answers := []string{"123456", "9999"}
		assertPromptErrIs(t, b.Respond("pr-ch-1", PromptAnswer{Accepted: true, Answers: answers}), nil, "respond")
		answers[0] = "tampered"
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || !reflect.DeepEqual(res.ans.Answers, []string{"123456", "9999"}) {
			t.Fatalf("answers not isolated: %+v", res)
		}
		_ = mustPromptRecv(t, closedSub, "closed")
	})
}

func TestPromptBrokerRespondValidationAndClosedHistory(t *testing.T) {
	b := NewPromptBroker(WithClosedHistory(2))
	defer b.Close()
	sub, unsub := b.Subscribe()
	defer unsub()
	closedSub, unsubClosed := b.SubscribeClosed()
	defer unsubClosed()

	assertPromptErrIs(t, b.Respond("   ", PromptAnswer{}), ErrPromptIDMismatch, "empty id")
	assertPromptErrIs(t, b.Respond("p1", PromptAnswer{PromptID: "p2"}), ErrPromptIDMismatch, "mismatched id")
	assertPromptErrIs(t, b.Respond("p1", PromptAnswer{Reason: "bogus"}), ErrInvalidPromptReason, "invalid reason")
	assertPromptErrIs(t, b.Respond("unknown", PromptAnswer{Accepted: true}), ErrPromptNotFound, "unknown id")

	out1 := startPromptAsk(b, context.Background(), Prompt{PromptID: "p1", SessionID: "s1"})
	_ = mustPromptRecv(t, sub, "prompt")
	assertPromptErrIs(t, b.Respond(" p1 ", PromptAnswer{PromptID: "p1", Accepted: false, Reason: " cancelled "}), nil, "cancel respond")
	if res := mustPromptRecv(t, out1, "outcome"); res.err != nil || res.ans.Accepted || res.ans.Reason != "cancelled" || res.ans.PromptID != "p1" {
		t.Fatalf("unexpected cancelled answer: %+v", res)
	}
	assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "p1", SessionID: "s1", Reason: PromptClosedCancelled})
	assertPromptErrIs(t, b.Respond("p1", PromptAnswer{Accepted: true}), ErrPromptAlreadyAnswered, "duplicate p1")

	for _, id := range []string{"p2", "p3"} {
		out := startPromptAsk(b, context.Background(), Prompt{PromptID: id, SessionID: "s1"})
		_ = mustPromptRecv(t, sub, "prompt")
		assertPromptErrIs(t, b.Respond(id, PromptAnswer{Accepted: false}), nil, "respond "+id)
		_ = mustPromptRecv(t, out, "outcome")
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: id, SessionID: "s1", Reason: PromptClosedAnswered})
	}
	assertPromptErrIs(t, b.Respond("p1", PromptAnswer{}), ErrPromptNotFound, "evicted p1")
	assertPromptErrIs(t, b.Respond("p2", PromptAnswer{}), ErrPromptAlreadyAnswered, "retained p2")
	assertPromptErrIs(t, b.Respond("p3", PromptAnswer{}), ErrPromptAlreadyAnswered, "retained p3")
}

func TestPromptRespondRequestToPromptAnswer(t *testing.T) {
	src := []string{"a1", "a2"}
	ans, err := (PromptRespondRequest{Secret: "sec", Remember: true, Answers: src, Reason: " cancelled "}).ToPromptAnswer(" pr-42 ")
	assertPromptErrIs(t, err, nil, "ToPromptAnswer")
	src[0] = "mutated"
	if ans.PromptID != "pr-42" || ans.Reason != "cancelled" || !reflect.DeepEqual(ans.Answers, []string{"a1", "a2"}) {
		t.Fatalf("unexpected answer: %+v", ans)
	}
	_, err = (PromptRespondRequest{Reason: "nope"}).ToPromptAnswer("pr-42")
	assertPromptErrIs(t, err, ErrInvalidPromptReason, "invalid reason")
	_, err = (PromptRespondRequest{PromptID: "other"}).ToPromptAnswer("pr-42")
	assertPromptErrIs(t, err, ErrPromptIDMismatch, "mismatched body id")
	_, err = (PromptRespondRequest{}).ToPromptAnswer("   ")
	assertPromptErrIs(t, err, ErrPromptIDMismatch, "empty path id")
}

func TestPromptBrokerBroadcastAndLateSubscribeReplay(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	sub1, unsub1 := b.Subscribe()
	defer unsub1()
	sub2, unsub2 := b.Subscribe()
	defer unsub2()

	outDone := startPromptAsk(b, context.Background(), Prompt{PromptID: "done-1", SessionID: "s1"})
	if mustPromptRecv(t, sub1, "s1").PromptID != "done-1" || mustPromptRecv(t, sub2, "s2").PromptID != "done-1" {
		t.Fatal("broadcast mismatch for done-1")
	}
	assertPromptErrIs(t, b.Respond("done-1", PromptAnswer{Accepted: true}), nil, "respond done-1")
	_ = mustPromptRecv(t, outDone, "outcome")

	hop := 0
	wantOrder := []string{"pend-1", "pend-2", "pend-3"}
	for _, id := range wantOrder {
		startPromptAsk(b, context.Background(), Prompt{PromptID: id, SessionID: "s1", JumpHop: &hop})
		g1, g2 := mustPromptRecv(t, sub1, "s1"), mustPromptRecv(t, sub2, "s2")
		if g1.PromptID != id || g2.PromptID != id {
			t.Fatalf("expected %q on both subs, got %q and %q", id, g1.PromptID, g2.PromptID)
		}
		*g1.JumpHop = 55
		if *g2.JumpHop != 0 {
			t.Fatal("subscriber 1 mutated subscriber 2 JumpHop copy")
		}
	}

	late, unsubLate := b.Subscribe()
	defer unsubLate()
	for _, want := range wantOrder {
		if got := mustPromptRecv(t, late, "late"); got.PromptID != want {
			t.Fatalf("late replay mismatch: got %q, want %q", got.PromptID, want)
		}
	}
	select {
	case extra := <-late:
		t.Fatalf("unexpected extra replayed prompt: %+v", extra)
	default:
	}
}

func TestPromptBrokerSlowSubscriberDisconnect(t *testing.T) {
	t.Run("default_64_buffer", func(t *testing.T) {
		b := NewPromptBroker()
		defer b.Close()
		slow, unsubSlow := b.Subscribe()
		defer unsubSlow()
		fast, unsubFast := b.Subscribe()
		defer unsubFast()

		for i := 0; i < PromptSubscriberBuffer+1; i++ {
			id := fmt.Sprintf("def-%d", i)
			startPromptAsk(b, context.Background(), Prompt{PromptID: id, SessionID: "s"})
			if got := mustPromptRecv(t, fast, "fast"); got.PromptID != id {
				t.Fatalf("fast sub mismatch: got %q, want %q", got.PromptID, id)
			}
		}
		assertPromptDrained(t, slow, PromptSubscriberBuffer, "slow prompt sub")
		startPromptAsk(b, context.Background(), Prompt{PromptID: "def-after", SessionID: "s"})
		if got := mustPromptRecv(t, fast, "fast"); got.PromptID != "def-after" {
			t.Fatalf("fast sub stopped working: got %q", got.PromptID)
		}
	})

	t.Run("small_buffer_replay_overflow_and_closed_sub", func(t *testing.T) {
		b := NewPromptBroker(WithSubscriberBuffer(2))
		defer b.Close()
		slowClosed, unsubSlowClosed := b.SubscribeClosed()
		defer unsubSlowClosed()
		fast, unsubFast := b.Subscribe()
		defer unsubFast()

		// Small buffer also verifies slow prompt subscriber disconnect.
		slowSmall, unsubSlowSmall := b.Subscribe()
		defer unsubSlowSmall()
		for i := 0; i < 3; i++ {
			startPromptAsk(b, context.Background(), Prompt{PromptID: fmt.Sprintf("sm-%d", i), SessionID: "s"})
			_ = mustPromptRecv(t, fast, "fast")
		}
		assertPromptDrained(t, slowSmall, 2, "slow small prompt sub")
		overflow, unsubOverflow := b.Subscribe()
		defer unsubOverflow()
		assertPromptChanClosed(t, overflow, "late overflow subscriber")

		b.CancelSession("s")
		assertPromptDrained(t, slowClosed, 2, "slow closed sub")
	})
}

func TestPromptBrokerTimeoutCancelSessionContextAndClose(t *testing.T) {
	t.Run("timeout", func(t *testing.T) {
		b := NewPromptBroker(WithPromptTimeout(30 * time.Millisecond))
		defer b.Close()
		closedSub, unsubClosed := b.SubscribeClosed()
		defer unsubClosed()
		_, err := b.Ask(context.Background(), Prompt{PromptID: "to-1", SessionID: "s-to"})
		assertPromptErrIs(t, err, ErrPromptTimedOut, "timeout Ask")
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "to-1", SessionID: "s-to", Reason: PromptClosedTimedOut})
		assertPromptErrIs(t, b.Respond("to-1", PromptAnswer{Accepted: true}), ErrPromptAlreadyAnswered, "post-timeout Respond")
	})

	t.Run("cancel_session", func(t *testing.T) {
		b := NewPromptBroker()
		defer b.Close()
		sub, unsub := b.Subscribe()
		defer unsub()
		closedSub, unsubClosed := b.SubscribeClosed()
		defer unsubClosed()

		out1 := startPromptAsk(b, context.Background(), Prompt{PromptID: "cs-1", SessionID: "s1"})
		_ = mustPromptRecv(t, sub, "prompt")
		out2 := startPromptAsk(b, context.Background(), Prompt{PromptID: "cs-2", SessionID: "s2"})
		_ = mustPromptRecv(t, sub, "prompt")

		b.CancelSession("")
		b.CancelSession("   ")
		if len(b.pendingSnapshot()) != 2 {
			t.Fatalf("empty CancelSession affected pending: %+v", b.pendingSnapshot())
		}
		b.CancelSession("s1")
		assertPromptErrIs(t, mustPromptRecv(t, out1, "out1").err, sshcore.ErrPromptCancelled, "s1 cancel")
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "cs-1", SessionID: "s1", Reason: PromptClosedCancelled})
		if pending := b.pendingSnapshot(); len(pending) != 1 || pending[0].PromptID != "cs-2" {
			t.Fatalf("expected only cs-2 pending, got %+v", pending)
		}
		assertPromptErrIs(t, b.Respond("cs-2", PromptAnswer{Accepted: true}), nil, "respond cs-2")
		if res2 := mustPromptRecv(t, out2, "out2"); res2.err != nil || !res2.ans.Accepted {
			t.Fatalf("unexpected cs-2 outcome: %+v", res2)
		}
	})

	t.Run("context_cancellation", func(t *testing.T) {
		b := NewPromptBroker()
		defer b.Close()
		sub, unsub := b.Subscribe()
		defer unsub()
		closedSub, unsubClosed := b.SubscribeClosed()
		defer unsubClosed()

		ctx, cancel := context.WithCancel(context.Background())
		out := startPromptAsk(b, ctx, Prompt{PromptID: "ctx-1", SessionID: "s-ctx"})
		_ = mustPromptRecv(t, sub, "prompt")
		cancel()
		assertPromptErrIs(t, mustPromptRecv(t, out, "out").err, context.Canceled, "ctx cancel")
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "ctx-1", SessionID: "s-ctx", Reason: PromptClosedCancelled})
		if len(b.pendingSnapshot()) != 0 {
			t.Fatal("expected zero pending after ctx cancel")
		}
	})

	t.Run("close_idempotent_and_nil_safe", func(t *testing.T) {
		b := NewPromptBroker()
		sub, unsub := b.Subscribe()
		closedSub, unsubClosed := b.SubscribeClosed()
		out := startPromptAsk(b, context.Background(), Prompt{PromptID: "cl-1", SessionID: "s-cl"})
		_ = mustPromptRecv(t, sub, "prompt")

		b.Close()
		b.Close()
		assertPromptErrIs(t, mustPromptRecv(t, out, "out").err, sshcore.ErrPromptCancelled, "close Ask")
		assertPromptClosedEvent(t, closedSub, PromptClosedEvent{PromptID: "cl-1", SessionID: "s-cl", Reason: PromptClosedCancelled})
		assertPromptChanClosed(t, sub, "prompt sub after Close")
		assertPromptChanClosed(t, closedSub, "closed sub after Close")
		unsub()
		unsub()
		unsubClosed()
		unsubClosed()

		_, err := b.Ask(context.Background(), Prompt{SessionID: "s"})
		assertPromptErrIs(t, err, sshcore.ErrPromptCancelled, "post-Close Ask")
		ps, pu := b.Subscribe()
		pu()
		assertPromptChanClosed(t, ps, "post-Close Subscribe")
		cs, cu := b.SubscribeClosed()
		cu()
		assertPromptChanClosed(t, cs, "post-Close SubscribeClosed")

		var nb *Broker
		_, err = nb.Ask(context.Background(), Prompt{})
		assertPromptErrIs(t, err, sshcore.ErrPromptCancelled, "nil Ask")
		assertPromptErrIs(t, nb.Respond("id", PromptAnswer{}), ErrPromptNotFound, "nil Respond")
		ns, nu := nb.Subscribe()
		nu()
		assertPromptChanClosed(t, ns, "nil Subscribe")
		nb.CancelSession("s")
		nb.Close()
		if len(nb.pendingSnapshot()) != 0 {
			t.Fatal("expected empty nil Pending")
		}
	})
}

func TestPromptBrokerHighConcurrencyStress(t *testing.T) {
	const totalPrompts = 200
	b := NewPromptBroker(WithPromptTimeout(120*time.Millisecond), WithSubscriberBuffer(32), WithClosedHistory(128))
	watcher := NewPromptBroker(WithPromptTimeout(80*time.Millisecond), WithSubscriberBuffer(totalPrompts*2), WithClosedHistory(totalPrompts))

	closedEvents := make(map[string]int, totalPrompts)
	var closedMu sync.Mutex
	var closedCount atomic.Int64
	watchCh, unwatch := watcher.SubscribeClosed()
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		for ev := range watchCh {
			closedMu.Lock()
			closedEvents[ev.PromptID]++
			closedMu.Unlock()
			closedCount.Add(1)
		}
	}()

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				ch, unsub := b.Subscribe()
				_, cunsub := b.SubscribeClosed()
				for k := 0; idx%2 == 0 && k < 4; k++ {
					select {
					case _, ok := <-ch:
						if !ok {
							k = 4
						}
					default:
					}
				}
				unsub()
				unsub()
				cunsub()
				_ = b.pendingSnapshot()
			}
		}(i)
	}

	for i := 0; i < totalPrompts; i++ {
		pid, sid, hop := fmt.Sprintf("stress-%d", i), fmt.Sprintf("sess-%d", i%10), i%3
		p := Prompt{PromptID: pid, SessionID: sid, Kind: sshcore.PromptChallenge, JumpHop: &hop, Questions: []sshcore.PromptQuestion{{Text: "Q"}}}
		ctx := context.Background()
		var cancel context.CancelFunc
		if i%4 == 2 {
			ctx, cancel = context.WithCancel(ctx)
		}
		wg.Add(3)
		go func() { defer wg.Done(); _, _ = b.Ask(ctx, p) }()
		go func() { defer wg.Done(); _, _ = watcher.Ask(ctx, p) }()
		go func(mode int) {
			defer wg.Done()
			switch mode {
			case 0:
				_ = b.Respond(pid, PromptAnswer{Accepted: true, Answers: []string{"ok"}})
				_ = watcher.Respond(pid, PromptAnswer{Accepted: true, Answers: []string{"ok"}})
			case 1:
				b.CancelSession(sid)
				watcher.CancelSession(sid)
			case 2:
				cancel()
			}
		}(i % 4)
	}

	wg.Wait()
	b.Close()
	watcher.Close()
	unwatch()
	<-watchDone

	closedMu.Lock()
	defer closedMu.Unlock()
	for id, n := range closedEvents {
		if n != 1 {
			t.Fatalf("prompt %q emitted %d PromptClosedEvents, want 1", id, n)
		}
	}
	if closedCount.Load() < totalPrompts*3/4 {
		t.Fatalf("expected >= %d closed events, got %d", totalPrompts*3/4, closedCount.Load())
	}
}
