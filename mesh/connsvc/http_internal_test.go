package connsvc

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
)

func TestOpenSSHHelperTokenRevocation(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	ticket, err := s.issueTicket(conn.TicketRequest{Kind: conn.StreamKindPTY, RequestID: "initial"}, conn.RoutePlan{}, nil, testProviderKey(t, s))
	if err != nil {
		t.Fatal(err)
	}
	entry := s.sessions[ticket.SessionID]
	grant, token, err := newHelperGrant(s.ctx, entry)
	if err != nil {
		t.Fatal(err)
	}
	defer s.revokeHelper(grant)

	if err := s.registerHelper(entry, grant); err == nil {
		t.Fatal("registered helper for a pending ticket")
	}
	assertHelperHTTPRejected(t, s, token)
	if _, err := s.consume(ticket.Ticket, conn.StreamKindPTY); err != nil {
		t.Fatal(err)
	}
	if err := s.registerHelper(entry, grant); err != nil {
		t.Fatal(err)
	}
	req := helperAskpassTestRequest(token)
	withControl := req.Clone(context.Background())
	withControl.Header.Set("X-SSHMon-Control-Token", "unrelated")
	result := httptest.NewRecorder()
	s.Handler().ServeHTTP(result, withControl)
	if result.Code != http.StatusUnauthorized {
		t.Fatalf("combined helper and control credential: HTTP %d", result.Code)
	}
	result = httptest.NewRecorder()
	s.Handler().ServeHTTP(result, req)
	if result.Code != http.StatusNoContent {
		t.Fatalf("FIDO2 notification: HTTP %d %s", result.Code, result.Body.String())
	}
	s.events.mu.Lock()
	pending := 0
	for _, event := range s.events.replay {
		if event.kind == conn.SSEEventPrompt {
			pending++
		}
	}
	s.events.mu.Unlock()
	if pending != 0 {
		t.Fatalf("notification created %d public prompts", pending)
	}
	if !s.closeSession(entry.id) {
		t.Fatal("session close failed")
	}
	result = httptest.NewRecorder()
	s.Handler().ServeHTTP(result, helperAskpassTestRequest(token))
	assertHTTPAPIError(t, result, http.StatusBadRequest, conn.ErrCodeAuthRequired)
	// An attached session can once again receive notifications from this process.
	second, err := s.issueTicket(conn.TicketRequest{Kind: conn.StreamKindPTY, RequestID: "reattached"}, conn.RoutePlan{}, nil, testProviderKey(t, s))
	if err != nil {
		t.Fatal(err)
	}
	attached, err := s.consume(second.Ticket, conn.StreamKindPTY)
	if err != nil {
		t.Fatal(err)
	}
	s.rebindHelper(attached.session, grant)
	assertHelperNoticeOwner(t, s, token, second.SessionID)
	s.revokeHelper(grant)
	assertHelperHTTPRejected(t, s, token)
}

func assertHelperNoticeOwner(t *testing.T, s *Service, token, sessionID string) {
	t.Helper()
	notifications := make(chan conn.Prompt, 1)
	stop, err := s.prompts.RegisterProvider(testProviderKey(t, s), func(kind conn.SSEEventType, data []byte) bool {
		var p struct{ SessionID string }
		if kind == conn.SSEEventPrompt && json.Unmarshal(data, &p) == nil {
			notifications <- conn.Prompt{SessionID: p.SessionID}
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	result := httptest.NewRecorder()
	s.Handler().ServeHTTP(result, helperAskpassTestRequest(token))
	if result.Code != http.StatusNoContent {
		t.Fatalf("reattached notification: HTTP %d %s", result.Code, result.Body.String())
	}
	select {
	case got := <-notifications:
		if got.SessionID != sessionID {
			t.Fatalf("notification bound to %q, want %q", got.SessionID, sessionID)
		}
	default:
		t.Fatal("reattached notification was not published")
	}
}

func helperAskpassTestRequest(token string) *http.Request {
	req := httptest.NewRequest(http.MethodPost, openssh.InternalAskpassPath, strings.NewReader(
		`{"prompt":"Confirm user presence for key","hint":"none"}`))
	req.Header.Set(openssh.HelperTokenHeader, token)
	return req
}

func assertHelperHTTPRejected(t *testing.T, s *Service, token string) {
	t.Helper()
	req := helperAskpassTestRequest(token)
	dial := httptest.NewRequest(http.MethodGet, openssh.InternalDialPath, nil)
	dial.Header.Set(openssh.HelperTokenHeader, token)
	dial.Header.Set("Connection", "Upgrade")
	dial.Header.Set("Upgrade", "sshmon-bridge")
	for _, request := range []*http.Request{req, dial} {
		res := httptest.NewRecorder()
		s.Handler().ServeHTTP(res, request)
		assertHTTPAPIError(t, res, http.StatusUnauthorized, conn.ErrCodePolicyDenied)
	}
}
