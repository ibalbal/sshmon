package connsvc

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
	"testing"
)

const testTargetRevision = "2b9f3c1e-6d4a-4e8b-9a7c-5f1e0d2c3b4a"

// testHopRevision is a stable revision per hop record ID.
func testHopRevision(id string) string {
	sum := sha256.Sum256([]byte("airtty-test-hop\x00" + id))
	sum[6] = sum[6]&0x0f | 0x40
	sum[8] = sum[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", sum[0:4], sum[4:6], sum[6:8], sum[8:10], sum[10:16])
}

// testWithRevisions plays the platform registry: a business request's target and
// every declared hop carry a credentialRevision unless the test set one.
func testWithRevisions(t *testing.T, body []byte) []byte {
	t.Helper()
	var fields map[string]json.RawMessage
	if json.Unmarshal(body, &fields) != nil || fields == nil || len(fields["target"]) == 0 {
		return body
	}
	var target map[string]any
	if json.Unmarshal(fields["target"], &target) != nil || target == nil {
		return body
	}
	if _, ok := target["credentialRevision"]; !ok {
		target["credentialRevision"] = testTargetRevision
	}
	if hops, ok := target["jumpChain"].([]any); ok {
		for _, h := range hops {
			if hop, ok := h.(map[string]any); ok {
				if _, set := hop["credentialRevision"]; !set {
					id, _ := hop["id"].(string)
					hop["credentialRevision"] = testHopRevision(id)
				}
			}
		}
	}
	raw, err := json.Marshal(target)
	if err != nil {
		t.Fatal(err)
	}
	fields["target"] = raw
	if fields["requestId"] == nil {
		fields["requestId"], _ = json.Marshal(rand.Text())
	}
	out, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func issuePullTicket(t *testing.T, s *Service, req conn.TicketRequest) conn.TicketResponse {
	t.Helper()
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req))
	if res.Code != 200 {
		t.Fatalf("ticket HTTP %d: %s", res.Code, res.Body)
	}
	return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
}

// Test-side store for the simulated provider. Never attached to a ticket.
type providerFixture struct {
	Target *conn.EndpointCredentials
	Hops   map[string]conn.EndpointCredentials
}

// Direct process tests bypass the ticket handler but still need a real owner.
func attachOpenSSHBusiness(t *testing.T, s *Service, entry *session) {
	t.Helper()
	entry.target.CredentialRevision = testTargetRevision
	entry.plan.Target = entry.target
	r := httptest.NewRequest(http.MethodPost, "/v1/conn/ticket", nil)
	r.Header.Set("AirTTY-Instance", testProviderKey(t, s).Instance)
	b, err := s.beginSSH(r, entry.plan, entry.id, "")
	if err != nil {
		t.Fatal(err)
	}
	entry.business, entry.provider, entry.requestID = b, b.provider, b.requestID
}

// Answer on a separate goroutine: provider callbacks run under the broker lock.
func installPullProvider(t *testing.T, s *Service, creds *providerFixture, interactive ...func(conn.Prompt) conn.PromptRespondRequest) func() {
	t.Helper()
	key := testProviderKey(t, s)
	stop, err := s.prompts.RegisterProvider(key, func(kind conn.SSEEventType, data []byte) bool {
		if kind != conn.SSEEventPrompt {
			return true
		}
		var prompt conn.CredentialPrompt
		if err := json.Unmarshal(data, &prompt); err != nil {
			t.Error(err)
			return false
		}
		go func() {
			answer := conn.PromptRespondRequest{Result: sshcore.CredentialMissing}
			if prompt.Kind == "credential" {
				var ep conn.EndpointCredentials
				if creds != nil {
					if prompt.Endpoint.Role == "transit" {
						ep = creds.Hops[prompt.Endpoint.RecordID]
					} else if creds.Target != nil {
						ep = *creds.Target
					}
				}
				switch prompt.Need[0] {
				case "password":
					answer.Password = ep.Password
				case "privateKey":
					answer.PrivateKeyPEM = ep.PrivateKeyPEM
				case "passphrase":
					answer.Passphrase = ep.Passphrase
				case "certificatePEM":
					answer.CertificatePEM = ep.CertificatePEM
				case "externalKeyCertificates":
					answer.ExternalKeyCertificates = ep.ExternalKeyCertificates
				}
				if answer.Password != "" || answer.PrivateKeyPEM != "" || answer.Passphrase != "" || answer.CertificatePEM != "" || len(answer.ExternalKeyCertificates) > 0 {
					answer.Result = sshcore.CredentialAvailable
				}
			} else if len(interactive) > 0 {
				var raw map[string]json.RawMessage
				json.Unmarshal(data, &raw)
				for _, k := range []string{"flightId", "attemptId", "requestIds"} {
					delete(raw, k)
				}
				blob, _ := json.Marshal(raw)
				var p conn.Prompt
				if err := json.Unmarshal(blob, &p); err != nil {
					t.Error(err)
					return
				}
				answer = interactive[0](p)
			}
			_ = s.prompts.RespondFrom(key, prompt.PromptID, answer)
		}()
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stop)
	return stop
}
