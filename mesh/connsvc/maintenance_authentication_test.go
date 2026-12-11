package connsvc

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const (
	maintenanceFixturePassword = "fixture-password"
	maintenanceFixtureSession  = "f437132d-6fbb-4b86-a7ae-008471477f6c"
)

func TestSSHCoreMaintenanceAuthentication(t *testing.T) {
	for _, path := range []string{"test", "deploy-key", "forwards/sync"} {
		t.Run(path, func(t *testing.T) {
			for _, outcome := range []struct {
				name          string
				answer        conn.PromptRespondRequest
				authenticated bool
			}{
				{"accepted", conn.PromptRespondRequest{Accepted: true, Secret: maintenanceFixturePassword}, true},
				{"rejected", conn.PromptRespondRequest{Accepted: true, Secret: "fixture-incorrect-password"}, false},
				{"cancelled", conn.PromptRespondRequest{Reason: "cancelled"}, false},
			} {
				t.Run(outcome.name, func(t *testing.T) {
					mock := startHTTPContractSSHServer(t, "", maintenanceFixturePassword)
					s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
					verifySSHCoreMaintenanceAuthentication(t, s, mock.key, path, outcome.answer, outcome.authenticated, outcome.authenticated)
				})
			}
		})
	}
}

func TestSSHCoreMaintenanceAuthenticationSurvivesProbeFailure(t *testing.T) {
	addr, key, _ := startAuxiliarySSHServerWithConfig(t, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			if string(supplied) != maintenanceFixturePassword {
				return nil, errors.New("fixture password rejected")
			}
			return nil, nil
		},
	}, func(channel ssh.Channel, requests <-chan *ssh.Request) {
		defer channel.Close()
		ssh.DiscardRequests(requests) // Reject the remote exec request after SSH login.
	})
	s := newHTTPContractService(t, Hooks{DialTCP: func(ctx context.Context, network, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		var dialer net.Dialer
		wire, err := dialer.DialContext(ctx, network, addr)
		return wire, bypass.Bound{}, err
	}})
	answer := conn.PromptRespondRequest{Accepted: true, Secret: maintenanceFixturePassword}
	verifySSHCoreMaintenanceAuthentication(t, s, key, "test", answer, true, false)
}

func verifySSHCoreMaintenanceAuthentication(t *testing.T, s *Service, key ssh.PublicKey, path string, answer conn.PromptRespondRequest, authenticated, succeeded bool) {
	t.Helper()
	stream := subscribeStreamEvents(t, s)
	body := marshalHTTPFixture(t, maintenanceAuthenticationRequest(t, path))
	result := make(chan *httptest.ResponseRecorder, 1)
	go func() { result <- requestHTTP(t, s, http.MethodPost, path, body) }()

	host := waitForMaintenanceAuthenticationPrompt(t, stream, sshcore.PromptHostKeyUnknown)
	if host.Fingerprint != ssh.FingerprintSHA256(key) {
		t.Fatalf("prompt fingerprint = %q, want fixture host key", host.Fingerprint)
	}
	respondToMaintenanceAuthenticationPrompt(t, s, host, conn.PromptRespondRequest{Accepted: true, Remember: true})
	password := waitForMaintenanceAuthenticationPrompt(t, stream, sshcore.PromptPassword)
	respondToMaintenanceAuthenticationPrompt(t, s, password, answer)

	select {
	case response := <-result:
		verifyMaintenanceAuthenticationResponse(t, response, path, authenticated, succeeded)
	case <-time.After(5 * time.Second):
		t.Fatal("maintenance request did not finish after password prompt resolved")
	}
	verifyMaintenanceAuthenticationEvents(t, s, host.PromptID, password.PromptID, answer.Reason == "cancelled", authenticated)
}

func maintenanceAuthenticationRequest(t *testing.T, path string) any {
	t.Helper()
	target := conn.Target{
		ServerID: "maintenance-auth-fixture", Host: "192.0.2.10", Port: 22, Username: "fixture",
		Engine: conn.EnginePreferSSHCore, AuthMethod: "password",
	}
	switch path {
	case "test":
		return conn.TestRequest{SessionID: maintenanceFixtureSession, Target: target}
	case "deploy-key":
		req := httpGolden[conn.DeployKeyRequest](t, "deploy-key.request")
		req.SessionID, req.Target = maintenanceFixtureSession, target
		return req
	case "forwards/sync":
		req := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request")
		req.SessionID, req.ServerID, req.Target = maintenanceFixtureSession, target.ServerID, &target
		req.Rules[0].BindPort = 0
		return req
	default:
		t.Fatalf("unexpected maintenance path %q", path)
		return nil
	}
}

func waitForMaintenanceAuthenticationPrompt(t *testing.T, stream *eventTestStream, kind string) conn.Prompt {
	t.Helper()
	for {
		event := stream.next(t)
		switch event.kind {
		case conn.SSEEventPrompt:
			prompt := decodeHTTPContract[conn.Prompt](t, event.data)
			if prompt.SessionID != maintenanceFixtureSession || prompt.Kind != kind {
				t.Fatalf("unexpected prompt %s for %s, want %s for %s", prompt.Kind, prompt.SessionID, kind, maintenanceFixtureSession)
			}
			return prompt
		case conn.SSEEventState:
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.SessionID == maintenanceFixtureSession && state.State != conn.SessionStateConnecting {
				t.Fatalf("unexpected state %s before %s prompt", state.State, kind)
			}
		}
	}
}

func respondToMaintenanceAuthenticationPrompt(t *testing.T, s *Service, prompt conn.Prompt, answer conn.PromptRespondRequest) {
	t.Helper()
	response := requestHTTP(t, s, http.MethodPost, "prompts/"+prompt.PromptID, marshalHTTPFixture(t, answer))
	if response.Code != http.StatusNoContent {
		t.Fatalf("prompt response = HTTP %d: %s", response.Code, response.Body)
	}
}

func verifyMaintenanceAuthenticationResponse(t *testing.T, response *httptest.ResponseRecorder, path string, authenticated, succeeded bool) {
	t.Helper()
	if response.Code != http.StatusOK {
		t.Fatalf("maintenance response = HTTP %d: %s", response.Code, response.Body)
	}
	switch path {
	case "test":
		report := decodeHTTPContract[conn.TestResponse](t, response.Body.Bytes())
		if report.Engine != proto.EngineSSHCore || report.Authenticated != authenticated || report.OK != succeeded {
			t.Fatalf("unexpected connection report: %+v", report)
		}
	case "deploy-key":
		report := decodeHTTPContract[conn.DeployKeyResponse](t, response.Body.Bytes())
		if report.OK != succeeded {
			t.Fatalf("unexpected deployment report: %+v", report)
		}
	case "forwards/sync":
		report := decodeHTTPContract[conn.ForwardsSyncResponse](t, response.Body.Bytes())
		if report.OK != succeeded {
			t.Fatalf("unexpected forward report: %+v", report)
		}
		if succeeded && (len(report.Statuses) != 1 || report.Statuses[0].State != sshcore.ForwardStateActive || report.Statuses[0].BoundAddress == "") {
			t.Fatalf("forward not active on a fixture port: %+v", report.Statuses)
		}
	}
}

func verifyMaintenanceAuthenticationEvents(t *testing.T, s *Service, hostPromptID, passwordPromptID string, cancelled, authenticated bool) {
	t.Helper()
	if entry, _ := s.sessionSSH(maintenanceFixtureSession); entry != nil {
		t.Fatal("service retained finished maintenance session")
	}
	var lifecycleRetained bool
	stop := s.lifecycle.ObserveSessionEvents(func(event conn.RouteEvent) {
		lifecycleRetained = lifecycleRetained || event.SessionID == maintenanceFixtureSession
	}, func(event conn.StateEvent) {
		lifecycleRetained = lifecycleRetained || event.SessionID == maintenanceFixtureSession
	}, nil)
	stop()
	if lifecycleRetained {
		t.Fatal("lifecycle retained finished maintenance session")
	}

	s.events.mu.Lock()
	defer s.events.mu.Unlock()
	if _, retained := s.events.sessions[maintenanceFixtureSession]; retained || len(s.events.prompts) != 0 {
		t.Fatal("event snapshot retained maintenance session or prompts")
	}

	var states []conn.SessionState
	var closures []conn.PromptClosedEvent
	var connected int
	for id := uint64(1); id <= s.events.lastID; id++ {
		event := s.events.replay[s.events.ringIndex(id)]
		switch event.kind {
		case conn.SSEEventPromptClosed:
			closures = append(closures, decodeHTTPContract[conn.PromptClosedEvent](t, event.data))
		case conn.SSEEventState:
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.SessionID != maintenanceFixtureSession {
				t.Fatalf("maintenance state %s used session ID %q", state.State, state.SessionID)
			}
			states = append(states, state.State)
			if state.State == conn.SessionStateConnected {
				if len(closures) != 2 {
					t.Fatalf("connected before both prompt answers: %+v", closures)
				}
				connected++
			}
		}
	}
	wantPasswordClosure := conn.PromptClosedAnswered
	if cancelled {
		wantPasswordClosure = conn.PromptClosedCancelled
	}
	if len(closures) != 2 || closures[0].PromptID != hostPromptID || closures[0].Reason != conn.PromptClosedAnswered ||
		closures[1].PromptID != passwordPromptID || closures[1].Reason != wantPasswordClosure {
		t.Fatalf("unexpected prompt closures: %+v", closures)
	}
	if len(states) < 2 || states[0] != conn.SessionStateConnecting || states[len(states)-1] != conn.SessionStateClosed ||
		(authenticated && connected != 1) || (!authenticated && connected != 0) {
		t.Fatalf("unexpected state sequence for authenticated=%t: %v (connected count: %d)", authenticated, states, connected)
	}
	t.Logf("Caller session %s emitted %v (authenticated=%t, cancelled=%t) and was removed", maintenanceFixtureSession, states, authenticated, cancelled)
}
