package connsvc

import (
	"errors"
	"net/http"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func TestHTTPRetireRecord(t *testing.T) {
	target := httpGolden[conn.RetireRequest](t, "servers.retire.request").ConnectionTarget
	mock := startHTTPContractSSHServer(t, "", "")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	if err := s.trust.Accept(target.Host, target.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	account, _, err := s.requestAccount()
	if err != nil {
		t.Fatal(err)
	}
	step := plan.Candidates[0]
	current := conn.BuildConnectionRequest(plan, step)
	opts := s.dialOptions(current, "")
	opts.Identity = s.identityContext(account, plan.Target)
	opts.Identity.EffectiveEngine = string(step.Engine)
	opts.Identity.EffectiveRoutePolicy = string(step.PeerService)
	opts.Identity.ReuseDomain = "app"
	old := current
	old.CredentialRevision = "ac473e0a-b63c-4f92-a62d-ad45309f741f"
	active, err := s.pool.Authenticate(t.Context(), old, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer active.Release()
	begin := func(req sshcore.ConnectionRequest, options sshcore.DialOptions) *sshcore.BusinessOwner {
		t.Helper()
		o, err := s.pool.BeginBusiness(req, options)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(o.Close)
		return o
	}
	begin(current, opts)
	cli := opts
	cli.Identity.ReuseDomain = "cli"
	begin(old, cli)
	via := current
	via.ServerID = "downstream"
	via.Host = "192.0.2.19"
	via.JumpChain = []sshcore.JumpConfig{{ID: old.ServerID, Host: old.Host, Port: old.Port, Username: old.Username, AuthMethod: old.AuthMethod, CredentialRevision: old.CredentialRevision}}
	begin(via, opts)
	external := opts
	external.Identity.EffectiveEngine = "openssh"
	dormant := begin(old, external)
	master, _, err := dormant.ExternalScope()
	if err != nil {
		t.Fatal(err)
	}
	dormant.Close()
	other := opts
	other.Identity.AccountGeneration++
	begin(old, other)
	path := "servers/" + target.ServerID + "/retire"
	response := requestHTTPGolden(t, s, http.MethodPost, path, "servers.retire")
	assertHTTPGolden[any](t, response, http.StatusNoContent, "servers.retire")
	live, err := s.pool.Authenticate(t.Context(), current, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer live.Release()
	// C3 has already committed when a delayed C2 and a duplicate C3 arrive.
	// Neither may retire the current declaration, even with a different body.
	late := target
	late.CredentialRevision = old.CredentialRevision
	for _, seq := range []uint64{2, 3} {
		body := marshalHTTPFixture(t, conn.RetireRequest{ConnectionTarget: late, PublishSeq: seq})
		if r := requestHTTP(t, s, http.MethodPost, path, body); r.Code != http.StatusNoContent {
			t.Fatalf("late retire %d: %d %s", seq, r.Code, r.Body)
		}
		begin(current, opts)
	}
	if !active.IsAlive() {
		t.Fatal("retirement interrupted existing transport")
	}
	for _, o := range []sshcore.DialOptions{opts, cli} {
		if fresh, err := s.pool.BeginBusiness(old, o); !errors.Is(err, sshcore.ErrScopeInvalidated) {
			if fresh != nil {
				fresh.Close()
			}
			t.Fatalf("stale %s business admitted: %v", o.Identity.ReuseDomain, err)
		}
	}
	if master.Err() == nil {
		t.Fatal("stale dormant external master still available")
	}
	if fresh, err := s.pool.BeginBusiness(via, opts); !errors.Is(err, sshcore.ErrScopeInvalidated) {
		if fresh != nil {
			fresh.Close()
		}
		t.Fatalf("stale jump admitted: %v", err)
	}
	begin(current, opts)
	begin(old, other)
	active.Release()
	if !live.IsAlive() {
		t.Fatal("late retirement closed C3")
	}
	if s.pool.ActiveCount() != 1 {
		t.Fatal("idle retired transport retained")
	}
}

func TestHTTPRetireValidation(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	target := httpGolden[conn.RetireRequest](t, "servers.retire.request").ConnectionTarget
	path := "servers/" + target.ServerID + "/retire"
	if r := requestHTTP(t, s, http.MethodPost, path, marshalHTTPFixture(t, target)); r.Code != http.StatusBadRequest {
		t.Fatalf("missing publishSeq accepted: %d", r.Code)
	}
	if r := requestHTTPGolden(t, s, http.MethodPost, "servers/wrong/retire", "servers.retire"); r.Code != http.StatusBadRequest {
		t.Fatal(r.Code)
	}
	if r := requestHTTP(t, s, http.MethodPost, path, []byte(`{"serverId":"airtty-example","password":"material"}`)); r.Code != http.StatusBadRequest {
		t.Fatal(r.Code)
	}
	request := conn.RetireRequest{ConnectionTarget: target}
	if r := requestHTTP(t, s, http.MethodPost, path, marshalHTTPFixture(t, request)); r.Code != http.StatusBadRequest {
		t.Fatalf("zero publishSeq accepted: %d", r.Code)
	}
	request.PublishSeq = 1
	request.CredentialRevision = ""
	if r := requestHTTP(t, s, http.MethodPost, path, marshalHTTPFixture(t, request)); r.Code != http.StatusBadRequest {
		t.Fatal(r.Code)
	}
}
