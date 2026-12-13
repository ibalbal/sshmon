package ptyhost

import (
	"encoding/json"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestPTYShellReplacementBroadcastAndOffsets(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	caller := Caller{Local: true}
	s := createSession(t, m, caller, "id", CreateOptions{})
	first := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "first"}, false)
	defer first.conn.Close()
	second := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "second"}, true)
	defer second.conn.Close()
	clients := []*ptyTestClient{first, second}
	s.bufferPTYOutputGen([]byte("abc"), 1)
	for _, client := range clients {
		if got := client.readDataContaining(t, "abc", time.Second); got != "abc" {
			t.Fatalf("before replacement %q", got)
		}
	}
	route := proto.RouteInfo{Engine: proto.EngineSSHCore, Kind: proto.RouteDirect, ObservedAt: time.Now().UTC()}
	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	s.bufferPTYOutputGen([]byte("def"), 2)
	for _, client := range clients {
		ft, payload, err := frame.Read(client.br)
		var change proto.PTYControlPayload
		if err != nil || ft != proto.PTYFrameControl || json.Unmarshal(payload, &change) != nil ||
			change.Type != proto.PTYControlShellReplaced || change.ShellGeneration != 2 {
			t.Fatalf("replacement %d %s %v", ft, payload, err)
		}
		ft, payload, err = frame.Read(client.br)
		var msg struct {
			Type  string
			Route proto.RouteInfo
		}
		if err != nil || ft != proto.PTYFrameControl || json.Unmarshal(payload, &msg) != nil || msg.Type != "route" || msg.Route.Kind != route.Kind {
			t.Fatalf("route %d %s %v", ft, payload, err)
		}
		ft, payload, err = frame.Read(client.br)
		var outGen proto.PTYOutputGenerationPayload
		if err != nil || ft != proto.PTYFrameControl || json.Unmarshal(payload, &outGen) != nil || outGen.ShellGeneration != 2 || outGen.AtOffset != 3 {
			t.Fatalf("outputGeneration %d %s %v", ft, payload, err)
		}
		if got := client.readDataContaining(t, "def", time.Second); got != "def" {
			t.Fatalf("after replacement %q", got)
		}
	}
	row := m.listInfo(caller)[0]
	if row.ShellGeneration != 2 || row.BaseOffset != 0 || row.CurrentOffset != 6 || row.Route.Kind != route.Kind || !row.LastActivityAt.After(row.CreatedAt) {
		t.Fatalf("session %+v", row)
	}
}
