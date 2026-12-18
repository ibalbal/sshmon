//go:build darwin

package connsvc

import (
	"encoding/json"
	"io"
	"strings"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

// Drive the host's shell replacement boundary on a live OpenSSH PTY.
func r34RejectOldInput(t *testing.T, physical *ptyhost.Session, wire io.ReadWriter) {
	t.Helper()
	gen, err := physical.ReplaceShell(proto.RouteInfo{Engine: proto.EngineOpenSSH})
	if err != nil || gen != 2 {
		t.Fatalf("shell generation %d: %v", gen, err)
	}
	w := frame.NewWriter(wire)
	ack := func(g uint64) {
		if err := w.WriteControlJSON(conn.PTYAckShellGenerationControlMessage{Type: conn.PTYControlTypeAckShellGeneration, ShellGeneration: g}); err != nil {
			t.Fatal(err)
		}
	}
	const stale = "stale-r34\n"
	ack(gen - 1)
	if err := w.WriteData([]byte(stale)); err != nil {
		t.Fatal(err)
	}
	for {
		k, b, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		if k == proto.PTYFrameData {
			t.Fatal("stale input reached the PTY")
		}
		if k != proto.PTYFrameControl {
			continue
		}
		var msg proto.PTYControlPayload
		if err := json.Unmarshal(b, &msg); err != nil {
			t.Fatal(err)
		}
		if msg.Type == conn.PTYControlTypeInputDropped {
			if msg.Bytes != len(stale) {
				t.Fatalf("dropped %d bytes", msg.Bytes)
			}
			break
		}
	}
	ack(gen)
	if err := w.WriteData([]byte("current-r34\n")); err != nil {
		t.Fatal(err)
	}
	if out := readPTYFixtureText(t, wire, "reply:current-r34\n"); strings.Contains(out, "stale-r34") {
		t.Fatal("old input was replayed")
	}
}
