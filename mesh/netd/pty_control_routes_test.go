package netd

import (
	"context"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func TestPTYControlPeerRoutesAndShareIsolation(t *testing.T) {
	f := newSharedPolicyPeers(t)
	now := time.Now().UTC().Truncate(time.Second)
	payload := proto.GrantTicketPayload{
		GrantID: "pty-grant", ShareCodeID: "pty-share", TargetNodeID: f.ownerInfo.ID,
		OwnerUserID: f.ownerInfo.OwnerUserID, GranteeUserID: "policy-grantee",
		AllowHostPTY: true, AllowedPubKeys: []string{f.client.SelfPublicKeyBase64()},
		IssuedAt: now.Unix(), ExpiresAt: now.Add(time.Hour).Unix(),
	}
	signed, err := proto.SignGrantTicket(payload, f.signer)
	if err != nil {
		t.Fatal(err)
	}
	peer := f.ownerInfo
	peer.AllowHostPTY, peer.IsSharedWithMe, peer.GrantID, peer.GrantTicket = true, true, payload.GrantID, signed
	f.client.UpsertPeer(peer)

	// The grant expires long after its short-lived signed ticket.
	expiry := now.Add(24 * time.Hour)
	f.owner.updateState(func(tx *stateTx) {
		tx.SetMyShares([]proto.ShareCodeInfo{{ID: payload.ShareCodeID, NodeID: peer.ID, Note: "QA", ExpiresAt: &expiry}})
	})
	guest := f.owner.resolvePTYCallerIdentity(f.client.SelfPublicKey(), proto.StreamOpenRequest{DeviceName: "iPhone"}, &payload)
	labels := map[string]string{}
	for i := range 32 {
		labels[fmt.Sprintf("workspace.%d", i)] = strings.Repeat("a", 256)
	}
	seed := func(id string, c ptyhost.Caller) {
		t.Helper()
		_, _, err := f.owner.ptyManager.GetOrCreate(id, c, ptyhost.CreateOptions{
			Name: "test", Labels: labels, AttachMode: proto.PTYAttachCreate,
			Starter: func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
				return testkit.NewFakePTYHandle(), nil
			},
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	seed("private", f.owner.localPTYCallerIdentity())
	// The serialized PTY_CTRL list exceeds the stream open header size.
	for i := range 8 {
		seed(fmt.Sprintf("guest-%d", i), guest)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	wire, rejected, err := f.client.OpenPeerStream(ctx, peer.ID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "ninth", ClientInstanceID: "client", AttachMode: proto.PTYAttachCreate,
	})
	if wire != nil {
		wire.Close()
	}
	if err == nil || rejected.ErrorCode != proto.StreamOpenMaxSessions || rejected.DenyReason != "" {
		t.Fatalf("ninth session: response=%+v err=%v", rejected, err)
	}
	handler := f.http.Config.Handler
	query := "?peerNodeId=" + url.QueryEscape(peer.ID)
	var list conn.PTYSessionList
	connControlJSON(t, handler, http.MethodGet, "pty-sessions"+query, nil, http.StatusOK, &list)
	if len(list.Sessions) != 8 {
		t.Fatalf("expected exactly the 8 shared sessions, got %d", len(list.Sessions))
	}
	for _, info := range list.Sessions {
		if info.Opener.Kind != "share" || info.Opener.ShareID != payload.ShareCodeID || info.Opener.ShareLabel != "QA" || info.Opener.DeviceName != "iPhone" || info.Opener.ShareExpiresAt == nil || !info.Opener.ShareExpiresAt.Equal(time.Unix(payload.ExpiresAt, 0)) || !maps.Equal(info.Labels, labels) {
			t.Fatalf("bad shared session opener or labels for %q: %+v", info.PTYSessionID, info.Opener)
		}
	}

	var renamed conn.PTYSessionInfo
	patch := conn.PTYSessionRename{Name: "new name"}
	connControlJSON(t, handler, http.MethodPatch, "pty-sessions/guest-0"+query, patch, http.StatusOK, &renamed)
	if renamed.NameIsDefault || renamed.Name != patch.Name || renamed.PTYSessionID != "guest-0" {
		t.Fatalf("unexpected rename: %q", renamed.Name)
	}
	for _, method := range []string{http.MethodPatch, http.MethodDelete} {
		var api conn.APIError
		var body any
		if method == http.MethodPatch {
			body = patch
		}
		connControlJSON(t, handler, method, "pty-sessions/private"+query, body, http.StatusForbidden, &api)
		if api.Code != conn.ErrCodePolicyDenied || api.Reason != proto.DenyNotPermitted {
			t.Fatalf("bad %s denial: %+v", method, api)
		}
	}
	connControlJSON(t, handler, http.MethodDelete, "pty-sessions/guest-0"+query, nil, http.StatusNoContent, nil)
	if f.owner.ptyManager.Lookup("guest-0") != nil || f.owner.ptyManager.Lookup("private") == nil {
		t.Fatal("unexpected sessions after deletion")
	}
	f.owner.RevokeGrantOrShare("", payload.ShareCodeID)
	if f.owner.ptyManager.ActiveCount() != 1 || f.owner.ptyManager.Lookup("private") == nil {
		t.Fatal("revocation must only remove sessions on the revoked share")
	}
}

func TestPTYControlRejectsInvalidPeerLabels(t *testing.T) {
	host, _, _, _ := newStubPTYHost(1024)
	defer host.CloseAll()
	d := &Daemon{ptyManager: host}
	req := proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "bad-label",
		ClientInstanceID: "client", AttachMode: proto.PTYAttachCreate,
		Labels: map[string]string{"workspace": strings.Repeat("x", 257)},
	}
	if res := readPeerPTYRejectedOpen(t, d, req); res.OK || res.ErrorCode != proto.StreamOpenInvalidRequest {
		t.Fatalf("invalid labels accepted: %+v", res)
	}
}

func TestPTYDetachedBeforeShareDirectoryArrives(t *testing.T) {
	host, _, _, _ := newStubPTYHost(1024)
	defer host.CloseAll()
	service, err := connsvc.New(connsvc.Hooks{PTYHost: host})
	if err != nil {
		t.Fatal(err)
	}
	defer service.Close()
	d := &Daemon{ptyManager: host, Service: service}
	ticket := &proto.GrantTicketPayload{
		GrantID: "grant", ShareCodeID: "share", TargetNodeID: "node", GranteeUserID: "guest",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}
	sess, _, err := host.GetOrCreate("detached", ptyhost.Caller{
		GrantID: ticket.GrantID, ShareID: ticket.ShareCodeID, IsGuest: true, UserID: ticket.GranteeUserID, GrantExpiresAt: ticket.ExpiresAt,
	}, ptyhost.CreateOptions{AttachMode: proto.PTYAttachCreate})
	if err != nil {
		t.Fatal(err)
	}
	d.trackPTYShare(sess, ticket)
	// No stream remains to observe expiration when the directory arrives.
	expired := time.Now().Add(-time.Minute)
	d.updateState(func(tx *stateTx) {
		tx.SetMyShares([]proto.ShareCodeInfo{{ID: "share", NodeID: "node", ExpiresAt: &expired}})
	})
	select {
	case <-sess.Done():
		if host.Lookup(sess.ID()) != nil {
			t.Fatal("expired session remains listed")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("late share snapshot did not end detached PTY")
	}
}
