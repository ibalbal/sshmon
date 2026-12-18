package connsvc

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"sshmon/mesh/conn"
)

func testProviderKey(t *testing.T, s *Service) conn.ProviderKey {
	t.Helper()
	r := httptest.NewRequest(http.MethodGet, "/", nil)
	r.Header.Set("AirTTY-Instance", "primary")
	key, err := s.providerKey(r)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func testProviderFlight(t *testing.T, s *Service) *conn.ProviderFlight {
	f := s.prompts.NewProviderFlight("flight", "attempt")
	t.Cleanup(f.Join(testProviderKey(t, s), "request"))
	return f
}

func subscribeTestPrompts(t *testing.T, s *Service) (<-chan conn.Prompt, func()) {
	prompts := make(chan conn.Prompt, 64)
	stop, err := s.prompts.RegisterProvider(testProviderKey(t, s), func(kind conn.SSEEventType, data []byte) bool {
		if kind == conn.SSEEventPrompt {
			var p struct{ PromptID, Kind string }
			if err := json.Unmarshal(data, &p); err != nil {
				t.Error(err)
				return false
			}
			prompts <- conn.Prompt{PromptID: p.PromptID, Kind: p.Kind}
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	return prompts, stop
}

func TestHTTPNonInteractiveMaintenanceTrustRequired(t *testing.T) {
	mock := startHTTPContractSSHServer(t, "", "")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	prompts, unsubscribe := subscribeTestPrompts(t, s)
	defer unsubscribe()
	interactive := false

	deployRequest := httpGolden[conn.DeployKeyRequest](t, "deploy-key.request")
	deployRequest.Interactive = &interactive
	forwardsRequest := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request")
	forwardsRequest.Interactive = &interactive
	forwardsRequest.Rules[0].BindPort = 0

	for _, tc := range []struct {
		path string
		req  any
	}{
		{path: "deploy-key", req: deployRequest},
		{path: "forwards/sync", req: forwardsRequest},
	} {
		t.Run(tc.path, func(t *testing.T) {
			res := requestHTTP(t, s, http.MethodPost, tc.path, marshalHTTPFixture(t, tc.req))
			api := assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeHostKeyUnknown)
			if api.Retryable || api.Stage != conn.StageHostIdentity {
				t.Fatalf("unexpected host identity error: %+v", api)
			}
		})
	}

	select {
	case prompt := <-prompts:
		t.Fatalf("noninteractive request emitted prompt kind %q", prompt.Kind)
	default:
	}
}

// A valid maintenance request must receive a terminal SSH error rather than
// a business result with empty stages/statuses.
func TestMaintenanceErrorContract(t *testing.T) {
	for _, code := range []conn.ErrorCode{conn.ErrCodeAuthRequired, conn.ErrCodeAuthFailed, conn.ErrCodeCancelled, conn.ErrCodePolicyDenied} {
		cause := conn.APIError{Code: code, Message: string(code)}
		err := maintenanceError(cause)
		if err == nil || conn.ToAPIError(err, "").Code != code {
			t.Fatalf("lost maintenance error %s: %v", code, err)
		}
	}
}
