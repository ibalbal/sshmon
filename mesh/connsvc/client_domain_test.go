package connsvc

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestUnknownInstanceRequiresHello(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	r := httptest.NewRequest(http.MethodPost, "/", nil)
	r.Header.Set(proto.ControlInstanceHeader, "undeclared")
	target := conn.ConnectionTarget{ServerID: "record", Host: "192.0.2.2", Username: "user", Port: 22, CredentialRevision: testTargetRevision}
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	if b, err := s.beginSSH(r, plan, "request", ""); err == nil {
		b.Close()
		t.Error("SSH accepted an undeclared client instance")
	}
	res := requestHTTPWithHeader(t, s, http.MethodPost, "plan", marshalHTTPFixture(t, target), r.Header)
	assertHTTPAPIError(t, res, http.StatusPreconditionRequired, conn.ErrCodeHelloRequired)
}

func TestHelloDeterminesSSHReuseDomain(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	hello := func(instance, client string) int {
		h := make(http.Header)
		h.Set(proto.ControlInstanceHeader, instance)
		h.Set(proto.ControlClientHeader, client)
		return requestHTTPWithHeader(t, s, http.MethodGet, "hello", nil, h).Code
	}
	for instance, client := range map[string]string{"A": "app/1", "B": "app", "C": "cli/e2e", "D": "cli"} {
		if code := hello(instance, client); code != 200 {
			t.Fatalf("hello %s: %d", client, code)
		}
	}
	register := func(instance string) func() {
		key := testProviderKey(t, s)
		key.Instance = instance
		stop, err := s.prompts.RegisterProvider(key, func(conn.SSEEventType, []byte) bool { return true })
		if err != nil {
			t.Fatal(err)
		}
		return stop
	}
	target := conn.ConnectionTarget{ServerID: "record", Host: "192.0.2.2", Username: "user", Port: 22, CredentialRevision: testTargetRevision}
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	issue := func(instance string) *sshBusiness {
		r := httptest.NewRequest(http.MethodPost, "/", nil)
		// Only the hello declared the client type.
		r.Header.Set(proto.ControlInstanceHeader, instance)
		b, err := s.beginSSH(r, plan, "request", "")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { b.Close() })
		return b
	}
	defer register("A")()
	stop := register("C")
	app, appWithoutProvider, cli := issue("A"), issue("B"), issue("C")
	owner := &session{provider: cli.provider, requestID: "cli-request"}
	if got := (&sshCorePTY{service: s, business: cli}).recoveryBusiness(owner); got.provider != cli.provider {
		t.Error("CLI lost same-domain recovery participant")
	}
	if got := (&sshCorePTY{service: s, business: app}).recoveryBusiness(owner); got.provider.Instance != "" {
		t.Error("CLI provider entered App recovery")
	}
	stop()
	if app.owner.Key() != appWithoutProvider.owner.Key() || app.identity.ReuseDomain != "app" {
		t.Error("App domain changed with provider availability")
	}
	if app.owner.Key() == cli.owner.Key() || cli.provider.Instance != "C" {
		t.Error("CLI provider shared App transport or lost its prompt identity")
	}
	if cli.owner.Key() != issue("C").owner.Key() || cli.owner.Key() == issue("D").owner.Key() {
		t.Error("CLI domain must be stable and per instance")
	}
	if code := hello("C", "app/1"); code < 400 {
		t.Error("hello changed the kind of a live instance")
	}
}
