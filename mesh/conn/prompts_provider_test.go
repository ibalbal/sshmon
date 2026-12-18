package conn

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net"
	"slices"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/sshcore"
)

func TestProviderAbsent(t *testing.T) {
	b := NewPromptBroker(WithPromptTimeout(time.Millisecond))
	_, err := b.Ask(context.Background(), Prompt{Kind: "password"})
	if !errors.Is(err, sshcore.ErrCredentialsRequired) {
		t.Fatalf("no provider: %v", err)
	}
}

type providerEvent struct {
	Kind SSEEventType
	Data []byte
}

func providerEvents(t *testing.T, b *Broker, key ProviderKey) (chan providerEvent, func()) {
	t.Helper()
	events := make(chan providerEvent, 32)
	stop, err := b.RegisterProvider(key, func(kind SSEEventType, data []byte) bool { events <- providerEvent{kind, data}; return true })
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stop)
	return events, stop
}

func TestProviderSelection(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	a := ProviderKey{Epoch: "daemon", Generation: 1, Account: "account", Instance: "a"}
	c := a
	c.Instance = "b"
	streamA, _ := providerEvents(t, b, a)
	streamB, _ := providerEvents(t, b, c)
	f := b.NewProviderFlight("flight", "attempt")
	leave := f.Join(a, "first")
	leaveB := f.Join(c, "second")
	r := sshcore.CredentialRequest{Index: 1, Role: "jump", RecordID: "hop", ServerID: "server", CredentialRevision: "r", Host: "host", Port: 22, Username: "u", Need: sshcore.NeedPassword}
	reply := make(chan sshcore.CredentialResult, 1)
	go func() {
		result, err := f.Credential(t.Context(), r)
		if err != nil {
			t.Error(err)
		}
		reply <- result
	}()
	read := func(stream chan providerEvent, want string) string {
		ev := mustPromptRecv(t, stream, "credential")
		var p struct {
			PromptID, FlightID, AttemptID, Kind, ServerID, CredentialRevision string
			RequestIDs, Need                                                  []string
			Endpoint                                                          ProviderEndpoint
		}
		if err := json.Unmarshal(ev.Data, &p); err != nil {
			t.Fatal(err)
		}
		if ev.Kind != SSEEventPrompt || p.PromptID == "" || p.FlightID != "flight" || p.AttemptID != "attempt" || p.Kind != "credential" || p.ServerID != "server" || p.CredentialRevision != "r" || !slices.Equal(p.RequestIDs, []string{want}) || !slices.Equal(p.Need, []string{"password"}) || p.Endpoint != (ProviderEndpoint{1, "jump", "hop", "host", 22, "u"}) {
			t.Fatalf("unexpected credential event %s", ev.Data)
		}
		return p.PromptID
	}
	first := read(streamA, "first")
	if len(streamB) != 0 {
		t.Fatal("broadcast")
	}
	answer := PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: "canary"}
	for _, wrong := range []ProviderKey{c, {Epoch: "old", Account: a.Account, Generation: 1, Instance: "a"}, {Epoch: a.Epoch, Account: "other", Generation: 1, Instance: "a"}, {Epoch: a.Epoch, Account: a.Account, Generation: 2, Instance: "a"}} {
		assertPromptErrIs(t, b.RespondFrom(wrong, first, answer), ErrWrongProvider, "misdirected")
	}
	leave()
	second := read(streamB, "second")
	if first == second {
		t.Fatal("reused retired prompt ID")
	}
	assertPromptErrIs(t, b.RespondFrom(a, first, answer), ErrPromptAlreadyAnswered, "late")
	assertPromptErrIs(t, b.RespondFrom(c, second, PromptRespondRequest{Result: sshcore.CredentialAvailable, Passphrase: "wrong"}), sshcore.ErrInvalidRequest, "wrong material")
	assertPromptErrIs(t, b.RespondFrom(c, second, answer), nil, "selected")
	result := mustPromptRecv(t, reply, "result")
	if result.PromptID != second || result.Password != "canary" || result.Status != sshcore.CredentialAvailable {
		t.Fatal("wrong credential result")
	}
	assertPromptErrIs(t, b.RespondFrom(c, second, answer), ErrPromptAlreadyAnswered, "duplicate")
	if (<-streamA).Kind != SSEEventPromptClosed || (<-streamB).Kind != SSEEventPromptClosed {
		t.Fatal("missing close")
	}
	f.Join(a, "third")
	leaveB()
	_, err := f.Ask(t.Context(), Prompt{Kind: sshcore.PromptPassword})
	assertPromptErrIs(t, err, sshcore.ErrCredentialsRequired, "changed material source")
	f.Authenticated([]sshcore.EndpointAuthResult{{Index: 1, PromptID: second, PasswordAccepted: true}, {Index: 2, PromptID: "different", PasswordAccepted: true}})
	f.Authenticated(nil)
	ev := mustPromptRecv(t, streamB, "authResult")
	var got AuthResult
	if ev.Kind != SSEEventAuthResult || json.Unmarshal(ev.Data, &got) != nil || got.FlightID != "flight" || got.AttemptID != "attempt" || !slices.Equal(got.Endpoints, []AuthResultEndpoint{{1, second, true}}) || bytes.Contains(ev.Data, []byte("canary")) || len(streamA)+len(streamB) != 0 {
		t.Fatalf("bad result %s", ev.Data)
	}
}

func TestProviderStatuses(t *testing.T) {
	for _, status := range []sshcore.CredentialStatus{sshcore.CredentialMissing, sshcore.CredentialStale, sshcore.CredentialCancelled, sshcore.CredentialUnavailable} {
		t.Run(string(status), func(t *testing.T) {
			b := NewPromptBroker()
			defer b.Close()
			key := ProviderKey{Epoch: "e", Account: "a", Instance: "i"}
			stream, stop := providerEvents(t, b, key)
			f := b.NewProviderFlight("f", "a")
			f.Join(key, "r")
			done := make(chan sshcore.CredentialResult, 1)
			go func() {
				result, err := f.Credential(t.Context(), sshcore.CredentialRequest{Need: sshcore.NeedPrivateKey})
				if err != nil {
					t.Error(err)
				}
				done <- result
			}()
			var p struct{ PromptID string }
			if err := json.Unmarshal(mustPromptRecv(t, stream, "credential").Data, &p); err != nil {
				t.Fatal(err)
			}
			stop()
			response := PromptRespondRequest{Result: status}
			assertPromptErrIs(t, b.RespondFrom(key, p.PromptID, response), ErrWrongProvider, "disconnected")
			reconnected, _ := providerEvents(t, b, key)
			if len(reconnected) != 1 {
				t.Fatal("missing pending replay")
			}
			assertPromptErrIs(t, b.RespondFrom(key, p.PromptID, response), nil, "reply")
			if got := mustPromptRecv(t, done, "status"); got.Status != status {
				t.Fatal("wrong status")
			}
			f.Authenticated(nil)
			again, _ := providerEvents(t, b, key)
			if len(again) != 0 || len(reconnected) != 2 {
				t.Fatal("replayed closed prompt or emitted unproved result")
			}
		})
	}
}

func TestProviderDisconnect(t *testing.T) {
	b := NewPromptBroker()
	defer b.Close()
	a := ProviderKey{Epoch: "e", Account: "a", Instance: "first"}
	c := a
	c.Instance = "second"
	stream, disconnect := providerEvents(t, b, a)
	next, _ := providerEvents(t, b, c)
	f := b.NewProviderFlight("f", "a")
	f.Join(a, "ra")
	f.Join(c, "rb")
	done := startPromptAsk(f, t.Context(), Prompt{Kind: sshcore.PromptPassword})
	mustPromptRecv(t, stream, "primary")
	disconnect()
	if len(next) != 1 {
		t.Fatal("did not reselect live participant on stream loss")
	}
	var p struct{ PromptID string }
	if err := json.Unmarshal((<-next).Data, &p); err != nil {
		t.Fatal(err)
	}
	assertPromptErrIs(t, b.RespondFrom(c, p.PromptID, PromptRespondRequest{Result: sshcore.CredentialCancelled}), nil, "cancel")
	assertPromptErrIs(t, mustPromptRecv(t, done, "cancelled").err, sshcore.ErrPromptCancelled, "cancelled")
	replay, _ := providerEvents(t, b, a)
	f.Notify(t.Context(), Prompt{Kind: sshcore.PromptPassword})
	if len(replay) != 0 {
		t.Fatal("cancelled attempt prompted again")
	}
}

func TestProviderMaterialFields(t *testing.T) {
	for need, r := range map[sshcore.CredentialNeed]PromptRespondRequest{
		sshcore.NeedPrivateKey: {PrivateKeyPEM: "pem"}, sshcore.NeedPassword: {Password: "password"}, sshcore.NeedPassphrase: {Passphrase: "phrase"}, sshcore.NeedCertificate: {CertificatePEM: "cert"}, sshcore.NeedExternalCertificates: {ExternalKeyCertificates: map[string]string{"ref": "cert"}},
	} {
		r.Result = sshcore.CredentialAvailable
		got, err := r.credential(need)
		if err != nil || got.Password != r.Password || got.Passphrase != r.Passphrase || got.PrivateKeyPEM != r.PrivateKeyPEM || got.CertificatePEM != r.CertificatePEM || !maps.Equal(got.ExternalKeyCertificates, r.ExternalKeyCertificates) {
			t.Fatalf("%s: wrong material", need)
		}
		for _, bad := range []sshcore.CredentialStatus{"unknown", sshcore.CredentialMissing} {
			r.Result = bad
			if _, err := r.credential(need); err == nil {
				t.Fatalf("%s accepted %s with material", need, bad)
			}
		}
	}
}

// Pool.waitFlight observes Done only after registering the participant.
type joinedProviderContext struct {
	context.Context
	once   sync.Once
	joined chan struct{}
}

func (c *joinedProviderContext) Done() <-chan struct{} {
	c.once.Do(func() { c.joined <- struct{}{} })
	return c.Context.Done()
}

func TestProviderHandshake(t *testing.T)        { providerHandshake(t, false) }
func TestProviderHandshakeHandoff(t *testing.T) { providerHandshake(t, true) }

// Exercise the real candidate scheduler and the provider's prompt attribution.
func providerHandshake(t *testing.T, handoff bool) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	_, signer := genEd25519Key(t)
	cfg := &ssh.ServerConfig{PasswordCallback: func(_ ssh.ConnMetadata, secret []byte) (*ssh.Permissions, error) {
		if string(secret) != "accepted" {
			return nil, errors.New("wrong password")
		}
		return nil, nil
	}}
	cfg.AddHostKey(signer)
	go func() {
		raw, err := ln.Accept()
		if err != nil {
			return
		}
		defer raw.Close()
		srv, _, requests, err := ssh.NewServerConn(raw, cfg)
		if err != nil {
			return
		}
		defer srv.Close()
		ssh.DiscardRequests(requests)
	}()
	b := NewPromptBroker()
	defer b.Close()
	key := ProviderKey{Epoch: "e", Account: "a", Instance: "i"}
	stream, _ := providerEvents(t, b, key)
	f := b.NewProviderFlight("flight", "attempt")
	leave := f.Join(key, "request")
	pool := sshcore.NewPool()
	defer pool.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	done := make(chan error, 2)
	dial := func(ctx context.Context) {
		req := sshcore.ConnectionRequest{ServerID: "server", Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port, Username: "user", AuthMethod: "password", CredentialRevision: "revision"}
		opts := sshcore.DialOptions{CredentialSource: f, Broker: f, HostKeyCallback: func(context.Context, sshcore.HostKeyCheckInfo) error { return nil }}
		pc, err := pool.Authenticate(ctx, req, opts)
		if err == nil {
			pc.Release()
		}
		done <- err
	}
	first, stopFirst := context.WithCancel(ctx)
	defer stopFirst()
	go dial(first)
	var p struct{ PromptID, Kind string }
	select {
	case ev := <-stream:
		if json.Unmarshal(ev.Data, &p) != nil || p.Kind != "credential" {
			t.Fatalf("unexpected prompt %s", ev.Data)
		}
	case err := <-done:
		t.Fatalf("no credential request: %v", err)
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	firstStream := stream
	if handoff {
		key.Instance = "second"
		stream, _ = providerEvents(t, b, key)
		defer f.Join(key, "second-request")()
		next := &joinedProviderContext{Context: ctx, joined: make(chan struct{}, 1)}
		go dial(next)
		mustPromptRecv(t, next.joined, "second participant")
		stopFirst()
		if err := mustPromptRecv(t, done, "first exit"); !errors.Is(err, context.Canceled) {
			t.Fatalf("leader exit: %v", err)
		}
		leave()
		if mustPromptRecv(t, firstStream, "first closed").Kind != SSEEventPromptClosed {
			t.Fatal("first prompt still open")
		}
		ev := mustPromptRecv(t, stream, "second prompt")
		if ev.Kind != SSEEventPrompt || json.Unmarshal(ev.Data, &p) != nil || p.Kind != "credential" {
			t.Fatal("credential not reassigned")
		}
	}
	if err := b.RespondFrom(key, p.PromptID, PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: "accepted"}); err != nil {
		t.Fatal(err)
	}
	if err := mustPromptRecv(t, done, "SSH authentication"); err != nil {
		t.Fatal(err)
	}
	if mustPromptRecv(t, stream, "closed").Kind != SSEEventPromptClosed {
		t.Fatal("missing close")
	}
	if len(stream) != 1 || handoff && len(firstStream) != 0 {
		t.Fatalf("expected exactly one supplier confirmation, got %d", len(stream))
	}
	var result AuthResult
	ev := mustPromptRecv(t, stream, "confirmation")
	if ev.Kind != SSEEventAuthResult || json.Unmarshal(ev.Data, &result) != nil || !slices.Equal(result.Endpoints, []AuthResultEndpoint{{0, p.PromptID, true}}) {
		t.Fatalf("wrong attribution %s", ev.Data)
	}
}
