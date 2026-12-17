package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"os"
	"reflect"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func TestPeerPTYExistingAttachmentDoesNotCreateProcess(t *testing.T) {
	host, mu, launches, _ := newStubPTYHost(4096)
	defer host.CloseAll()
	d := &Daemon{ptyManager: host}
	req := proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "pty-example",
		AttachMode: proto.PTYAttachAttach, ClientInstanceID: "client-example",
	}

	assertPeerPTYGolden(t, "../proto/testdata/peer-pty.attach.request.json", req)
	resp := readPeerPTYRejectedOpen(t, d, req)
	assertPeerPTYGolden(t, "../proto/testdata/peer-pty.missing.response.json", resp)
	if resp.OK || resp.ErrorCode != proto.StreamOpenSessionNotFound || resp.DenyReason != "" {
		t.Fatalf("missing session response = %+v", resp)
	}

	for _, tc := range []struct {
		name string
		edit func(*proto.StreamOpenRequest)
	}{
		{"missing sessionId", func(r *proto.StreamOpenRequest) { r.SessionID = "" }},
		{"missing clientInstanceId", func(r *proto.StreamOpenRequest) { r.ClientInstanceID = "" }},
		{"whitespace clientInstanceId", func(r *proto.StreamOpenRequest) { r.ClientInstanceID = "   " }},
		{"missing attachMode", func(r *proto.StreamOpenRequest) { r.AttachMode = "" }},
		{"create with resume offset", func(r *proto.StreamOpenRequest) { r.AttachMode, r.ResumeOffset = proto.PTYAttachCreate, 1 }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := req
			tc.edit(&r)
			resp := readPeerPTYRejectedOpen(t, d, r)
			if resp.OK || resp.ErrorCode != proto.StreamOpenInvalidRequest || resp.DenyReason != "" {
				t.Fatalf("invalid request response = %+v", resp)
			}
		})
	}
	mu.Lock()
	defer mu.Unlock()
	if active := host.ActiveCount(); active != 0 || len(*launches) != 0 {
		t.Fatalf("rejected requests created PTYs: active=%d launches=%d", active, len(*launches))
	}
}

func TestPeerPTYTerminatedInHostGenerationDoesNotRecreate(t *testing.T) {
	host, mu, launches, _ := newStubPTYHost(4096)
	defer host.CloseAll()
	d := &Daemon{ptyManager: host}
	req := proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		SessionID: "peer-created-id", AttachMode: proto.PTYAttachCreate, ClientInstanceID: "peer-client",
	}
	sess, reused, err := d.openInboundPTY(req.SessionID, ptyhost.Caller{UserID: "owner", ClientInstanceID: req.ClientInstanceID}, req)
	if err != nil || reused {
		t.Fatalf("create: reused=%v err=%v", reused, err)
	}
	host.TerminateIfMatch(req.SessionID, sess)
	for _, mode := range []string{proto.PTYAttachAttach, proto.PTYAttachObserve, proto.PTYAttachTakeover} {
		req.AttachMode = mode
		resp := readPeerPTYRejectedOpen(t, d, req)
		api := conn.ToAPIError(connPeerStreamError(peerStreamResponseError(resp), peerGrantRef{}), conn.StageChannel)
		if resp.OK || resp.ErrorCode != "sessionTerminated" || api.Code != conn.ErrCodeSessionTerminated || api.Retryable {
			t.Errorf("%s after termination: wire=%q api=%+v", mode, resp.ErrorCode, api)
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if active := host.ActiveCount(); active != 0 || len(*launches) != 1 {
		t.Fatalf("reattach created a shell: active=%d launches=%d", active, len(*launches))
	}
}

func readPeerPTYRejectedOpen(t *testing.T, d *Daemon, req proto.StreamOpenRequest) proto.StreamOpenResponse {
	t.Helper()
	client, remote := net.Pipe()
	defer client.Close()
	defer remote.Close()
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	wire := newInboundPeerStream(&recordingCancelQUICStream{Conn: remote}, req.Kind, proto.RouteMeshDirect)
	go d.serveInboundPTY(context.Background(), wire, nil, req, nil, proto.RouteMeshDirect)
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(client), frame.MaxHeaderLine, &resp); err != nil {
		t.Fatal(err)
	}
	return resp
}

func assertPeerPTYGolden(t *testing.T, filename string, value any) {
	t.Helper()
	want, err := os.ReadFile(filename)
	if err != nil {
		t.Fatal(err)
	}
	got, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, bytes.TrimSpace(want)) {
		t.Fatalf("golden %s = %s, want %s", filename, got, want)
	}
}

func TestInboundPeerHelloAndVersionGate(t *testing.T) {
	client, host, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, client, host)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	peerID := host.SelfNodeID()

	// Authenticate and authorize before exposing protocol details, even to
	// callers with a valid key and a missing version.
	if err := host.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: false}); err != nil {
		t.Fatal(err)
	}
	if stream, resp, err := client.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{Kind: proto.StreamPeerHello}); err == nil || stream != nil ||
		resp.DenyReason != proto.DenyNotPermitted || resp.Upgrade != nil {
		t.Fatalf("unprivileged hello = %+v, %v", resp, err)
	}
	if err := host.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: true}); err != nil {
		t.Fatal(err)
	}
	caller := host.resolvePTYCallerIdentity(client.SelfPublicKey(), proto.StreamOpenRequest{ClientInstanceID: "fixture"}, nil)
	existing, _, err := host.ptyManager.GetOrCreate("preserve", caller, ptyhost.CreateOptions{
		Name: "existing", AttachMode: proto.PTYAttachCreate,
		Starter: func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
			return testkit.NewFakePTYHandle(), nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	before, ok := existing.SnapshotInfo()
	if !ok || host.ptyManager.ActiveCount() != 1 {
		t.Fatal("expected one running PTY")
	}
	unchanged := func() {
		t.Helper()
		after, ok := existing.SnapshotInfo()
		if !ok || !reflect.DeepEqual(before, after) || host.ptyManager.ActiveCount() != 1 || host.ptyManager.Lookup("preserve") != existing {
			t.Fatalf("PTY state changed: before=%+v after=%+v count=%d", before, after, host.ptyManager.ActiveCount())
		}
	}
	for _, version := range []string{proto.PeerControlProtocolVersion, "1.7"} {
		stream, resp, err := client.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{Kind: proto.StreamPeerHello, ControlProtocol: version})
		if err != nil || !resp.OK {
			t.Fatalf("hello = %+v, %v", resp, err)
		}
		if err := stream.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
			t.Fatal(err)
		}
		want := host.Service.ControlHello()
		want.Protocol = proto.PeerControlProtocolHandshake("netd", DaemonVersion, proto.PeerControlCapabilities()...)
		var hello proto.ControlHello
		if err := frame.ReadJSONLine(stream.br, frame.MaxHeaderLine, &hello); err != nil || !reflect.DeepEqual(hello, want) {
			t.Fatalf("hello payload = %+v, %v", hello, err)
		}
		if _, err := stream.br.ReadByte(); err != io.EOF {
			t.Fatalf("hello should end after one JSON line: %v", err)
		}
		if err := stream.Close(); err != nil {
			t.Fatal(err)
		}
		unchanged()
		t.Logf("QUIC PEER_HELLO %s -> OK, instance matches SSE epoch, PTY count 1 -> 1", version)
	}
	for _, tc := range []struct{ version, target, required string }{
		{"", "localNetd", "1.0"}, {"0.9", "localNetd", "1.0"}, {"2.0", "peerNetd", "2.0"},
	} {
		for _, req := range []proto.StreamOpenRequest{
			{Kind: proto.StreamPeerHello},
			{Kind: proto.StreamPeerPTY, SessionID: "new-session", ClientInstanceID: "old", AttachMode: proto.PTYAttachCreate},
			{Kind: proto.StreamPeerPTY, SessionID: "preserve", ClientInstanceID: "old", AttachMode: proto.PTYAttachTakeover},
			{Kind: proto.StreamPeerPTYCtrl},
		} {
			req.ControlProtocol = tc.version
			stream, resp, err := client.OpenPeerStream(ctx, peerID, req)
			if err == nil || stream != nil || resp.OK || resp.DenyReason != "" || resp.ErrorCode != proto.StreamOpenUpgradeRequired ||
				resp.Upgrade == nil || resp.Upgrade.Target != tc.target || resp.Upgrade.RequiredVersion != tc.required {
				t.Fatalf("%s %s %q = %+v, %v", req.Kind, req.AttachMode, tc.version, resp, err)
			}
			unchanged()
			t.Logf("QUIC %s mode=%q controlProtocol=%q -> %s(%s), PTY count 1 -> 1, existing session unchanged", req.Kind, req.AttachMode, tc.version, resp.ErrorCode, resp.Upgrade.Target)
		}
	}
}
