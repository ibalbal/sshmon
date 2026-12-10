package connsvc

import (
	"net/http"
	"testing"

	"sshmon/mesh/conn"
)

func subscribeTestPrompts(broker *conn.Broker) (<-chan conn.Prompt, func()) {
	prompts := make(chan conn.Prompt, 64)
	stop := broker.ObservePromptEvents(func(prompt conn.Prompt, _ bool) {
		select {
		case prompts <- prompt:
		default:
			panic("test prompt buffer exhausted")
		}
	}, nil)
	return prompts, stop
}

func TestHTTPNonInteractiveMaintenanceTrustRequired(t *testing.T) {
	mock := startHTTPContractSSHServer(t, "", "")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	prompts, unsubscribe := subscribeTestPrompts(s.prompts)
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
