package connsvc

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const (
	maintenanceRequestID       = "f5bcffef-7044-4bd4-82cc-0a33c05d2968"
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
				{"accepted", conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: maintenanceFixturePassword}, true},
				{"rejected", conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: "fixture-incorrect-password"}, false},
				{"cancelled", conn.PromptRespondRequest{Result: sshcore.CredentialCancelled}, false},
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
	answer := conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: maintenanceFixturePassword}
	verifySSHCoreMaintenanceAuthentication(t, s, key, "test", answer, true, false)
}

func verifySSHCoreMaintenanceAuthentication(t *testing.T, s *Service, key ssh.PublicKey, path string, answer conn.PromptRespondRequest, authenticated, succeeded bool) {
	t.Helper()
	type event struct {
		kind conn.SSEEventType
		data []byte
	}
	events := make(chan event, 16)
	stop, err := s.prompts.RegisterProvider(testProviderKey(t, s), func(kind conn.SSEEventType, data []byte) bool {
		select {
		case events <- event{kind, data}:
			return true
		default:
			return false
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	body := marshalHTTPFixture(t, maintenanceAuthenticationRequest(t, path))
	result := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		result <- requestHTTPWithHeader(t, s, http.MethodPost, path, body, http.Header{"Airtty-Instance": {"primary"}})
	}()
	var hostID, passwordID string
	var closures []conn.PromptClosedEvent
	var confirmation *conn.AuthResult
	handle := func(ev event) {
		switch ev.kind {
		case conn.SSEEventPrompt:
			var prompt struct {
				Kind, SessionID, PromptID, Fingerprint, CredentialRevision, ServerID string
				Need, RequestIDs                                                     []string
			}
			if err := json.Unmarshal(ev.data, &prompt); err != nil {
				t.Fatal(err)
			}
			if !slices.Contains(prompt.RequestIDs, maintenanceRequestID) {
				t.Fatalf("missing request id: %s", ev.data)
			}
			reply := answer
			switch prompt.Kind {
			case sshcore.PromptHostKeyUnknown:
				if prompt.SessionID != maintenanceFixtureSession || prompt.Fingerprint != ssh.FingerprintSHA256(key) {
					t.Fatalf("wrong host: %s", ev.data)
				}
				hostID = prompt.PromptID
				reply = conn.PromptRespondRequest{Accepted: true, Remember: true}
			case "credential":
				if hostID == "" || passwordID != "" || !slices.Equal(prompt.Need, []string{"password"}) || prompt.CredentialRevision == "" {
					t.Fatalf("unexpected credential prompt: %s", ev.data)
				}
				passwordID = prompt.PromptID
			case sshcore.PromptPassword:
				// The server may allow another interactive candidate after rejecting
				// the static password. Reject retries without changing the supplied value.
				if authenticated || answer.Result == sshcore.CredentialCancelled {
					t.Fatal("unexpected interactive password request")
				}
				reply = conn.PromptRespondRequest{Accepted: false}
			default:
				t.Fatalf("unexpected prompt: %s", ev.data)
			}
			response := requestHTTPWithHeader(t, s, http.MethodPost, "prompts/"+prompt.PromptID, marshalHTTPFixture(t, reply), http.Header{"Airtty-Instance": {"primary"}})
			if response.Code != http.StatusNoContent {
				t.Fatalf("answer failed: %d %s", response.Code, response.Body)
			}
		case conn.SSEEventPromptClosed:
			closures = append(closures, decodeHTTPContract[conn.PromptClosedEvent](t, ev.data))
		case conn.SSEEventAuthResult:
			if confirmation != nil {
				t.Fatal("duplicate authResult")
			}
			result := decodeHTTPContract[conn.AuthResult](t, ev.data)
			confirmation = &result
		default:
			t.Fatalf("unexpected event %s", ev.kind)
		}
	}
	timer := time.NewTimer(8 * time.Second)
	defer timer.Stop()
	var response *httptest.ResponseRecorder
	for response == nil {
		select {
		case ev := <-events:
			handle(ev)
		case response = <-result:
		case <-timer.C:
			t.Fatal("maintenance request did not finish")
		}
	}
	for len(events) > 0 {
		handle(<-events)
	}
	if hostID == "" || passwordID == "" || len(closures) < 2 || closures[0].PromptID != hostID || closures[0].Reason != conn.PromptClosedAnswered || closures[1].PromptID != passwordID {
		t.Fatalf("wrong closures %+v, response %d %s", closures, response.Code, response.Body)
	}
	cancelled := answer.Result == sshcore.CredentialCancelled
	if (closures[1].Reason == conn.PromptClosedCancelled) != cancelled {
		t.Fatalf("wrong close reason %+v", closures[1])
	}
	if authenticated {
		if confirmation == nil || len(confirmation.Endpoints) != 1 || confirmation.Endpoints[0].PromptID != passwordID || !confirmation.Endpoints[0].PasswordAccepted {
			t.Fatalf("missing password acceptance: %+v", confirmation)
		}
		verifyMaintenanceAuthenticationResponse(t, response, path, authenticated, succeeded)
	} else {
		if confirmation != nil || response.Code < 400 {
			t.Fatalf("false authentication success: %+v %d %s", confirmation, response.Code, response.Body)
		}
		api := decodeHTTPContract[conn.APIError](t, response.Body.Bytes())
		if cancelled && api.Code != conn.ErrCodeCancelled {
			t.Fatalf("cancel became %+v", api)
		}
		if !cancelled && api.Code != conn.ErrCodeAuthFailed && api.Code != conn.ErrCodeAuthRequired && api.Code != conn.ErrCodeCancelled {
			t.Fatalf("rejection became %+v", api)
		}
	}
	if answer.Password != "" && strings.Contains(response.Body.String(), answer.Password) {
		t.Fatal("password leaked in response")
	}
	verifyMaintenanceAuthenticationEvents(t, s, authenticated)
}

func maintenanceAuthenticationRequest(t *testing.T, path string) any {
	t.Helper()
	target := conn.ConnectionTarget{
		ServerID: "maintenance-auth-fixture", Host: "192.0.2.10", Port: 22, Username: "fixture",
		Engine: conn.EnginePreferSSHCore, AuthMethod: "password", CredentialRevision: "a01258ba-73c0-4526-b9ac-a183a332d05c",
	}
	switch path {
	case "test":
		return conn.TestRequest{RequestID: maintenanceRequestID, SessionID: maintenanceFixtureSession, Target: target}
	case "deploy-key":
		req := httpGolden[conn.DeployKeyRequest](t, "deploy-key.request")
		req.RequestID = maintenanceRequestID
		req.SessionID, req.Target = maintenanceFixtureSession, target
		return req
	case "forwards/sync":
		req := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request")
		req.RequestID = maintenanceRequestID
		req.SessionID, req.ServerID, req.Target = maintenanceFixtureSession, target.ServerID, &target
		req.Rules[0].BindPort = 0
		return req
	default:
		t.Fatalf("unexpected maintenance path %q", path)
		return nil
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

func verifyMaintenanceAuthenticationEvents(t *testing.T, s *Service, authenticated bool) {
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
	if _, retained := s.events.sessions[maintenanceFixtureSession]; retained {
		t.Fatal("event snapshot retained maintenance session or prompts")
	}

	var states []conn.SessionState
	var connected int
	for id := uint64(1); id <= s.events.lastID; id++ {
		event := s.events.replay[s.events.ringIndex(id)]
		switch event.kind {
		case conn.SSEEventPromptClosed, conn.SSEEventPrompt, conn.SSEEventAuthResult:
			t.Fatal("private event in public replay")
		case conn.SSEEventState:
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.SessionID != maintenanceFixtureSession {
				t.Fatalf("maintenance state %s used session ID %q", state.State, state.SessionID)
			}
			states = append(states, state.State)
			if state.State == conn.SessionStateConnected {
				connected++
			}
		}
	}
	if len(states) < 2 || states[0] != conn.SessionStateConnecting || states[len(states)-1] != conn.SessionStateClosed ||
		(authenticated && connected != 1) || (!authenticated && connected != 0) {
		t.Fatalf("unexpected state sequence for authenticated=%t: %v (connected count: %d)", authenticated, states, connected)
	}
}
