//go:build darwin

package connsvc

import (
	"net"
	"net/http"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func TestHTTPOpenSSHForwardGolden(t *testing.T) {
	addr, key, accepted := startAuxiliarySSHServer(t)
	s, _ := newOpenSSHIntegration(t, addr, Hooks{})
	target := sshFixtureTarget(addr)
	target.Engine = conn.EnginePreferOpenSSH
	seedSSHFixtureTrust(t, s, target, key)
	rules := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request").Rules
	rules[0].BindPort = 0
	req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: rules}
	resp := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
	got := assertHTTPGolden[conn.ForwardsSyncResponse](t, resp, http.StatusOK, "forwards.sync.openssh")
	if !got.OK || len(got.Statuses) != 1 || got.Statuses[0].State != sshcore.ForwardStateActive {
		t.Fatalf("cold OpenSSH forward sync: %+v", got)
	}
	bound := got.Statuses[0].BoundAddress
	select {
	case <-accepted:
	default:
		t.Fatal("forward never connected to the SSH server")
	}
	rules[0].Enabled = false
	resp = requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
	stopped := decodeHTTPContract[conn.ForwardsSyncResponse](t, resp.Body.Bytes())
	if resp.Code != http.StatusOK || !stopped.OK || len(stopped.Statuses) != 1 || stopped.Statuses[0].State != sshcore.ForwardStateStopped {
		t.Fatalf("disabled OpenSSH sync: %d %+v", resp.Code, stopped)
	}
	var dialer net.Dialer
	if listener, err := dialer.DialContext(t.Context(), "tcp", bound); err == nil {
		listener.Close()
		t.Fatalf("OpenSSH listener at %s remains after disabling the rule", bound)
	}
}
