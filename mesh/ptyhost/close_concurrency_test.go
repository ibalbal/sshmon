package ptyhost

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestCloseVerdictIndependentOfHostLock(t *testing.T) {
	h, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(h.CloseAll)
	caller := Caller{IsGuest: true, UserID: "guest", ShareID: "share", GrantID: "grant", ClientInstanceID: "observer"}
	s := createSession(t, h, caller, "lock-order", CreateOptions{})
	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "observer", AttachMode: proto.PTYAttachObserve,
	}, true)
	defer c.conn.Close()
	if err := c.fw.WriteCloseRequest("first"); err != nil {
		t.Fatal(err)
	}
	if got := readCloseDeniedBounded(t, c); got.RequestID != "first" {
		t.Fatal(got)
	}

	// Hold Host.mu throughout the second verdict. Any Session -> Host edge
	// would now prevent the pump from ever delivering the response.
	done := make(chan struct{}, 3)
	func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		go func() { h.CloseAll(); done <- struct{}{} }()
		go func() { h.RevokeByGrantOrShare("grant", ""); done <- struct{}{} }()
		go func() { h.List(caller); done <- struct{}{} }()
		if err := c.fw.WriteCloseRequest("second"); err != nil {
			t.Fatal(err)
		}
		if got := readCloseDeniedBounded(t, c); got.RequestID != "second" {
			t.Fatal(got)
		}
	}()
	for range 3 {
		waitSignal(t, done, "host operation after verdict")
	}
}

// Pause after the client has received A but before Write returns to the pump.
type afterDenialStream struct{ *blockingWriteStream }

func (w afterDenialStream) Write(p []byte) (int, error) {
	n, err := w.DuplexPipeConn.Write(p)
	if err == nil && bytes.Contains(p, []byte(`"requestID":"A"`)) {
		w.blockOne.Do(func() { close(w.blocked) })
		<-w.release
	}
	return n, err
}

func TestCloseAgainBeforeDenialWriteReturns(t *testing.T) {
	h, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(h.CloseAll)
	caller := Caller{Local: true}
	s := createSession(t, h, caller, "immediate-close", CreateOptions{})
	var stream afterDenialStream
	c := attachTestClientWithServerStream(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "observer", AttachMode: proto.PTYAttachObserve,
	}, true, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		stream = afterDenialStream{newBlockingWriteStream(base)}
		return stream
	})
	defer stream.unblock()
	if err := c.fw.WriteCloseRequest("A"); err != nil {
		t.Fatal(err)
	}
	if got := readCloseDeniedBounded(t, c); got.RequestID != "A" {
		t.Fatal(got)
	}
	waitSignal(t, stream.blocked, "after A delivered")
	if err := c.fw.WriteCloseRequest("B"); err != nil {
		t.Fatal(err)
	}
	// The unbuffered ping is read only after B has been adjudicated.
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	stream.unblock()
	if got := readCloseDeniedBounded(t, c); got.RequestID != "B" {
		t.Fatal(got)
	}
}

func TestCloseCapacityPreservesAllUnconfirmedVerdicts(t *testing.T) {
	h, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(h.CloseAll)
	useManualClock(h)
	caller := Caller{Local: true}
	s := createSession(t, h, caller, "capacity", CreateOptions{})
	attach := func(i int) *ptyTestClient {
		return attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
			ClientInstanceID: fmt.Sprintf("leg-%d", i), AttachMode: proto.PTYAttachObserve,
		}, true)
	}
	for i := range 65 {
		client := attach(i)
		id := fmt.Sprintf("req-%d", i)
		if err := client.fw.WriteCloseRequest(id); err != nil {
			t.Fatal(err)
		}
		if i < 64 {
			if got := readCloseDeniedBounded(t, client); got.RequestID != id {
				t.Fatal(got)
			}
		} else {
			var terminal conn.PTYErrorControlMessage
			for {
				kind, payload := readFrameSkippingSize(t, client, defaultTestTimeout)
				if kind != proto.PTYFrameControl || json.Unmarshal(payload, &terminal) != nil {
					t.Fatalf("expected capacity error, got ft=%d %s", kind, payload)
				}
				if terminal.Type == proto.PTYControlPresenceUpdate {
					continue
				}
				if terminal.Type != conn.PTYControlTypeError || terminal.Error.Code != conn.ErrCodeInvalidRequest ||
					terminal.Error.Retryable || terminal.Error.Message != ErrCloseVerdictCapacity.Error() {
					t.Fatalf("expected capacity error, got %s", payload)
				}
				break
			}
		}
		_ = client.conn.Close()
		waitSignal(t, client.done, "physical leg disconnected")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.closeStates) != 64 || len(s.attachments) != 0 {
		t.Fatalf("states=%d legs=%d", len(s.closeStates), len(s.attachments))
	}
	for i := range 64 {
		st := s.closeStates[logicalAttachKeyFor(caller, fmt.Sprintf("leg-%d", i))]
		if st == nil || st.active == nil || st.active.requestID != fmt.Sprintf("req-%d", i) {
			t.Fatalf("lost verdict %d", i)
		}
	}
}
