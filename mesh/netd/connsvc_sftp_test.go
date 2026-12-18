package netd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/pkg/sftp"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestConnPeerSFTPTicketFileOperationsAndHalfClose(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)
	server := httptest.NewServer(peerA.ControlHandler())
	t.Cleanup(server.Close)
	request := conn.TicketRequest{
		Kind:   conn.StreamKindSFTP,
		Target: conn.ConnectionTarget{PeerNodeID: peerB.SelfNodeID(), PeerService: proto.PeerServicePeer},
	}

	states := openPeerTicketEvents(t, server)
	denied, ticket := openPeerTicketWire(t, server, request)
	assertPeerTicketRejected(t, denied)
	assertPeerTicketDenial(t, states, ticket.SessionID, proto.DenyNotPermitted, nil)

	allowPeerSFTP(t, peerB)
	stream, _ := openPeerTicketWire(t, server, request)
	client, err := sftp.NewClientPipe(stream, stream)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.Close(); _ = client.Close() })
	testSFTPTicketFiles(t, client, func() {
		peerID := peerB.SelfNodeID()
		peerA.connMu.Lock()
		dropped := peerA.activeConns[peerID]
		delete(peerA.activeConns, peerID)
		peerA.connMu.Unlock()
		if dropped == nil {
			t.Fatal("no active SFTP QUIC connection to drop")
		}
		dropped.closeGracefully()
	})
	if err := client.Close(); err != nil {
		t.Fatal(err)
	}

	half, _ := openPeerTicketWire(t, server, request)
	initPacket := []byte{0, 0, 0, 5, 1, 0, 0, 0, 3}
	if _, err := half.Write(initPacket); err != nil {
		t.Fatal(err)
	}
	if err := half.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	reply, err := io.ReadAll(half)
	if err != nil || len(reply) < 9 || int(binary.BigEndian.Uint32(reply)) != len(reply)-4 ||
		reply[4] != 2 || binary.BigEndian.Uint32(reply[5:]) != 3 {
		t.Fatalf("read complete SFTP VERSION after client FIN: %x, %v", reply, err)
	}
}

func TestConnPeerSFTPTicketSharePolicyAndRevocation(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	allowPeerSFTP(t, peerB)
	pub, signer, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	peerA.SetServerPublicKey(pub)
	peerB.SetServerPublicKey(pub)
	peerA.SetOwnerUserForTest(proto.UserInfo{ID: "sftp-grantee", Role: proto.RoleUser})
	peerB.SetOwnerUserForTest(proto.UserInfo{ID: "sftp-owner", Role: proto.RoleUser})
	setGrant := func(id string, allow bool) {
		t.Helper()
		signed, err := proto.SignGrantTicket(proto.GrantTicketPayload{
			GrantID: id, ShareCodeID: id, TargetNodeID: peerB.SelfNodeID(),
			OwnerUserID: "sftp-owner", GranteeUserID: "sftp-grantee",
			AllowedPubKeys:   []string{peerA.SelfPublicKeyBase64()},
			AllowHostMetrics: true, AllowHostPTY: allow,
			IssuedAt: time.Now().Unix(), ExpiresAt: time.Now().Add(time.Hour).Unix(),
		}, signer)
		if err != nil {
			t.Fatal(err)
		}
		peerA.UpsertPeer(proto.NodeInfo{
			ID: peerB.SelfNodeID(), OwnerUserID: "sftp-owner", PublicKey: peerB.SelfPublicKeyBase64(),
			Online: true, NATType: proto.NATEasyCone, IsSharedWithMe: true,
			GrantID: id, GrantTicket: signed, AllowHostPTY: allow,
			Endpoints: []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
		})
	}

	server := httptest.NewServer(peerA.ControlHandler())
	t.Cleanup(server.Close)
	states := openPeerTicketEvents(t, server)
	request := conn.TicketRequest{
		Kind:   conn.StreamKindSFTP,
		Target: conn.ConnectionTarget{PeerNodeID: peerB.SelfNodeID(), PeerService: proto.PeerServicePeer},
	}
	setGrant("sftp-denied", false)
	denied, ticket := openPeerTicketWire(t, server, request)
	assertPeerTicketRejected(t, denied)
	assertPeerTicketDenial(t, states, ticket.SessionID, proto.DenyNotPermitted, nil)

	setGrant("sftp-live", true)
	request.Target.PeerService, request.Target.Username = proto.PeerServiceHostSSH, "fixture"
	live, ticket := openPeerTicketWire(t, server, request)
	client, err := sftp.NewClientPipe(live, live)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = live.Close(); _ = client.Close() })
	if _, err := client.Getwd(); err != nil {
		t.Fatal(err)
	}
	revokedAt := time.Now().UTC().Truncate(time.Second)
	notice := proto.SignalEnvelope{Type: "grant_revoked", GrantID: "sftp-live", Timestamp: revokedAt.Unix()}
	// Both participants receive the authorization-service notice. The stream remains open
	// until the owner sends the typed QUIC reset.
	peerA.processSignalEnvelope(notice)
	deadline := time.Now().Add(3 * time.Second)
	peerB.processSignalEnvelope(notice)
	// The SFTP client owns reads on this wire. It must observe remote EOF
	// without another SFTP request or local close.
	eof := make(chan error, 1)
	go func() { eof <- client.Wait() }()
	select {
	case err := <-eof:
		if err != io.EOF {
			t.Fatalf("SFTP client after revocation = %v, want EOF", err)
		}
	case <-time.After(time.Until(deadline)):
		t.Fatal("SFTP client did not see EOF within 3 seconds of revocation")
	}
	assertPeerTicketDenial(t, states, ticket.SessionID, proto.DenyRevoked, &revokedAt)
}

func allowPeerSFTP(t *testing.T, peer *Daemon) {
	t.Helper()
	if err := peer.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostMetrics: true, AllowHostPTY: true}); err != nil {
		t.Fatal(err)
	}
}

func testSFTPTicketFiles(t *testing.T, client *sftp.Client, disconnect func()) {
	t.Helper()
	dir := filepath.ToSlash(filepath.Join(shortTempDir(t, "sm-sftp-ticket-"), "中文目录"))
	if runtime.GOOS == "windows" {
		dir = "/" + dir
	}
	if err := client.Mkdir(dir); err != nil {
		t.Fatal(err)
	}
	file, err := client.Create(dir + "/payload.bin")
	if err != nil {
		t.Fatal(err)
	}
	payload := make([]byte, 96*1024)
	for i := range payload {
		payload[i] = byte(i)
	}
	if n, err := file.Write(payload); err != nil || n != len(payload) {
		t.Fatalf("write SFTP binary: %d bytes, %v", n, err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	entries, err := client.ReadDir(dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != "payload.bin" || entries[0].Size() != int64(len(payload)) {
		t.Fatalf("list SFTP directory: %v, %v", entries, err)
	}
	renamed := dir + "/renamed.bin"
	if err := client.Rename(dir+"/payload.bin", renamed); err != nil {
		t.Fatal(err)
	}
	file, err = client.Open(renamed)
	if err != nil {
		t.Fatal(err)
	}
	// The existing server file handle must still work after the QUIC leg drops.
	disconnect()
	got, err := io.ReadAll(file)
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("read SFTP binary: %d bytes, %v", len(got), err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	if err := client.Remove(renamed); err != nil {
		t.Fatal(err)
	}
	if err := client.RemoveDirectory(dir); err != nil {
		t.Fatal(err)
	}
}

type peerTicketWire struct {
	*net.TCPConn
	reader *bufio.Reader
}

func (s *peerTicketWire) Read(p []byte) (int, error) { return s.reader.Read(p) }

func openPeerTicketWire(t *testing.T, server *httptest.Server, request conn.TicketRequest) (*peerTicketWire, conn.TicketResponse) {
	t.Helper()
	var ticket conn.TicketResponse
	connControlJSON(t, server.Config.Handler, http.MethodPost, "ticket", request, http.StatusOK, &ticket)
	raw, err := net.DialTimeout("tcp", server.Listener.Addr().String(), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = raw.Close() })
	if err := raw.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	path := "/v1/conn/stream/" + string(request.Kind) + "?ticket=" + url.QueryEscape(ticket.Ticket)
	if _, err := fmt.Fprintf(raw, "GET %s HTTP/1.1\r\nHost: localhost\r\nAirTTY-Protocol: %s\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\n\r\n", path, proto.ControlProtocolVersion); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(raw)
	response, err := http.ReadResponse(reader, nil)
	if err != nil || response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("%s stream upgrade: %v, %v", request.Kind, response, err)
	}
	return &peerTicketWire{raw.(*net.TCPConn), reader}, ticket
}

func openPeerTicketEvents(t *testing.T, server *httptest.Server) *bufio.Scanner {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/v1/conn/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	response, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = response.Body.Close() })
	if response.StatusCode != http.StatusOK {
		t.Fatalf("peer ticket events HTTP %d", response.StatusCode)
	}
	return bufio.NewScanner(response.Body)
}

func assertPeerTicketRejected(t *testing.T, wire *peerTicketWire) {
	t.Helper()
	if err := wire.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if n, err := wire.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("denied peer ticket read = %d, %v, want EOF", n, err)
	}
}

func assertPeerTicketDenial(t *testing.T, states *bufio.Scanner, id string, reason proto.DenyReason, timestamp *time.Time) conn.APIError {
	t.Helper()
	var failure *conn.APIError
	for states.Scan() {
		raw, ok := strings.CutPrefix(states.Text(), "data: ")
		if !ok {
			continue
		}
		var state conn.StateEvent
		if err := json.Unmarshal([]byte(raw), &state); err != nil {
			t.Fatal(err)
		}
		if state.SessionID != id || state.State == "" {
			continue
		}
		switch state.State {
		case conn.SessionStateConnecting, conn.SessionStateConnected:
			if failure != nil {
				t.Fatalf("state after failure: %+v", state)
			}
		case conn.SessionStateFailed:
			if failure != nil || state.Error == nil || state.Error.Code != conn.ErrCodePolicyDenied ||
				state.Error.Retryable || state.Error.Stage != conn.StageRoute || state.Error.Reason != reason {
				t.Fatalf("failure = %+v (%+v), want terminal policyDenied/%s at route stage", state, state.Error, reason)
			}
			if timestamp != nil {
				var got *time.Time
				if state.Error.Detail != nil {
					switch reason {
					case proto.DenyRevoked:
						got = state.Error.Detail.RevokedAt
					case proto.DenyExpired:
						got = state.Error.Detail.ExpiresAt
					}
				}
				if got == nil || !got.Equal(*timestamp) {
					t.Fatalf("%s detail = %+v, want %s", reason, state.Error.Detail, timestamp)
				}
			}
			failure = state.Error
		case conn.SessionStateClosed:
			if failure == nil {
				t.Fatalf("peer session %s closed before failed(policyDenied)", id)
			}
			return *failure
		default:
			t.Fatalf("peer denial produced unexpected state %+v", state)
		}
	}
	t.Fatalf("peer session %s missing failed/closed states: %v", id, states.Err())
	return conn.APIError{}
}
