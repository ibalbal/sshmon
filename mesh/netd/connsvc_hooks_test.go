package netd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

func TestConnPeerStreamError(t *testing.T) {
	for _, tc := range []struct {
		name   string
		err    error
		code   conn.ErrorCode
		reason proto.DenyReason
	}{
		{"remote disallowed stream", &quic.StreamError{ErrorCode: 0x1401, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyNotPermitted},
		{"remote revoked stream", &quic.StreamError{ErrorCode: 0x1402, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyRevoked},
		{"remote expired stream", &quic.StreamError{ErrorCode: 0x1403, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyExpired},
		{"remote device removed stream", &quic.StreamError{ErrorCode: 0x1404, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyDeviceRemoved},
		{"remote unidentified stream", &quic.StreamError{ErrorCode: 0x1405, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyUnidentified},
		{"remote connection unidentified", &quic.ApplicationError{ErrorCode: 0x1405, Remote: true}, conn.ErrCodePolicyDenied, proto.DenyUnidentified},
		{"local directory removed device", &quic.ApplicationError{ErrorCode: 0x1404}, conn.ErrCodePolicyDenied, proto.DenyDeviceRemoved},
		{"local stream reset", &quic.StreamError{ErrorCode: 0x1402}, conn.ErrCodeRouteUnavailable, ""},
		{"unexpected connection code", &quic.ApplicationError{ErrorCode: 0x1402, Remote: true}, conn.ErrCodeRouteUnavailable, ""},
		{"typed denial", &proto.PeerDenial{DenyReason: proto.DenyExpired}, conn.ErrCodePolicyDenied, proto.DenyExpired},
		{"unknown reason", proto.PeerDenial{DenyReason: "futureValue"}, conn.ErrCodePolicyDenied, proto.DenyNotPermitted},
		{"invalid peer PTY header", peerStreamResponseError(proto.StreamOpenResponse{ErrorCode: proto.StreamOpenInvalidRequest}), conn.ErrCodeInvalidRequest, ""},
		{"missing peer PTY session", peerStreamResponseError(proto.StreamOpenResponse{ErrorCode: proto.StreamOpenSessionNotFound}), conn.ErrCodeSessionNotFound, ""},
		{"operational open failure", peerStreamOpenRejection("backend setup failed"), conn.ErrCodeInternal, ""},
		{"shutdown reset", &quic.StreamError{ErrorCode: 0, Remote: true}, conn.ErrCodeRouteUnavailable, ""},
		{"closed connection", io.EOF, conn.ErrCodeRouteUnavailable, ""},
		{"cancelled", context.Canceled, conn.ErrCodeCancelled, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var got conn.APIError
			err := connPeerStreamError(fmt.Errorf("peer stream: %w", tc.err), peerGrantRef{})
			if !errors.As(err, &got) || got.Code != tc.code || got.Retryable != tc.code.Retryable() || got.Reason != tc.reason {
				t.Fatalf("got %#v, want %s (retryable=%t, reason=%q)", err, tc.code, tc.code.Retryable(), tc.reason)
			}
			if got.Code == conn.ErrCodePolicyDenied && got.Stage != conn.StageRoute {
				t.Fatalf("error stage = %q, want %q", got.Stage, conn.StageRoute)
			}
		})
	}
}

func TestConnPeerStreamDenialDetailUsesExactGrant(t *testing.T) {
	expires, revoked := time.Now().UTC().Add(-time.Hour), time.Now().UTC().Add(-2*time.Hour)
	d := &Daemon{receivedGrants: []proto.ShareGrantInfo{
		{ID: "other", NodeID: "host", ExpiresAt: &revoked, RevokedAt: &expires},
		{ID: "selected", NodeID: "host", ExpiresAt: &expires, RevokedAt: &revoked},
	}}
	grant := peerGrantRef{daemon: d, grantID: "selected"}
	expired := conn.ToAPIError(connPeerStreamError(&quic.StreamError{ErrorCode: 0x1403, Remote: true}, grant), "")
	if expired.Detail == nil || expired.Detail.ExpiresAt == nil || !expired.Detail.ExpiresAt.Equal(expires) || expired.Detail.RevokedAt != nil {
		t.Fatalf("expired API error = %+v (detail %+v)", expired, expired.Detail)
	}
	revokedAPI := conn.ToAPIError(connPeerStreamError(&quic.StreamError{ErrorCode: 0x1402, Remote: true}, grant), "")
	if revokedAPI.Detail == nil || revokedAPI.Detail.RevokedAt == nil || !revokedAPI.Detail.RevokedAt.Equal(revoked) || revokedAPI.Detail.ExpiresAt != nil {
		t.Fatalf("revoked API error = %+v (detail %+v)", revokedAPI, revokedAPI.Detail)
	}
	missing := conn.ToAPIError(connPeerStreamError(&quic.StreamError{ErrorCode: 0x1402, Remote: true}, peerGrantRef{daemon: d, grantID: "missing"}), "")
	if missing.Reason != proto.DenyRevoked || missing.Detail != nil {
		t.Fatalf("unknown revocation time = %+v (detail %+v)", missing, missing.Detail)
	}
}

func TestConnectionServiceUsesControlAuthAndSharedPreferences(t *testing.T) {
	d := &Daemon{cfg: Config{StateDir: t.TempDir()}, controlToken: "test-control-token"}
	if err := d.startConnectionService(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Service.Close)

	handler := d.controlTokenMiddleware(d.ControlHandler())
	request := func(method, path, body, token string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, "/v1/conn/"+path, strings.NewReader(body))
		req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
		req.Header.Set(controlTokenHeader, token)
		res := httptest.NewRecorder()
		handler.ServeHTTP(res, req)
		return res
	}

	res := request(http.MethodGet, "events", "", "")
	var api conn.APIError
	if err := json.Unmarshal(res.Body.Bytes(), &api); err != nil || res.Code != http.StatusUnauthorized ||
		api.Code != conn.ErrCodePolicyDenied || api.Retryable {
		t.Fatalf("tokenless events: %d %s, decode error: %v", res.Code, res.Body, err)
	}

	res = request(http.MethodPut, "preferences", `{"bypassTUN":false,"perHost":{"host":"on"}}`, d.controlToken)
	if res.Code != http.StatusOK {
		t.Fatalf("authenticated preference update: %d %s", res.Code, res.Body)
	}
	res = request(http.MethodPost, "plan", `{"serverId":"host","host":"192.0.2.10","port":22,"username":"example"}`, d.controlToken)
	var plan conn.RoutePlan
	if err := json.Unmarshal(res.Body.Bytes(), &plan); err != nil || res.Code != http.StatusOK ||
		len(plan.Candidates) == 0 || plan.Candidates[0].BypassTUN != platformCaps().BypassTUN {
		t.Fatalf("plan did not use persisted per-host preference: %d %s, %v", res.Code, res.Body, err)
	}
}

func TestConnectionServiceDelegatesOnlyHelperPaths(t *testing.T) {
	d := &Daemon{controlToken: "control"}
	handler := d.controlTokenMiddleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	for path, want := range map[string]int{
		openssh.InternalAskpassPath:    http.StatusNoContent,
		openssh.InternalDialPath:       http.StatusNoContent,
		"/v1/conn/internal":            http.StatusUnauthorized,
		"/v1/conn/internal/":           http.StatusUnauthorized,
		"/v1/conn/internal/unknown":    http.StatusUnauthorized,
		openssh.InternalDialPath + "/": http.StatusUnauthorized,
		"/v1/conn/internal/./dial":     http.StatusUnauthorized,
		"/v1/conn/internal/%64ial":     http.StatusUnauthorized,
		"/v1/conn/internal//dial":      http.StatusUnauthorized,
		"/v1/conn/events":              http.StatusUnauthorized,
		"/v1/status":                   http.StatusUnauthorized,
	} {
		r := httptest.NewRequest(http.MethodGet, path, nil)
		r.Header.Set(openssh.HelperTokenHeader, "helper")
		res := httptest.NewRecorder()
		handler.ServeHTTP(res, r)
		if res.Code != want {
			t.Errorf("%s with only helper credential: HTTP %d, want %d", path, res.Code, want)
		}

		r.Header.Del(openssh.HelperTokenHeader)
		r.Header.Set(controlTokenHeader, d.controlToken)
		res = httptest.NewRecorder()
		handler.ServeHTTP(res, r)
		if res.Code != http.StatusNoContent {
			t.Errorf("%s with control credential: HTTP %d, want %d", path, res.Code, http.StatusNoContent)
		}
	}
}
