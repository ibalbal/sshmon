package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPeerSFTPFailurePublishedBeforeDescriptorCloses(t *testing.T) {
	const peerID = "sftp-peer"
	read, remote := io.Pipe()
	defer remote.Close()
	defer read.Close()
	denied := conn.APIError{
		Code: conn.ErrCodePolicyDenied, Message: "peer stream denied: revoked",
		Stage: conn.StageRoute, Reason: proto.DenyRevoked,
	}
	s := newHTTPContractService(t, Hooks{
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Online: true, Direct: true, SupportsPeerPTY: true}, id == peerID
		},
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return sftpFailurePeer{read}, proto.StreamOpenResponse{OK: true, RouteKind: proto.RouteMeshDirect}, nil
		},
	})
	eventsServer := httptest.NewServer(s.Handler())
	defer eventsServer.Close()
	events := openEventTestStream(t, eventsServer)
	defer events.close()
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindSFTP, Target: conn.ConnectionTarget{PeerNodeID: peerID, PeerService: proto.PeerServicePeer},
	})
	client := openObservedSFTPWire(t, s, issued.Ticket, func() conn.StateEvent {
		return queuedSFTPFailure(s.events, issued.SessionID)
	})

	// Read a byte before revocation to ensure the relay was actually running.
	go func() { _, _ = io.WriteString(remote, "x") }()
	sample := make([]byte, 1)
	if _, err := io.ReadFull(client.reader, sample); err != nil || string(sample) != "x" {
		t.Fatalf("SFTP relay sample = %q, %v", sample, err)
	}
	if err := remote.CloseWithError(denied); err != nil {
		t.Fatal(err)
	}
	if _, err := client.reader.ReadByte(); err != io.EOF {
		t.Fatalf("SFTP descriptor after revocation = %v, want EOF", err)
	}
	got := <-client.terminalAtClose
	if got.Error == nil || *got.Error != denied {
		t.Fatalf("queued SSE failure at descriptor close = %+v, want %v", got, denied)
	}
}

type sftpFailurePeer struct{ *io.PipeReader }

func (sftpFailurePeer) Write(p []byte) (int, error) { return len(p), nil }
func (sftpFailurePeer) CloseWrite() error           { return nil }

type observedSFTPClose struct {
	net.Conn
	once    sync.Once
	observe func()
}

func (s *observedSFTPClose) Close() error {
	s.once.Do(s.observe)
	return s.Conn.Close()
}

func (s *observedSFTPClose) CloseWrite() error { return s.Close() }

type observedSFTPWire struct {
	reader          *bufio.Reader
	terminalAtClose <-chan conn.StateEvent
}

func openObservedSFTPWire(t *testing.T, s *Service, ticket string, snapshot func() conn.StateEvent) observedSFTPWire {
	t.Helper()
	server, client := net.Pipe()
	t.Cleanup(func() { _ = client.Close(); _ = server.Close() })
	if err := client.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	observed := make(chan conn.StateEvent, 1)
	wire := &observedSFTPClose{Conn: server, observe: func() { observed <- snapshot() }}
	req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/sftp?ticket="+ticket, nil)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	go s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), wire}, req)
	reader := bufio.NewReader(client)
	response, err := http.ReadResponse(reader, req)
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("stream upgrade: %s", response.Status)
	}
	return observedSFTPWire{reader, observed}
}

func queuedSFTPFailure(h *eventHub, id string) conn.StateEvent {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, event := range h.replay {
		if event.kind != conn.SSEEventState {
			continue
		}
		var state conn.StateEvent
		if json.Unmarshal(event.data, &state) == nil && state.SessionID == id &&
			state.State == conn.SessionStateFailed {
			return state
		}
	}
	return conn.StateEvent{}
}

func TestMeshHostSSHSFTPHalfCloseKeepsReply(t *testing.T) {
	// SFTP v3 INIT and VERSION packets with no extensions.
	initPacket := []byte{0, 0, 0, 5, 1, 0, 0, 0, 3}
	versionPacket := []byte{0, 0, 0, 5, 2, 0, 0, 0, 3}
	addr, key, _ := startAuxiliarySSHServerWithHandler(t, func(ch ssh.Channel, requests <-chan *ssh.Request) {
		defer ch.Close()
		for req := range requests {
			var subsystem struct{ Name string }
			if req.Type != "subsystem" || ssh.Unmarshal(req.Payload, &subsystem) != nil || subsystem.Name != "sftp" {
				_ = req.Reply(false, nil)
				continue
			}
			_ = req.Reply(true, nil)
			// The reply is sent only after the client's EOF reaches the subsystem.
			got, err := io.ReadAll(ch)
			if err == nil && bytes.Equal(got, initPacket) {
				_, _ = ch.Write(versionPacket)
			}
			return
		}
	})

	const peerID = "sftp-peer"
	s := newHTTPContractService(t, Hooks{
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Online: true, Direct: true, Relay: true}, id == peerID
		},
		DialPeerHostSSH: func(ctx context.Context, id string) (net.Conn, error) {
			if id != peerID {
				return nil, fmt.Errorf("unexpected SFTP peer %q", id)
			}
			var d net.Dialer
			raw, err := d.DialContext(ctx, "tcp", addr)
			if err != nil {
				return nil, err
			}
			return sftpRelayTransport{raw}, nil
		},
	})
	if err := s.trust.Accept(sshcore.HostSSHKnownHostAlias(peerID), 22, key, false); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindSFTP, Target: conn.ConnectionTarget{PeerNodeID: peerID, PeerService: proto.PeerServiceHostSSH, Username: "fixture"},
	})
	wire := openTestStream(t, s, conn.StreamKindSFTP, issued.Ticket)
	if _, err := wire.Write(initPacket); err != nil {
		t.Fatal(err)
	}
	if err := wire.(*bufferedTestStream).Conn.(*net.TCPConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := io.ReadAll(wire); err != nil || !bytes.Equal(got, versionPacket) {
		t.Fatalf("read SFTP reply after write EOF: got %x, want %x, err %v", got, versionPacket, err)
	}
	assertMeshSFTPRoute(t, events, issued.SessionID)
}

func assertMeshSFTPRoute(t *testing.T, events *eventTestStream, sessionID string) {
	t.Helper()
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventRoute {
			continue
		}
		update := decodeHTTPContract[conn.RouteEvent](t, event.data)
		if update.SessionID != sessionID || update.Route.Kind != proto.RouteMeshRelay ||
			update.Route.Engine != proto.EngineSSHCore || update.Route.PeerService != proto.PeerServiceHostSSH {
			t.Fatalf("unexpected HOST_SSH SFTP route %+v", update)
		}
		return
	}
}

type sftpRelayTransport struct{ net.Conn }

func (sftpRelayTransport) ObserveMeshRoute() (proto.RouteInfo, <-chan struct{}) {
	return proto.RouteInfo{Kind: proto.RouteMeshRelay}, nil
}
