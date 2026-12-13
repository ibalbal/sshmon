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

type airttyCompatRow struct {
	Name   string                  `json:"name"`
	Local  proto.ProtocolHandshake `json:"local"`
	Remote proto.ProtocolHandshake `json:"remote"`
	Result proto.CompatResult      `json:"result"`
}

func registerControlGoldens(t *testing.T, types map[string]func() any) {
	t.Helper()
	const dir = "p2-11/"
	files, err := filepath.Glob("testdata/contract/" + dir + "*.json")
	if err != nil || len(files) != 10 {
		t.Fatalf("control goldens %v: %v", files, err)
	}
	types[dir+"peer.hello.request.json"] = airttyJSONType[proto.StreamOpenRequest]
	types[dir+"peer.hello.response.json"] = airttyJSONType[proto.ControlHello]
	types[dir+"peer.open.upgradeRequired.json"] = airttyJSONType[proto.StreamOpenResponse]
	types[dir+"compat-matrix.json"] = airttyJSONType[[]airttyCompatRow]
	types[dir+"hello.response.json"] = airttyJSONType[proto.ControlHello]
	types[dir+"hello.response.degraded.json"] = airttyJSONType[proto.ControlHello]
	for _, name := range []string{"upgradeRequired.app", "upgradeRequired.localNetd", "upgradeRequired.peerNetd", "invalidRequest.malformedProtocolHeader"} {
		types[dir+"error."+name+".json"] = airttyJSONType[conn.APIError]
	}
	for _, file := range files {
		if types[dir+filepath.Base(file)] == nil {
			t.Fatalf("unregistered golden %s", file)
		}
	}
}

func TestAirTTYControlMatrix(t *testing.T) {
	rows := airttyDecodeGolden[[]airttyCompatRow](t, "p2-11/compat-matrix.json")
	if len(rows) != 10 {
		t.Fatalf("matrix rows: %d", len(rows))
	}
	for _, row := range rows {
		got := proto.EvaluateHandshake(row.Local, row.Remote)
		t.Logf("Go %s %s", row.Name, got)
		if got != row.Result {
			t.Errorf("%s: want %s", row.Name, row.Result)
		}
	}
	airttyExpectErr(t, `{"code":"policyDenied","upgrade":{"target":"app","requiredVersion":"1.0"}}`, new(conn.APIError))
	airttyExpectErr(t, `{"code":"upgradeRequired","stage":"channel","retryable":true,"upgrade":{"target":"app","requiredVersion":"1.0"}}`, new(conn.APIError))
	if !conn.ErrCodeUpgradeRequired.Valid() || conn.ErrCodeUpgradeRequired.Retryable() {
		t.Fatal("invalid upgrade classification")
	}
}
