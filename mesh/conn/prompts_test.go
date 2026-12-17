package conn

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/sshcore"
)

type promptAskOutcome struct {
	ans PromptAnswer
	err error
}

func startPromptAsk(b *ProviderFlight, ctx context.Context, p Prompt) <-chan promptAskOutcome {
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
func assertPromptClosedEvent(t *testing.T, ch <-chan PromptClosedEvent, want PromptClosedEvent) {
	t.Helper()
	if got := mustPromptRecv(t, ch, "closed"); got != want {
		t.Fatalf("closed event = %+v, want %+v", got, want)
	}
}

type testPromptProvider struct {
	b       *Broker
	key     ProviderKey
	prompts chan Prompt
	closed  chan PromptClosedEvent
	stop    func()
}

func connectPromptProvider(t *testing.T, b *Broker) *testPromptProvider {
	t.Helper()
	provider := &testPromptProvider{
		b: b, key: ProviderKey{Epoch: "e", Account: "a", Instance: "i"},
		prompts: make(chan Prompt, 256), closed: make(chan PromptClosedEvent, 256),
	}
	provider.connect(t)
	t.Cleanup(func() { provider.stop() })
	return provider
}

func (p *testPromptProvider) connect(t *testing.T) {
	t.Helper()
	stop, err := p.b.RegisterProvider(p.key, func(kind SSEEventType, data []byte) bool {
		switch kind {
		case SSEEventPrompt:
			var fields map[string]json.RawMessage
			if err := json.Unmarshal(data, &fields); err != nil {
				t.Error(err)
				return false
			}
			for _, name := range []string{"flightId", "attemptId", "requestIds"} {
				delete(fields, name)
			}
			raw, err := json.Marshal(fields)
			if err != nil {
				t.Error(err)
				return false
			}
			var item Prompt
			if err := json.Unmarshal(raw, &item); err != nil {
				t.Error(err)
				return false
			}
			p.prompts <- item
		case SSEEventPromptClosed:
			var event PromptClosedEvent
			if err := json.Unmarshal(data, &event); err != nil {
				t.Error(err)
				return false
			}
			p.closed <- event
		default:
			t.Errorf("unexpected event %q", kind)
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	if p.stop != nil {
		p.stop()
	}
	p.stop = stop
}

func (p *testPromptProvider) join(t *testing.T) *ProviderFlight {
	f := p.b.NewProviderFlight("f", "a")
	t.Cleanup(f.Join(p.key, "request"))
	return f
}

// Reconnect as the same provider. Only its still pending prompts may replay.
func (p *testPromptProvider) replay(t *testing.T) []Prompt {
	t.Helper()
	p.connect(t)
	var items []Prompt
	for len(p.prompts) > 0 {
		items = append(items, <-p.prompts)
	}
	return items
}

func TestPromptBrokerAskRespondKindsAndIsolation(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	provider := connectPromptProvider(t, b)
	f := provider.join(t)

	t.Run("password_auto_id", func(t *testing.T) {
		out := startPromptAsk(f, context.Background(), Prompt{SessionID: "sess-pw", Kind: sshcore.PromptPassword, Host: "prod.example.com", Port: 22, Username: "deploy", PromptText: "Password:"})
		got := mustPromptRecv(t, provider.prompts, "prompt")
		if !strings.HasPrefix(got.PromptID, "pr-") || len(got.PromptID) != 35 {
			t.Fatalf("unexpected generated prompt id: %q", got.PromptID)
		}
		assertPromptErrIs(t, b.RespondFrom(provider.key, got.PromptID, PromptRespondRequest{Accepted: true, Secret: "s3cr3t", Remember: true}), nil, "respond")
		res := mustPromptRecv(t, out, "outcome")
		if res.err != nil || res.ans.PromptID != got.PromptID || !res.ans.Accepted || res.ans.Secret != "s3cr3t" || !res.ans.Remember {
			t.Fatalf("unexpected outcome: %+v", res)
		}
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: got.PromptID, SessionID: "sess-pw", Reason: PromptClosedAnswered})
	})

	t.Run("externalSign_signRequest_roundtrip", func(t *testing.T) {
		sessionID := base64.StdEncoding.EncodeToString([]byte{0x01, 0x02, 0xfe, 0xff, 0x42})
		signature := base64.StdEncoding.EncodeToString([]byte("ecdsa-sha2-nistp256-sig-bytes"))
		signReq := &sshcore.ExternalSignRequest{
			SessionIdentifier: sessionID,
			User:              "ops",
			Service:           "ssh-connection",
			Algorithm:         "ecdsa-sha2-nistp256",
			KeyRef:            "se:key-01",
			Fingerprint:       "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA",
		}
		out := startPromptAsk(f, context.Background(), Prompt{
			PromptID: "pr-sign-1", SessionID: "sess-sign", Kind: sshcore.PromptExternalSign,
			KeyRef: "se:key-01", Algorithm: "ecdsa-sha2-nistp256", Fingerprint: signReq.Fingerprint,
			SignRequest: signReq,
		})
		got := mustPromptRecv(t, provider.prompts, "prompt")
		if got.PromptText != "" || got.SignRequest == nil || *got.SignRequest != *signReq || got.KeyRef != "se:key-01" {
			t.Fatalf("externalSign prompt mismatch: %+v", got)
		}
		assertPromptErrIs(t, b.RespondFrom(provider.key, "pr-sign-1", PromptRespondRequest{PromptID: "pr-sign-1", Accepted: true, Secret: signature}), nil, "respond")
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || res.ans.Secret != signature {
			t.Fatalf("externalSign answer mismatch: %+v", res)
		}
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "pr-sign-1", SessionID: "sess-sign", Reason: PromptClosedAnswered})
	})

	t.Run("hostKeyChanged_q3_fields_and_isolation", func(t *testing.T) {
		hop := 1
		out := startPromptAsk(f, context.Background(), Prompt{
			PromptID: "pr-hk-1", SessionID: "sess-hk", Kind: sshcore.PromptHostKeyChanged,
			ServerID: "srv-42", Host: "bastion.internal", Port: 2222, JumpHop: &hop,
			Algorithm: "ssh-ed25519", Fingerprint: "SHA256:newfp",
			PublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewKey", PreviousAlgorithm: "ssh-rsa", PreviousFingerprint: "SHA256:oldfp",
		})
		got := mustPromptRecv(t, provider.prompts, "prompt")
		hop = 88
		if got.JumpHop == nil || *got.JumpHop != 1 || got.ServerID != "srv-42" ||
			got.PublicKey != "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewKey" ||
			got.PreviousAlgorithm != "ssh-rsa" || got.PreviousFingerprint != "SHA256:oldfp" {
			t.Fatalf("hostKeyChanged §8 Q3 fields mismatch: %+v", got)
		}
		*got.JumpHop = 99
		pending := provider.replay(t)
		if len(pending) != 1 || pending[0].JumpHop == nil || *pending[0].JumpHop != 1 {
			t.Fatalf("stored JumpHop mutated: %+v", pending)
		}
		*pending[0].JumpHop = 77
		if p2 := provider.replay(t); len(p2) != 1 || *p2[0].JumpHop != 1 {
			t.Fatalf("stored JumpHop mutated via replay: %+v", p2)
		}
		assertPromptErrIs(t, b.RespondFrom(provider.key, "pr-hk-1", PromptRespondRequest{Accepted: true}), nil, "respond")
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || !res.ans.Accepted {
			t.Fatalf("unexpected outcome: %+v", res)
		}
		_ = mustPromptRecv(t, provider.closed, "closed")
	})

	t.Run("challenge_multi_question_and_slice_isolation", func(t *testing.T) {
		qs := []sshcore.PromptQuestion{{Text: "Token:", Echo: true}, {Text: "PIN:", Echo: false}}
		out := startPromptAsk(f, context.Background(), Prompt{PromptID: "pr-ch-1", SessionID: "sess-ch", Kind: sshcore.PromptChallenge, Questions: qs})
		got := mustPromptRecv(t, provider.prompts, "prompt")
		if !reflect.DeepEqual(got.Questions, qs) {
			t.Fatalf("questions mismatch: got=%+v want=%+v", got.Questions, qs)
		}
		got.Questions[0].Text, qs[0].Text = "sub-mutated", "caller-mutated"
		if pending := provider.replay(t); len(pending) != 1 || pending[0].Questions[0].Text != "Token:" {
			t.Fatalf("stored Questions mutated: %+v", pending)
		}
		answers := []string{"123456", "9999"}
		assertPromptErrIs(t, b.RespondFrom(provider.key, "pr-ch-1", PromptRespondRequest{Accepted: true, Answers: answers}), nil, "respond")
		answers[0] = "tampered"
		if res := mustPromptRecv(t, out, "outcome"); res.err != nil || !reflect.DeepEqual(res.ans.Answers, []string{"123456", "9999"}) {
			t.Fatalf("answers not isolated: %+v", res)
		}
		_ = mustPromptRecv(t, provider.closed, "closed")
	})
}

func TestPromptBrokerRespondValidationAndClosedHistory(t *testing.T) {
	b := NewPromptBroker(WithClosedHistory(2))
	defer b.Close()
	provider := connectPromptProvider(t, b)
	f := provider.join(t)

	assertPromptErrIs(t, b.RespondFrom(provider.key, "   ", PromptRespondRequest{}), ErrPromptIDMismatch, "empty id")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p1", PromptRespondRequest{PromptID: "p2"}), ErrPromptIDMismatch, "mismatched id")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p1", PromptRespondRequest{Reason: "bogus"}), ErrInvalidPromptReason, "invalid reason")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "unknown", PromptRespondRequest{Accepted: true}), ErrPromptNotFound, "unknown id")

	out1 := startPromptAsk(f, context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: "p1", SessionID: "s1"})
	_ = mustPromptRecv(t, provider.prompts, "prompt")
	assertPromptErrIs(t, b.RespondFrom(provider.key, " p1 ", PromptRespondRequest{PromptID: "p1", Accepted: false, Reason: " cancelled "}), nil, "cancel respond")
	if res := mustPromptRecv(t, out1, "outcome"); res.err != nil || res.ans.Accepted || res.ans.Reason != "cancelled" || res.ans.PromptID != "p1" {
		t.Fatalf("unexpected cancelled answer: %+v", res)
	}
	assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "p1", SessionID: "s1", Reason: PromptClosedCancelled})
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p1", PromptRespondRequest{Accepted: true}), ErrPromptAlreadyAnswered, "duplicate p1")

	f = provider.join(t) // Cancellation ended the first attempt.
	for _, id := range []string{"p2", "p3"} {
		out := startPromptAsk(f, context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: id, SessionID: "s1"})
		_ = mustPromptRecv(t, provider.prompts, "prompt")
		assertPromptErrIs(t, b.RespondFrom(provider.key, id, PromptRespondRequest{Accepted: false}), nil, "respond "+id)
		_ = mustPromptRecv(t, out, "outcome")
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: id, SessionID: "s1", Reason: PromptClosedAnswered})
	}
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p1", PromptRespondRequest{}), ErrPromptNotFound, "evicted p1")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p2", PromptRespondRequest{}), ErrPromptAlreadyAnswered, "retained p2")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "p3", PromptRespondRequest{}), ErrPromptAlreadyAnswered, "retained p3")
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

func TestPromptBrokerDirectedReplay(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	provider := connectPromptProvider(t, b)
	f := provider.join(t)
	other := provider.key
	other.Instance = "other"
	reject := func(kind SSEEventType, _ []byte) bool {
		t.Errorf("unrelated provider received %q", kind)
		return true
	}
	stop, err := b.RegisterProvider(other, reject)
	if err != nil {
		t.Fatal(err)
	}
	done := startPromptAsk(f, t.Context(), Prompt{Kind: sshcore.PromptPassword, PromptID: "done"})
	_ = mustPromptRecv(t, provider.prompts, "done")
	assertPromptErrIs(t, b.RespondFrom(provider.key, "done", PromptRespondRequest{Accepted: true}), nil, "respond done")
	assertPromptErrIs(t, mustPromptRecv(t, done, "done response").err, nil, "done")
	pending := startPromptAsk(f, t.Context(), Prompt{Kind: sshcore.PromptPassphrase, PromptID: "pending"})
	_ = mustPromptRecv(t, provider.prompts, "pending")
	stop()
	stop, err = b.RegisterProvider(other, reject)
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	if replay := provider.replay(t); len(replay) != 1 || replay[0].PromptID != "pending" {
		t.Fatalf("unexpected replay: %+v", replay)
	}
	assertPromptErrIs(t, b.RespondFrom(provider.key, "pending", PromptRespondRequest{Accepted: true}), nil, "respond pending")
	assertPromptErrIs(t, mustPromptRecv(t, pending, "pending response").err, nil, "pending")
	if replay := provider.replay(t); len(replay) != 0 || len(provider.closed) != 2 {
		t.Fatal("closed prompt replayed")
	}
}

func TestPromptBrokerTimeoutCancelSessionContextAndClose(t *testing.T) {
	t.Run("timeout", func(t *testing.T) {
		b := NewPromptBroker(WithPromptTimeout(30 * time.Millisecond))
		defer b.Close()
		provider := connectPromptProvider(t, b)
		f := provider.join(t)
		_, err := f.Ask(context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: "to-1", SessionID: "s-to"})
		assertPromptErrIs(t, err, ErrPromptTimedOut, "timeout Ask")
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "to-1", SessionID: "s-to", Reason: PromptClosedTimedOut})
		assertPromptErrIs(t, b.RespondFrom(provider.key, "to-1", PromptRespondRequest{Accepted: true}), ErrPromptAlreadyAnswered, "post-timeout Respond")
	})

	t.Run("cancel_session", func(t *testing.T) {
		b := NewPromptBroker()
		defer b.Close()
		provider := connectPromptProvider(t, b)
		f := provider.join(t)

		out1 := startPromptAsk(f, context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: "cs-1", SessionID: "s1"})
		_ = mustPromptRecv(t, provider.prompts, "prompt")
		out2 := startPromptAsk(f, context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: "cs-2", SessionID: "s2"})
		_ = mustPromptRecv(t, provider.prompts, "prompt")

		b.CancelSession("")
		b.CancelSession("   ")
		if len(provider.replay(t)) != 2 {
			t.Fatalf("empty CancelSession affected pending: %+v", provider.replay(t))
		}
		b.CancelSession("s1")
		assertPromptErrIs(t, mustPromptRecv(t, out1, "out1").err, sshcore.ErrPromptCancelled, "s1 cancel")
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "cs-1", SessionID: "s1", Reason: PromptClosedCancelled})
		if pending := provider.replay(t); len(pending) != 1 || pending[0].PromptID != "cs-2" {
			t.Fatalf("expected only cs-2 pending, got %+v", pending)
		}
		assertPromptErrIs(t, b.RespondFrom(provider.key, "cs-2", PromptRespondRequest{Accepted: true}), nil, "respond cs-2")
		if res2 := mustPromptRecv(t, out2, "out2"); res2.err != nil || !res2.ans.Accepted {
			t.Fatalf("unexpected cs-2 outcome: %+v", res2)
		}
	})

	t.Run("context_cancellation", func(t *testing.T) {
		b := NewPromptBroker()
		defer b.Close()
		provider := connectPromptProvider(t, b)
		f := provider.join(t)

		ctx, cancel := context.WithCancel(context.Background())
		out := startPromptAsk(f, ctx, Prompt{Kind: sshcore.PromptPassword, PromptID: "ctx-1", SessionID: "s-ctx"})
		_ = mustPromptRecv(t, provider.prompts, "prompt")
		cancel()
		assertPromptErrIs(t, mustPromptRecv(t, out, "out").err, context.Canceled, "ctx cancel")
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "ctx-1", SessionID: "s-ctx", Reason: PromptClosedCancelled})
		if len(provider.replay(t)) != 0 {
			t.Fatal("expected zero pending after ctx cancel")
		}
	})

	t.Run("close_idempotent_and_nil_safe", func(t *testing.T) {
		b := NewPromptBroker()
		provider := connectPromptProvider(t, b)
		f := provider.join(t)
		out := startPromptAsk(f, context.Background(), Prompt{Kind: sshcore.PromptPassword, PromptID: "cl-1", SessionID: "s-cl"})
		_ = mustPromptRecv(t, provider.prompts, "prompt")

		b.Close()
		b.Close()
		assertPromptErrIs(t, mustPromptRecv(t, out, "out").err, sshcore.ErrPromptCancelled, "close Ask")
		assertPromptClosedEvent(t, provider.closed, PromptClosedEvent{PromptID: "cl-1", SessionID: "s-cl", Reason: PromptClosedCancelled})
		provider.stop()
		provider.stop()
		_, err := f.Ask(t.Context(), Prompt{Kind: sshcore.PromptPassword, SessionID: "s"})
		if err == nil {
			t.Fatal("post-close Ask succeeded")
		}
		var nb *Broker
		nb.CancelSession("s")
		nb.Close()
	})
}

func TestPromptBrokerHighConcurrencyStress(t *testing.T) {
	const total = 200
	b := NewPromptBroker(WithClosedHistory(total))
	defer b.Close()
	provider := connectPromptProvider(t, b)
	f := provider.join(t)
	var wg sync.WaitGroup
	ready := make(chan struct{})
	for i := 0; i < total; i++ {
		id := fmt.Sprintf("stress-%d", i)
		session := fmt.Sprintf("sess-%d", i%10)
		hop := i % 3
		item := Prompt{PromptID: id, SessionID: session, Kind: sshcore.PromptChallenge, JumpHop: &hop, Questions: []sshcore.PromptQuestion{{Text: "Q"}}}
		ctx, cancel := context.WithCancel(t.Context())
		out := startPromptAsk(f, ctx, item)
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer cancel()
			<-ready
			switch i % 4 {
			case 0, 3:
				_ = b.RespondFrom(provider.key, id, PromptRespondRequest{Accepted: true, Answers: []string{"ok"}})
			case 1:
				b.CancelSession(session)
			case 2:
				cancel()
			}
			result := <-out
			if result.err != nil && !errors.Is(result.err, context.Canceled) && !errors.Is(result.err, sshcore.ErrPromptCancelled) {
				t.Errorf("prompt %s: %v", id, result.err)
			}
		}()
	}
	pending := make(map[string]bool)
	for i := 0; i < total; i++ {
		prompt := mustPromptRecv(t, provider.prompts, "prompt")
		pending[prompt.PromptID] = true
	}
	close(ready)
	wg.Wait()
	for len(provider.closed) > 0 {
		id := (<-provider.closed).PromptID
		if !pending[id] {
			t.Fatalf("duplicate or unknown closure %s", id)
		}
		delete(pending, id)
	}
	if len(pending) != 0 {
		t.Fatalf("%d missing closures", len(pending))
	}
}
