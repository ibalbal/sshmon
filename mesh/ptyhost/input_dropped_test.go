package ptyhost

import (
	"encoding/json"
	"io"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

type shortWritePTY struct{ *testkit.FakePTYHandle }

func (h shortWritePTY) Write(p []byte) (int, error) {
	return min(2, len(p)), io.ErrShortWrite
}

func TestPTYShortWriteReportsOnlyUnsentBytesToWriter(t *testing.T) {
	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return shortWritePTY{testkit.NewFakePTYHandle()}, nil
	}))
	defer m.CloseAll()
	caller := Caller{Local: true}
	s := createSession(t, m, caller, "short", CreateOptions{})
	writer := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "writer"}, false)
	defer writer.conn.Close()
	observer := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "viewer", AttachMode: proto.PTYAttachObserve}, true)
	defer observer.conn.Close()
	for _, c := range []*ptyTestClient{writer, observer} {
		c.readControlMatching(t, time.Second, func(msg proto.PTYControlPayload) bool { return msg.Type == proto.PTYControlPresenceUpdate })
	}
	if err := writer.fw.WriteData([]byte("abcde")); err != nil {
		t.Fatal(err)
	}
	drop := writer.readControlMatching(t, time.Second, func(msg proto.PTYControlPayload) bool { return msg.Type == proto.PTYControlInputDropped })
	if drop.Bytes != 3 {
		t.Fatalf("short write: %+v", drop)
	}
	s.bufferPTYOutputGen([]byte("after"), 1)
	kind, payload, err := frame.Read(observer.br)
	if err != nil || kind != proto.PTYFrameControl {
		t.Fatalf("observer expected outputGeneration control, got %d %s %v", kind, payload, err)
	}
	var genMsg proto.PTYOutputGenerationPayload
	if err := json.Unmarshal(payload, &genMsg); err != nil || genMsg.ShellGeneration != 1 || genMsg.AtOffset != 0 {
		t.Fatalf("observer outputGeneration = %s (%v)", payload, err)
	}
	kind, payload, err = frame.Read(observer.br)
	if err != nil || kind != proto.PTYFrameData || string(payload) != "after" {
		t.Fatalf("observer received %d %s %v", kind, payload, err)
	}
}
