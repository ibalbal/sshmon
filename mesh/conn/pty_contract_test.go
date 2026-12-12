package conn_test

import (
	"encoding/json"
	"path/filepath"
	"reflect"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestPTYSessionContract(t *testing.T) {
	types := map[string]any{
		"ticket.pty.labels.request.json":       new(conn.TicketRequest),
		"pty-sessions.list.response.json":      new(conn.PTYSessionList),
		"pty-sessions.list.peer.response.json": new(conn.PTYSessionList),
		"pty-sessions.patch.request.json":      new(conn.PTYSessionRename),
		"pty-sessions.patch.response.json":     new(conn.PTYSessionInfo),
		"pty-sessions.delete.error.json":       new(conn.APIError),
		"events.ptySession.json":               new(conn.PTYSessionInfo),
		"events.ptySessionRemoved.json":        new(conn.PTYSessionRemoved),
		"pty.control.session.replay.json":      new(conn.PTYSessionControlMessage),
		"pty.control.shellReplaced.json":       new(proto.PTYControlPayload),
		"pty.control.inputDropped.json":        new(proto.PTYControlPayload),
	}
	files, err := filepath.Glob("testdata/contract/p2/*.json")
	if err != nil || len(files) != len(types) {
		t.Fatalf("p2 files %v: %v", files, err)
	}
	for name, v := range types {
		t.Run(name, func(t *testing.T) {
			raw := airttyReadGolden(t, "p2/"+name)
			if err := airttyDecodeStrict(raw, v); err != nil {
				t.Fatal(err)
			}
			enc, err := json.Marshal(v)
			if err != nil || !reflect.DeepEqual(airttySemanticJSON(t, raw), airttySemanticJSON(t, enc)) {
				t.Fatalf("roundtrip: %s %v", enc, err)
			}
		})
	}
	if start := types["pty.control.session.replay.json"].(*conn.PTYSessionControlMessage); start.ShellGeneration != 1 {
		t.Fatalf("session: %+v", start)
	}
	if change := types["pty.control.shellReplaced.json"].(*proto.PTYControlPayload); change.Type != conn.PTYControlTypeShellReplaced || change.ShellGeneration != 2 {
		t.Fatalf("shellReplaced: %+v", change)
	}
	if drop := types["pty.control.inputDropped.json"].(*proto.PTYControlPayload); drop.Type != conn.PTYControlTypeInputDropped || drop.Bytes != 7 {
		t.Fatalf("inputDropped: %+v", drop)
	}
}
