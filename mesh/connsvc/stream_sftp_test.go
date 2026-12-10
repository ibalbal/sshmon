package connsvc

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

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
	events := openEventTestStream(t, server, 0)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindSFTP, Target: conn.Target{PeerNodeID: peerID, PeerService: proto.PeerServiceHostSSH, Username: "fixture"},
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

func (sftpRelayTransport) MeshLinkType() string { return string(proto.LinkRelay) }
