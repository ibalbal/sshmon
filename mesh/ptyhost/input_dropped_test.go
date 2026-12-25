package ptyhost

import (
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
	readOutputGenFrame(t, observer, 1, 0)
	kind, payload, err := frame.Read(observer.br)
	if err != nil || kind != proto.PTYFrameData || string(payload) != "after" {
		t.Fatalf("observer received %d %s %v", kind, payload, err)
	}
}
