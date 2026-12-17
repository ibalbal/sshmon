package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

// --- In-memory network & stream helpers for P2-09 tests ---

type p209MemNet struct {
	mu        sync.Mutex
	listeners map[string]*p209MemListener
}

func newP209MemNet() *p209MemNet {
	return &p209MemNet{listeners: make(map[string]*p209MemListener)}
}

type p209Addr string

func (a p209Addr) Network() string { return "tcp" }
func (a p209Addr) String() string  { return string(a) }

type p209MemListener struct {
	addr   p209Addr
	accept chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func (m *p209MemNet) Listen(addr string) *p209MemListener {
	ln := &p209MemListener{
		addr:   p209Addr(addr),
		accept: make(chan net.Conn, 64),
		closed: make(chan struct{}),
	}
	m.mu.Lock()
	m.listeners[addr] = ln
	m.mu.Unlock()
	return ln
}

type p209AsyncPipeWriter struct {
	pw     *io.PipeWriter
	ch     chan []byte
	closed chan struct{}
	once   sync.Once
}

func newP209AsyncPipeWriter(pw *io.PipeWriter) *p209AsyncPipeWriter {
	aw := &p209AsyncPipeWriter{pw: pw, ch: make(chan []byte, 256), closed: make(chan struct{})}
	go func() {
		defer pw.Close()
		for {
			select {
			case b := <-aw.ch:
				if _, err := pw.Write(b); err != nil {
					return
				}
			case <-aw.closed:
				for {
					select {
					case b := <-aw.ch:
						_, _ = pw.Write(b)
					default:
						return
					}
				}
			}
		}
	}()
	return aw
}

func (aw *p209AsyncPipeWriter) Write(p []byte) (int, error) {
	cp := append([]byte(nil), p...)
	select {
	case <-aw.closed:
		return 0, io.ErrClosedPipe
	case aw.ch <- cp:
		return len(p), nil
	}
}

func (aw *p209AsyncPipeWriter) Close() error {
	aw.once.Do(func() { close(aw.closed) })
	return nil
}

type p209MemConn struct {
	r   *io.PipeReader
	w   *p209AsyncPipeWriter
	loc net.Addr
	rem net.Addr
}

func newP209MemConnPair(a, b string) (net.Conn, net.Conn) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	return &p209MemConn{r: r2, w: newP209AsyncPipeWriter(w1), loc: p209Addr(a), rem: p209Addr(b)},
		&p209MemConn{r: r1, w: newP209AsyncPipeWriter(w2), loc: p209Addr(b), rem: p209Addr(a)}
}

func (c *p209MemConn) Read(b []byte) (int, error)         { return c.r.Read(b) }
func (c *p209MemConn) Write(b []byte) (int, error)        { return c.w.Write(b) }
func (c *p209MemConn) Close() error                       { _ = c.w.Close(); return c.r.Close() }
func (c *p209MemConn) CloseWrite() error                  { return c.w.Close() }
func (c *p209MemConn) LocalAddr() net.Addr                { return c.loc }
func (c *p209MemConn) RemoteAddr() net.Addr               { return c.rem }
func (c *p209MemConn) SetDeadline(t time.Time) error      { return nil }
func (c *p209MemConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *p209MemConn) SetWriteDeadline(t time.Time) error { return nil }

func (m *p209MemNet) Dial(ctx context.Context, addr string) (net.Conn, error) {
	m.mu.Lock()
	ln := m.listeners[addr]
	m.mu.Unlock()
	if ln == nil {
		return nil, fmt.Errorf("memnet: no listener at %s", addr)
	}
	c1, c2 := newP209MemConnPair("127.0.0.1:0", addr)
	select {
	case <-ctx.Done():
		_ = c1.Close()
		_ = c2.Close()
		return nil, ctx.Err()
	case <-ln.closed:
		_ = c1.Close()
		_ = c2.Close()
		return nil, net.ErrClosed
	case ln.accept <- c2:
		return c1, nil
	}
}

func (l *p209MemListener) Accept() (net.Conn, error) {
	select {
	case <-l.closed:
		return nil, net.ErrClosed
	case c := <-l.accept:
		return c, nil
	}
}

func (l *p209MemListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *p209MemListener) Addr() net.Addr { return l.addr }

func generateP209Key(t *testing.T, comment, passphrase string) (ssh.Signer, ssh.PublicKey, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	var blk *pem.Block
	if passphrase != "" {
		blk, err = ssh.MarshalPrivateKeyWithPassphrase(priv, comment, []byte(passphrase))
	} else {
		blk, err = ssh.MarshalPrivateKey(priv, comment)
	}
	if err != nil {
		t.Fatal(err)
	}
	return signer, sshPub, string(pem.EncodeToMemory(blk))
}

func signP209UserCert(t *testing.T, ca ssh.Signer, userPub ssh.PublicKey, principal, keyID string) string {
	t.Helper()
	cert := &ssh.Certificate{
		Key:             userPub,
		CertType:        ssh.UserCert,
		KeyId:           keyID,
		ValidPrincipals: []string{principal},
		ValidAfter:      uint64(time.Now().Add(-time.Minute).Unix()),
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := cert.SignCert(rand.Reader, ca); err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(cert)))
}

func openP209Stream(t *testing.T, s *Service, kind conn.StreamKind, ticket string) net.Conn {
	t.Helper()
	server, client := net.Pipe()
	t.Cleanup(func() { _ = client.Close(); _ = server.Close() })
	_ = client.SetDeadline(time.Now().Add(10 * time.Second))
	req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/"+string(kind)+"?ticket="+ticket, nil)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	go s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), server}, req)
	reader := bufio.NewReader(client)
	resp, err := http.ReadResponse(reader, req)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("stream %s upgrade HTTP %d", kind, resp.StatusCode)
	}
	return &bufferedTestStream{Conn: client, reader: reader}
}

func waitP209Event(t *testing.T, sub *eventSubscriber) serviceEvent {
	t.Helper()
	select {
	case ev := <-sub.queue:
		return ev
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for SSE event")
		return serviceEvent{}
	}
}

func waitP209State(t *testing.T, sub *eventSubscriber, sessionID string, want conn.SessionState) conn.StateEvent {
	t.Helper()
	for {
		ev := waitP209Event(t, sub)
		if ev.kind != conn.SSEEventState {
			continue
		}
		st := decodeHTTPContract[conn.StateEvent](t, ev.data)
		if st.SessionID == sessionID && st.State == want {
			return st
		}
	}
}

func checkP209PTYRoute(t *testing.T, r io.Reader) {
	t.Helper()
	got := nextPeerPTYControl[conn.PTYRouteControlMessage](t, r)
	if got.Type != conn.PTYControlTypeRoute || got.Route.Engine != proto.EngineSSHCore {
		t.Fatalf("pty route = %+v, want sshcore route", got)
	}
	if err := got.Route.Validate(); err != nil {
		t.Fatalf("invalid pty route %+v: %v", got.Route, err)
	}
}

func resumeP209SSHFixture(t *testing.T, s *Service, target conn.ConnectionTarget, id, lease string) (net.Conn, string, string) {
	t.Helper()
	offset := uint64(len(ptyGreeting))
	intent := conn.PTYAttachIntentObserve
	if lease != "" {
		intent = conn.PTYAttachIntentAuto
	}
	issued := issueStreamTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: target,
		PTY: &conn.PTYTicketOptions{Cols: 100, Rows: 32, Resume: &conn.PTYResumeOptions{
			PTYSessionID: id, ResumeOffset: offset, AttachIntent: intent, ControlLease: lease,
		}},
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if !start.Resumed || start.PTYSessionID != id || start.ReplayFrom != offset || start.ReplayUntil < offset {
		t.Fatalf("resume session = %+v", start)
	}
	checkP209PTYRoute(t, wire)
	return wire, issued.SessionID, start.Control.ControlLease
}

type p209LockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *p209LockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *p209LockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type stubP209SSHConfig map[string]conn.SSHConfigResult

func (c stubP209SSHConfig) Resolve(_ context.Context, host, _ string) (conn.SSHConfigResult, error) {
	return c[host], nil
}
