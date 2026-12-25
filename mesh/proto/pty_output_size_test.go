package proto

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestPTYOutputSizePayloadStrictDecode(t *testing.T) {
	raw, err := json.Marshal(PTYOutputSizePayload{Type: PTYControlOutputSize, Cols: 94, Rows: 37, AtOffset: 0})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"atOffset":0`) {
		t.Fatalf("zero atOffset omitted: %s", raw)
	}
	var got PTYOutputSizePayload
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	if got.Cols != 94 || got.Rows != 37 || got.AtOffset != 0 || got.Type != PTYControlOutputSize {
		t.Fatalf("%+v", got)
	}
	for _, bad := range []string{
		`{"type":"outputSize","rows":37,"atOffset":0}`,
		`{"type":"outputSize","cols":94,"atOffset":0}`,
		`{"type":"outputSize","cols":94,"rows":37}`,
		`{"type":"outputSize","cols":1,"rows":37,"atOffset":0}`,
		`{"type":"outputSize","cols":94,"rows":0,"atOffset":0}`,
		`{"type":"outputGeneration","cols":94,"rows":37,"atOffset":0}`,
		`{"type":"outputSize","cols":94,"rows":37,"atOffset":0,"extra":1}`,
	} {
		var payload PTYOutputSizePayload
		if err := json.Unmarshal([]byte(bad), &payload); err == nil {
			t.Fatalf("accepted %s", bad)
		}
	}
}
