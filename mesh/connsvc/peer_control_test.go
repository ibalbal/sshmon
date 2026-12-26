package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"reflect"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type peerHelloBuffer struct{ bytes.Buffer }

func (*peerHelloBuffer) Close() error { return nil }

func testHelloLine(instance string, caps ...string) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	wire := new(peerHelloBuffer)
	hello := proto.ControlHello{InstanceID: instance, Protocol: proto.PeerControlProtocolHandshake("netd", "test", caps...)}
	if err := frame.WriteJSONLine(wire, hello); err != nil {
		return nil, proto.StreamOpenResponse{}, err
	}
	return wire, proto.StreamOpenResponse{OK: true}, nil
}

func scriptedPeerControl(t *testing.T, open func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error)) func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error) {
	return func(_ context.Context, id string, _ proto.StreamOpenRequest) (PeerControlLink, error) {
		return PeerControlLink{Lifetime: t.Context(), Release: func() {}, Open: func(ctx context.Context, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			if req.ControlProtocol != proto.PeerControlProtocolVersion {
				t.Error("missing control version")
			}
			if req.Kind == proto.StreamPeerHello {
				return testHelloLine("test", proto.PeerControlCapabilities()...)
			}
			return open(ctx, id, req)
		}}, nil
	}
}

func TestAirTTYLegacyPeerNoSideEffects(t *testing.T) {
	// Old ReadJSONLine ignores unknown fields, so sending just controlProtocol
	// with a create request cannot protect the remote host.
	var raw bytes.Buffer
	if err := frame.WriteJSONLine(&raw, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, ControlProtocol: "1.0", AttachMode: "create"}); err != nil {
		t.Fatal(err)
	}
	var legacy struct {
		Kind       proto.StreamKind
		AttachMode string
	}
	if err := frame.ReadJSONLine(bufio.NewReader(&raw), frame.MaxHeaderLine, &legacy); err != nil || legacy.AttachMode != "create" || legacy.Kind != proto.StreamPeerPTY {
		t.Fatal(legacy, err)
	}
	t.Log("legacy frame.ReadJSONLine accepts PEER_PTY create with unknown controlProtocol")
	host := ptyhost.NewHost()
	defer host.CloseAll()
	before := host.ActiveCount()
	var requests []proto.StreamKind
	s := newPeerPTYService(t, Hooks{BindPeerControl: func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error) {
		return PeerControlLink{Lifetime: t.Context(), Release: func() {}, Open: func(_ context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			requests = append(requests, r.Kind)
			if r.Kind != proto.StreamPeerHello {
				host.HandleCtrlRequest(ptyhost.Caller{Local: true}, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "unexpected"})
				return nil, proto.StreamOpenResponse{}, errors.New("unexpected business stream")
			}
			if r.ControlProtocol != "1.0" {
				t.Error("missing caller version")
			}
			return nil, proto.StreamOpenResponse{Error: `unsupported stream kind "PEER_HELLO"`}, errors.New("unsupported stream kind")
		}}, nil
	}})
	for _, mode := range []string{proto.PTYAttachCreate, proto.PTYAttachAttach, proto.PTYAttachTakeover} {
		_, _, err := s.openPTYPeer(t.Context(), "peer", proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, AttachMode: mode})
		assertUpgradePeer(t, conn.ToAPIError(err, ""))
	}
	for _, op := range []struct{ method, path, body string }{{"GET", "pty-sessions", ""}, {"PATCH", "pty-sessions/id", `{"name":"new"}`}, {"DELETE", "pty-sessions/id", ""}} {
		r := requestHTTP(t, s, op.method, op.path+"?peerNodeId=peer", []byte(op.body))
		assertUpgradePeer(t, assertHTTPAPIError(t, r, http.StatusPreconditionFailed, conn.ErrCodeUpgradeRequired))
	}
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	assertUpgradePeer(t, readPTYError(t, wire, conn.ErrCodeUpgradeRequired))
	assertHostedEOF(t, wire)
	after := host.ActiveCount()
	if before != after || len(requests) != 7 || slices.ContainsFunc(requests, func(k proto.StreamKind) bool { return k != proto.StreamPeerHello }) {
		t.Fatal(requests, before, after)
	}
	t.Logf("unsupported stream kind -> upgradeRequired(peerNetd), requests=%v, ptyhost.ActiveCount=%d -> %d", requests, before, after)
}

func assertUpgradePeer(t *testing.T, api conn.APIError) {
	t.Helper()
	if api.Code != conn.ErrCodeUpgradeRequired || api.Stage != conn.StagePeer || api.Retryable || api.Upgrade == nil || api.Upgrade.Target != "peerNetd" {
		t.Fatalf("unexpected peer error %+v", api)
	}
}

func TestAirTTYPeerResumeNegotiatesBeforeReattach(t *testing.T) {
	first, remote := peerPTYPipe(t)
	old, stop := context.WithCancel(t.Context())
	defer stop()
	events := make(chan string, 6)
	s := newPeerPTYService(t, Hooks{BindPeerControl: func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error) {
		life, instance, caps := old, "epoch-A", proto.PeerControlCapabilities()
		if old.Err() != nil {
			life, instance = t.Context(), "epoch-B"
			caps = slices.DeleteFunc(caps, func(c string) bool { return c == "pty.replayFrom" })
		}
		return PeerControlLink{Lifetime: life, Release: func() {}, Open: func(_ context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			events <- instance + " " + string(r.Kind) + " " + r.ControlProtocol
			if r.Kind == proto.StreamPeerHello {
				return testHelloLine(instance, caps...)
			}
			if instance != "epoch-A" {
				return nil, proto.StreamOpenResponse{}, errors.New("unsafe reattachment")
			}
			return first, proto.StreamOpenResponse{
				OK: true, RouteKind: proto.RouteMeshDirect, ShellGeneration: 1,
				Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive,
			}, nil
		}}, nil
	}})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	stop()
	if err := remote.Close(); err != nil {
		t.Fatal(err)
	}
	failure := readPTYError(t, wire, conn.ErrCodeUpgradeRequired)
	assertUpgradePeer(t, failure)
	if !slices.Equal(failure.Upgrade.MissingCapabilities, []string{"pty.replayFrom"}) {
		t.Fatal(failure)
	}
	assertHostedEOF(t, wire)
	got := []string{receivePTY(t, events), receivePTY(t, events), receivePTY(t, events)}
	if !reflect.DeepEqual(got, []string{"epoch-A PEER_HELLO 1.0", "epoch-A PEER_PTY 1.0", "epoch-B PEER_HELLO 1.0"}) || len(events) > 0 {
		t.Fatal(got)
	}
	t.Logf("%v missing=%v, reattachment suppressed", got, failure.Upgrade.MissingCapabilities)
}

func TestAirTTYPeerCapabilityCache(t *testing.T) {
	life, cancel := context.WithCancel(t.Context())
	defer cancel()
	caps := []string{"pty.sessions"}
	var log []string
	s := newPeerPTYService(t, Hooks{BindPeerControl: func(_ context.Context, node string, _ proto.StreamOpenRequest) (PeerControlLink, error) {
		return PeerControlLink{Lifetime: life, Release: func() {}, Open: func(_ context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			log = append(log, node+" "+string(r.Kind))
			if r.ControlProtocol != "1.0" {
				t.Error("missing caller version")
			}
			if r.Kind == proto.StreamPeerHello {
				return testHelloLine("same-instance", caps...)
			}
			if r.Kind != proto.StreamPeerPTYCtrl {
				t.Error("business request without capabilities")
			}
			wire := new(peerHelloBuffer)
			if err := frame.WriteJSONLine(wire, proto.PTYCtrlResponse{OK: true}); err != nil {
				return nil, proto.StreamOpenResponse{}, err
			}
			return wire, proto.StreamOpenResponse{OK: true}, nil
		}}, nil
	}})
	for _, node := range []string{"a", "a", "b"} {
		if _, err := s.peerPTYControl(t.Context(), node, proto.PTYCtrlRequest{Action: proto.PTYCtrlListInfo}); err != nil {
			t.Fatal(err)
		}
	}
	_, _, err := s.openPTYPeer(t.Context(), "a", proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, AttachMode: "create"})
	api := conn.ToAPIError(err, "")
	assertUpgradePeer(t, api)
	if !slices.Equal(api.Upgrade.MissingCapabilities, []string{
		"pty.hosted", "pty.shellGeneration", "pty.inputDropped",
		"pty.replayFrom", "pty.replayUntil", "pty.outputGeneration",
		"pty.outputSize", "pty.resumeIntent", "pty.closeRequest",
	}) {
		t.Fatal(api)
	}
	// Replace the transport without changing its process ID.
	life = t.Context()
	caps = []string{"pty.hosted"}
	_, err = s.peerPTYControl(t.Context(), "a", proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession})
	api = conn.ToAPIError(err, "")
	assertUpgradePeer(t, api)
	if !slices.Equal(api.Upgrade.MissingCapabilities, []string{"pty.sessions"}) {
		t.Fatal(api)
	}
	if !slices.Equal(log, []string{"a PEER_HELLO", "a PEER_PTY_CTRL", "a PEER_PTY_CTRL", "b PEER_HELLO", "b PEER_PTY_CTRL", "a PEER_HELLO"}) {
		t.Fatal(log)
	}
	t.Logf("shared instance, distinct nodes, then new transport: %v; missing %v blocked termination", log, api.Upgrade.MissingCapabilities)
}

func TestAirTTYPeerUpgradeResponse(t *testing.T) {
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(bytes.NewReader(readHTTPGolden(t, "p2-11/peer.open.upgradeRequired"))), frame.MaxHeaderLine, &resp); err != nil {
		t.Fatal(err)
	}
	for _, kind := range []proto.StreamKind{proto.StreamPeerHello, proto.StreamPeerPTY, proto.StreamPeerPTYCtrl} {
		api := conn.ToAPIError(peerOpenError(kind, resp, errors.New("rejected")), "")
		if api.Stage != conn.StagePeer || api.Code != conn.ErrCodeUpgradeRequired || api.Upgrade == nil || api.Upgrade.Target != "localNetd" || api.Retryable {
			t.Fatal(api)
		}
	}
}
