package netd

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestConnPeerMonitorGrantExpiry(t *testing.T) {
	t.Run("opening", func(t *testing.T) {
		f := newSharedPolicyPeers(t)
		grant := f.useGrant(t, "opening-expired")
		expiry := time.Now().UTC().Add(-time.Minute).Truncate(time.Millisecond)
		grant.ExpiresAt = &expiry
		f.owner.syncGivenGrants(grant.NodeID, []proto.ShareGrantInfo{grant})
		states := openPeerTicketEvents(t, f.http)
		wire, ticket := openPeerTicketWire(t, f.http, f.request)
		failure := readMonitorTicketFailure(t, wire, bufio.NewReader(wire), time.Now().Add(3*time.Second), false)
		assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyExpired, &expiry)
	})
	t.Run("active", func(t *testing.T) {
		f := newSharedPolicyPeers(t)
		grant := f.useGrant(t, "active-expiry")
		states := openPeerTicketEvents(t, f.http)
		wire, ticket := openPeerTicketWire(t, f.http, f.request)
		reader := bufio.NewReader(wire)
		readPolicyTestMetricAfter(t, reader, -1)

		// Discover the real grant expiry from the existing directory after the
		// stream has opened. The signed ticket still has an hour of validity.
		expiry := time.Now().UTC().Add(300 * time.Millisecond).Truncate(time.Millisecond)
		grant.ExpiresAt = &expiry
		f.client.stateMu.Lock()
		f.client.receivedGrants = []proto.ShareGrantInfo{grant}
		f.client.stateMu.Unlock()
		f.owner.syncGivenGrants(grant.NodeID, []proto.ShareGrantInfo{grant})
		failure := readMonitorTicketFailure(t, wire, reader, expiry.Add(3*time.Second), true)
		assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyExpired, &expiry)
	})
}

func TestConnPeerMonitorGrantRevocationIsolatesSameQUICConnection(t *testing.T) {
	f := newSharedPolicyPeers(t)
	revoked := f.useGrant(t, "revoked")
	states := openPeerTicketEvents(t, f.http)
	affected, ticket := openPeerTicketWire(t, f.http, f.request)
	affectedReader := bufio.NewReader(affected)
	readPolicyTestMetricAfter(t, affectedReader, -1)
	sharedConn := activePolicyTestPeerConn(t, f.client, revoked.NodeID)

	f.useGrant(t, "unrelated")
	survivor, _ := openPeerTicketWire(t, f.http, f.request)
	survivorReader := bufio.NewReader(survivor)
	before := readPolicyTestMetricAfter(t, survivorReader, -1)
	if got := activePolicyTestPeerConn(t, f.client, revoked.NodeID); got != sharedConn || sharedConn.activeStreams.Load() < 2 {
		t.Fatal("the two differently authorized streams must share a QUIC connection")
	}

	revokedAt := time.Now().UTC().Truncate(time.Second)
	notice := proto.SignalEnvelope{Type: "grant_revoked", GrantID: revoked.ID, Timestamp: revokedAt.Unix()}
	f.client.processSignalEnvelope(notice)
	deadline := time.Now().Add(3 * time.Second)
	f.owner.processSignalEnvelope(notice)
	failure := readMonitorTicketFailure(t, affected, affectedReader, deadline, true)
	assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyRevoked, &revokedAt)

	if err := survivor.SetReadDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	after := readPolicyTestMetricAfter(t, survivorReader, before.Sequence)
	if after.BootID != before.BootID ||
		activePolicyTestPeerConn(t, f.client, revoked.NodeID) != sharedConn || sharedConn.conn.Context().Err() != nil {
		t.Fatalf("unrelated grant stream lost its connection or metrics continuity: boot IDs %q -> %q, sequences %d -> %d",
			before.BootID, after.BootID, before.Sequence, after.Sequence)
	}
}

func TestConnPeerMonitorDeviceRemoval(t *testing.T) {
	client, owner, _, _ := newTestPeerPair(t, 100*time.Millisecond)
	connectSameAccountPair(t, client, owner)
	allowPeerSFTP(t, owner)
	server := newPolicyTestHTTP(t, client)
	states := openPeerTicketEvents(t, server)
	request := peerMonitorTicket(owner.SelfNodeID())
	wire, ticket := openPeerTicketWire(t, server, request)
	reader := bufio.NewReader(wire)
	readPolicyTestMetricAfter(t, reader, -1)
	deadline := time.Now().Add(3 * time.Second)
	owner.RemovePeerLocal(client.SelfNodeID())
	failure := readMonitorTicketFailure(t, wire, reader, deadline, true)
	assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyDeviceRemoved, nil)

	denied, next := openPeerTicketWire(t, server, request)
	failure = readMonitorTicketFailure(t, denied, bufio.NewReader(denied), time.Now().Add(3*time.Second), false)
	assertMonitorTicketDenial(t, failure, states, next.SessionID, proto.DenyDeviceRemoved, nil)
}

func TestConnPeerMonitorUnidentifiedCaller(t *testing.T) {
	f := newSharedPolicyPeers(t)
	// The owner admits a valid Ed25519 TLS certificate to allow grant-based access.
	// The caller is absent from the owner's directory and sends no grant ticket.
	f.client.UpsertPeer(f.ownerInfo)
	states := openPeerTicketEvents(t, f.http)
	wire, ticket := openPeerTicketWire(t, f.http, f.request)
	failure := readMonitorTicketFailure(t, wire, bufio.NewReader(wire), time.Now().Add(3*time.Second), false)
	assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyUnidentified, nil)
}

func TestConnPeerMonitorUnknownWireDenial(t *testing.T) {
	client, _, _, _ := newTestPeerPair(t, time.Second)
	peerID, endpoint, pub := startUnknownDenialPeer(t)
	client.UpsertPeer(proto.NodeInfo{
		ID: peerID, PublicKey: encodeBase64Std(pub), Online: true, AllowHostMetrics: true,
		Endpoints: []proto.CandidateEndpoint{{Addr: endpoint, Kind: "lan"}},
	})
	server := newPolicyTestHTTP(t, client)
	states := openPeerTicketEvents(t, server)
	wire, ticket := openPeerTicketWire(t, server, peerMonitorTicket(peerID))
	failure := readMonitorTicketFailure(t, wire, bufio.NewReader(wire), time.Now().Add(3*time.Second), false)
	assertMonitorTicketDenial(t, failure, states, ticket.SessionID, proto.DenyNotPermitted, nil)
}

func TestConnPeerPolicyDenialHTTPErrorBody(t *testing.T) {
	f := newSharedPolicyPeers(t)
	if err := f.owner.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostSSH: true}); err != nil {
		t.Fatal(err)
	}
	f.ownerInfo.AllowHostSSH = true
	grant := f.useGrant(t, "host-ssh-expired")
	expiry := time.Now().UTC().Add(-time.Minute).Truncate(time.Millisecond)
	grant.ExpiresAt = &expiry
	f.owner.syncGivenGrants(grant.NodeID, []proto.ShareGrantInfo{grant})

	var api conn.APIError
	declareHostSSHClient(t, f.http.Config.Handler)
	connControlJSONWithHeader(t, f.http.Config.Handler, http.MethodPost, "test", conn.TestRequest{
		Target:    conn.ConnectionTarget{ServerID: "hostssh", PeerNodeID: grant.NodeID, PeerService: proto.PeerServiceHostSSH, Username: "fixture", CredentialRevision: hostSSHRevision},
		RequestID: "policy-probe",
	}, hostSSHHeaders(), http.StatusForbidden, &api)
	if api.Code != conn.ErrCodePolicyDenied || api.Retryable || api.Stage != conn.StageRoute ||
		api.Reason != proto.DenyExpired || api.Detail == nil || api.Detail.ExpiresAt == nil || !api.Detail.ExpiresAt.Equal(expiry) {
		t.Fatalf("HTTP policy failure = %+v, want non-retryable policyDenied/expired at %s", api, expiry)
	}
}

func startUnknownDenialPeer(t *testing.T) (string, string, ed25519.PublicKey) {
	t.Helper()
	id := "future-denial-peer"
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := BuildNodeTLSCertificate(priv, id)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := quic.ListenAddr("127.0.0.1:0", BuildServerTLSConfig(cert, nil), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	t.Cleanup(cancel)
	go func() {
		peer, err := listener.Accept(ctx)
		if err != nil {
			return
		}
		defer peer.CloseWithError(0, "fixture done")
		stream, err := peer.AcceptStream(ctx)
		if err != nil {
			return
		}
		reader := bufio.NewReader(stream)
		var request proto.StreamOpenRequest
		if frame.ReadJSONLine(reader, frame.MaxHeaderLine, &request) == nil && request.Kind == proto.StreamPeerMetrics {
			// Encode the value explicitly so a typed encoder cannot normalize it first.
			_, _ = io.WriteString(stream, "{\"ok\":false,\"denyReason\":\"futureReason\"}\n")
		}
		_ = stream.Close()
		<-ctx.Done()
	}()
	return id, listener.Addr().String(), pub
}

type sharedPolicyPeers struct {
	client, owner *Daemon
	http          *httptest.Server
	request       conn.TicketRequest
	ownerInfo     proto.NodeInfo
	signer        ed25519.PrivateKey
}

func newSharedPolicyPeers(t *testing.T) sharedPolicyPeers {
	t.Helper()
	client, owner, _, _ := newTestPeerPair(t, 100*time.Millisecond)
	allowPeerSFTP(t, owner)
	client.SetOwnerUserForTest(proto.UserInfo{ID: "policy-grantee", Role: proto.RoleUser})
	owner.SetOwnerUserForTest(proto.UserInfo{ID: "policy-owner", Role: proto.RoleUser})
	pub, signer, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	client.SetServerPublicKey(pub)
	owner.SetServerPublicKey(pub)
	ownerInfo := proto.NodeInfo{
		ID: owner.SelfNodeID(), OwnerUserID: "policy-owner", PublicKey: owner.SelfPublicKeyBase64(),
		Online: true, NATType: proto.NATEasyCone, AllowHostMetrics: true,
		Endpoints: []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", owner.UDPPort()), Kind: "lan"}},
	}
	return sharedPolicyPeers{client, owner, newPolicyTestHTTP(t, client), peerMonitorTicket(ownerInfo.ID), ownerInfo, signer}
}

func (f sharedPolicyPeers) useGrant(t *testing.T, id string) proto.ShareGrantInfo {
	t.Helper()
	now := time.Now().UTC()
	grant := proto.ShareGrantInfo{
		ID: id, ShareCodeID: "share-" + id, NodeID: f.ownerInfo.ID,
		OwnerUserID: f.ownerInfo.OwnerUserID, GranteeUserID: "policy-grantee", AllowHostMetrics: true,
		CreatedAt: now,
	}
	signed, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID: grant.ID, ShareCodeID: grant.ShareCodeID, TargetNodeID: grant.NodeID,
		OwnerUserID: grant.OwnerUserID, GranteeUserID: grant.GranteeUserID,
		AllowHostMetrics: true, AllowHostSSH: f.ownerInfo.AllowHostSSH,
		AllowedPubKeys: []string{f.client.SelfPublicKeyBase64()},
		IssuedAt:       now.Unix(), ExpiresAt: now.Add(time.Hour).Unix(),
	}, f.signer)
	if err != nil {
		t.Fatal(err)
	}
	peer := f.ownerInfo
	peer.IsSharedWithMe, peer.GrantID, peer.GrantTicket = true, id, signed
	f.client.UpsertPeer(peer)
	return grant
}

func newPolicyTestHTTP(t *testing.T, client *Daemon) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(client.ControlHandler())
	t.Cleanup(server.Close)
	return server
}

func peerMonitorTicket(id string) conn.TicketRequest {
	return conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: conn.ConnectionTarget{PeerNodeID: id, PeerService: proto.PeerServicePeer},
	}
}

func readMonitorTicketFailure(t *testing.T, wire *peerTicketWire, reader *bufio.Reader, deadline time.Time, allowOutput bool) conn.APIError {
	t.Helper()
	if err := wire.SetReadDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatalf("peer monitor closed before its error line: %v", err)
		}
		data, ok := strings.CutPrefix(line, conn.MonitorLinePrefix)
		var terminal conn.MonitorErrorMessage
		if !ok || json.Unmarshal([]byte(data), &terminal) != nil {
			t.Fatalf("invalid SM2 line: %q", line)
		}
		if terminal.Kind == conn.MonitorKindError {
			if _, err := reader.ReadByte(); err != io.EOF {
				t.Fatalf("expected EOF after peer monitor error, got %v", err)
			}
			return terminal.Error
		}
		if !allowOutput {
			t.Fatalf("expected peer monitor startup error, got %q", line)
		}
	}
}

func assertMonitorTicketDenial(t *testing.T, wire conn.APIError, states *bufio.Scanner, id string, reason proto.DenyReason, timestamp *time.Time) {
	t.Helper()
	if sse := assertPeerTicketDenial(t, states, id, reason, timestamp); !reflect.DeepEqual(wire, sse) {
		t.Fatalf("peer monitor denial: stream=%+v SSE=%+v", wire, sse)
	}
}

func readPolicyTestMetricAfter(t *testing.T, reader *bufio.Reader, sequence int64) SM2RawFrame {
	t.Helper()
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatalf("read active peer metrics: %v", err)
		}
		data, ok := strings.CutPrefix(line, "SM2\t")
		var metric SM2RawFrame
		if !ok || json.Unmarshal([]byte(data), &metric) != nil {
			t.Fatalf("expected SM2 metrics line, got %q", line)
		}
		if metric.Kind == conn.MonitorKindRoute {
			if sequence >= 0 {
				t.Fatal("unrelated monitor received a route change after revocation")
			}
			continue
		}
		if metric.BootID == "" {
			t.Fatalf("missing metrics boot ID in frame %q", metric.Kind)
		}
		// One sample contains several SM2 metrics with the same sequence.
		if metric.Sequence > sequence {
			return metric
		}
	}
}

func activePolicyTestPeerConn(t *testing.T, client *Daemon, ownerID string) *peerConnEntry {
	t.Helper()
	client.connMu.Lock()
	defer client.connMu.Unlock()
	entry := client.activeConns[ownerID]
	if entry == nil {
		t.Fatalf("missing active QUIC connection for %s", ownerID)
	}
	return entry
}
