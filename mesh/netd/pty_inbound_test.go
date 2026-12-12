package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"os"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestPeerPTYExistingAttachmentDoesNotCreateProcess(t *testing.T) {
	host, mu, launches, _ := newStubPTYHost(4096)
	defer host.CloseAll()
	d := &Daemon{ptyManager: host}
	req := proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "pty-example",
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
