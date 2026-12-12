package proto_test

import (
	"bytes"
	"encoding/json"
	"os"
	"reflect"
	"testing"

	"sshmon/mesh/proto"
)

func TestQ52DaemonStatusGolden(t *testing.T) {
	raw, err := os.ReadFile("testdata/q52-daemon-status.json")
	if err != nil {
		t.Fatal(err)
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	var status proto.DaemonStatus
	if err := decoder.Decode(&status); err != nil {
		t.Fatal(err)
	}
	lan, relay, down := status.Peers[0], status.Peers[1], status.Peers[2]
	if lan.Route == nil || lan.Route.Kind != proto.RouteLAN || lan.Route.RTTms != 4 ||
		lan.Route.Validate() != nil || len(lan.Route.Via) != 0 || lan.Route.ObservedAt.UnixMilli() != 1797041220125 {
		t.Fatalf("unexpected LAN route: %+v", lan.Route)
	}
	if relay.Route == nil || relay.Route.Kind != proto.RouteMeshRelay || relay.Route.RTTms != -1 || relay.Route.Validate() != nil {
		t.Fatalf("unexpected relay route: %+v", relay.Route)
	}
	if down.Route != nil || down.RemoteAddr != "203.0.113.10:41829" || down.LastError != "Peer key changed" || !down.KeyConflict {
		t.Fatalf("diagnostics changed for disconnected peer: %+v", down)
	}
	if !reflect.DeepEqual(status.LocalForwards[0].Route, lan.Route) || status.LocalForwards[1].Route != nil {
		t.Fatalf("unexpected forwarding routes: %+v", status.LocalForwards)
	}
	encoded, err := json.MarshalIndent(status, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(encoded, bytes.TrimSpace(raw)) {
		t.Fatalf("golden did not round-trip:\n%s", encoded)
	}
}
