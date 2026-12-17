package connsvc

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"sshmon/mesh/conn"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
	"testing"
)

func TestPullTicketInvalidation(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: conn.ConnectionTarget{ServerID: "sealed", Host: "198.51.100.81", Port: 22, Username: "ops"}}))
	if res.Code != 200 {
		t.Fatalf("issue: %d %s", res.Code, res.Body)
	}
	ticket := decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
	s.pool.Disconnect(ticket.Plan.Target.ServerID)
	if _, err := s.consume(ticket.Ticket, conn.StreamKindSFTP); err == nil || conn.ToAPIError(err, "").Code != conn.ErrCodePolicyDenied {
		t.Fatalf("sealed ticket accepted: %v", err)
	}
}

func TestPullTicketAccountSwitch(t *testing.T) {
	user := "A"
	s := newHTTPContractService(t, Hooks{LocalPTYCaller: func() (ptyhost.Caller, error) { return ptyhost.Caller{Local: true, UserID: user}, nil }})
	s.AdvanceAccount(user)()
	ticket := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: conn.ConnectionTarget{ServerID: "record", Host: "198.51.100.82", Port: 22, Username: "ops"}})
	user = "B"
	s.AdvanceAccount(user)()
	if _, err := s.consume(ticket.Ticket, conn.StreamKindSFTP); err == nil || conn.ToAPIError(err, "").Code != conn.ErrCodePolicyDenied {
		t.Fatalf("previous account ticket: %v", err)
	}
}

func TestPullSignedOutProvider(t *testing.T) {
	user := ""
	s := newHTTPContractService(t, Hooks{LocalPTYCaller: func() (ptyhost.Caller, error) {
		return ptyhost.Caller{Local: true, UserID: user, NodeID: "device"}, nil
	}})
	key := testProviderKey(t, s)
	stop, err := s.prompts.RegisterProvider(key, func(conn.SSEEventType, []byte) bool { return true })
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	if key.Account != "local" {
		t.Fatalf("signed-out account = %q", key.Account)
	}

	user = "  "
	req := conn.TicketRequest{Kind: conn.StreamKindSFTP, RequestID: "signed-out", Target: conn.ConnectionTarget{
		ServerID: "record", Host: "198.51.100.82", Port: 22, Username: "ops", CredentialRevision: testTargetRevision,
	}}
	header := make(http.Header)
	header.Set("AirTTY-Instance", key.Instance)
	res := requestHTTPWithHeader(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req), header)
	if res.Code != http.StatusOK {
		t.Fatalf("signed-out SSH ticket: %d %s", res.Code, res.Body)
	}
	ticket := decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
	tk, err := s.consume(ticket.Ticket, req.Kind)
	if err != nil {
		t.Fatal(err)
	}
	if tk.session.business.provider != key {
		t.Fatal("signed-out SSH and provider have different scopes")
	}

	user = "A"
	s.AdvanceAccount(user)()
	signedIn := testProviderKey(t, s)
	user = ""
	s.AdvanceAccount(user)()
	back := testProviderKey(t, s)
	if signedIn.Account != "A" || signedIn.Generation <= key.Generation || back.Account != "local" || back.Generation <= signedIn.Generation || s.prompts.HasProvider(back) {
		t.Fatalf("stale signed-out provider reused: %+v -> %+v -> %+v", key, signedIn, back)
	}
}

func TestPullParticipants(t *testing.T) {
	fixture := newCP2Fixture(t, "198.51.100.80:22", p209SSHServerSpec{password: "pw"}, conn.ConnectionTarget{ServerID: "record", AuthMethod: "password"})
	s := fixture.s
	type event struct {
		kind conn.SSEEventType
		data []byte
	}
	register := func(instance string) chan event {
		declareTestInstance(t, s, instance)
		key := testProviderKey(t, s)
		key.Instance = instance
		ch := make(chan event, 8)
		stop, err := s.prompts.RegisterProvider(key, func(k conn.SSEEventType, data []byte) bool { ch <- event{k, data}; return true })
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(stop)
		return ch
	}
	a, b := register("A"), register("B")
	issue := func(instance, id string) *sshBusiness {
		req := conn.TicketRequest{Target: fixture.target, Kind: conn.StreamKindSFTP, RequestID: id}
		req.Target.CredentialRevision = testTargetRevision
		header := make(http.Header)
		if instance != "" {
			header.Set("AirTTY-Instance", instance)
		}
		res := requestHTTPWithHeader(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req), header)
		if res.Code != 200 {
			t.Fatalf("issue %d %s", res.Code, res.Body)
		}
		ticket := decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
		tk, err := s.consume(ticket.Ticket, req.Kind)
		if err != nil {
			t.Fatal(err)
		}
		return tk.session.business
	}
	first, second, cli := issue("A", "one"), issue("B", "two"), issue("", "cli")
	if first.owner.Key() != second.owner.Key() || first.owner.Key() == cli.owner.Key() {
		t.Fatal("incorrect app/CLI domain")
	}
	// Hold first demand until the actual dial has issued its credential prompt.
	_, leave := s.joinAttempt(t.Context(), first)
	defer leave()
	type result struct {
		pc  *sshcore.PooledClient
		err error
	}
	done := make(chan result, 1)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	go func() { pc, err := s.dialBusiness(ctx, second, ""); done <- result{pc, err} }()
	prompt := func(ch chan event, id string) conn.CredentialPrompt {
		ev := receivePTY(t, ch)
		p := decodeHTTPContract[conn.CredentialPrompt](t, ev.data)
		if ev.kind != conn.SSEEventPrompt || !slices.Equal(p.RequestIDs, []string{id}) || !slices.Equal(p.Need, []string{"password"}) {
			t.Fatalf("unexpected prompt %s", ev.data)
		}
		return p
	}
	old := prompt(a, "one")
	leave()
	next := prompt(b, "two")
	if next.FlightID != old.FlightID || next.PromptID == old.PromptID {
		t.Fatal("wrong flight or prompt on handoff")
	}
	key := testProviderKey(t, s)
	key.Instance = "B"
	if err := s.prompts.RespondFrom(key, next.PromptID, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: "pw"}); err != nil {
		t.Fatal(err)
	}
	r := receivePTY(t, done)
	if r.err != nil {
		t.Fatal(r.err)
	}
	defer r.pc.Release()
	if receivePTY(t, a).kind != conn.SSEEventPromptClosed || receivePTY(t, b).kind != conn.SSEEventPromptClosed {
		t.Fatal("missing directed close")
	}
	confirmation := receivePTY(t, b)
	var auth conn.AuthResult
	if confirmation.kind != conn.SSEEventAuthResult || json.Unmarshal(confirmation.data, &auth) != nil || auth.FlightID != next.FlightID || !slices.Equal(auth.Endpoints, []conn.AuthResultEndpoint{{Index: 0, PromptID: next.PromptID, PasswordAccepted: true}}) {
		t.Fatalf("wrong authResult %s", confirmation.data)
	}
	pc, err := s.dialBusiness(t.Context(), first, "")
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	if fixture.srv.dials.Load() != 1 || pc.Done() != r.pc.Done() || len(a)+len(b) != 0 {
		t.Fatal("reuse redialed, prompted or confirmed")
	}
}
