package sshcore

import (
	"bytes"
	"net"
	"testing"
	"time"
)

type stubDeadlineConn struct {
	net.Conn
	deadlineCleared bool
}

func (c *stubDeadlineConn) SetDeadline(t time.Time) error {
	if t.IsZero() {
		c.deadlineCleared = true
	}
	return c.Conn.SetDeadline(t)
}

func TestBannerSniffConnLockFreeFastPath(t *testing.T) {
	c1, c2 := newMemConnPair("127.0.0.1:10001", "127.0.0.1:22")
	defer c1.Close()
	defer c2.Close()

	wrapped := &stubDeadlineConn{Conn: c1}
	sniffer := newBannerSniffConn(wrapped, true)

	go func() {
		_, _ = c2.Write([]byte("Welcome notice\r\nSSH-2.0-"))
		_, _ = c2.Write([]byte("OpenSSH_9.8\r\npayload-after-banner"))
	}()

	var got bytes.Buffer
	buf := make([]byte, 16)
	want := "Welcome notice\r\nSSH-2.0-OpenSSH_9.8\r\npayload-after-banner"
	for got.Len() < len(want) {
		n, err := sniffer.Read(buf)
		if err != nil {
			t.Fatalf("Read before done: %v", err)
		}
		got.Write(buf[:n])
	}
	if got.String() != want {
		t.Fatalf("stream bytes mutated: got %q, want %q", got.String(), want)
	}
	if !sniffer.done.Load() {
		t.Fatal("expected sniffer.done atomic flag to be true after SSH banner")
	}
	if ver := sniffer.ServerVersion(); ver != "SSH-2.0-OpenSSH_9.8" {
		t.Fatalf("unexpected ServerVersion %q", ver)
	}
	if !wrapped.deadlineCleared {
		t.Fatal("expected SetDeadline(time.Time{}) to clear deadline once banner was sniffed")
	}

	// Hold sniffer.mu explicitly and perform a post-handshake Read: must NOT block or touch mu.
	sniffer.mu.Lock()
	if sniffer.buf != nil {
		sniffer.mu.Unlock()
		t.Fatal("expected banner scratch buf to be released once done")
	}
	go func() {
		_, _ = c2.Write([]byte("fast-path-bytes"))
	}()
	readDone := make(chan string, 1)
	go func() {
		p := make([]byte, 32)
		n, err := sniffer.Read(p)
		if err != nil {
			readDone <- "ERR:" + err.Error()
			return
		}
		readDone <- string(p[:n])
	}()
	select {
	case s := <-readDone:
		sniffer.mu.Unlock()
		if s != "fast-path-bytes" {
			t.Fatalf("unexpected fast-path read: %q", s)
		}
	case <-time.After(500 * time.Millisecond):
		sniffer.mu.Unlock()
		t.Fatal("post-handshake bannerSniffConn.Read blocked on sniffer.mu")
	}
}

func TestApplyInteractiveTCPSocketOptionsSafeOnNilAndNonTCP(t *testing.T) {
	ApplyInteractiveTCPSocketOptions(nil)
	p1, p2 := net.Pipe()
	defer p1.Close()
	defer p2.Close()
	ApplyInteractiveTCPSocketOptions(p1)

	if err := InteractiveTCPSocketControl("tcp4", "127.0.0.1:22", nil); err != nil {
		t.Fatalf("InteractiveTCPSocketControl(nil) returned error: %v", err)
	}
}
