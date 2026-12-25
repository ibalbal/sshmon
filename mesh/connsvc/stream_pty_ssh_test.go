package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

const ptyGreeting = "ssh-pty-ready\n"

type ptySSHFixture struct {
	addr            string
	key             ssh.PublicKey
	signer          ssh.Signer
	colors          chan string
	starts          chan [2]uint32
	resizes         chan [2]uint32
	shells          chan ssh.Channel
	closed          chan struct{}
	rejectNextShell atomic.Bool
	shellMu         sync.Mutex
	onShellRequest  func(req *ssh.Request) bool // return true if handled
}

func newPTYSSHFixture(t *testing.T, password string, exitCode *uint32) *ptySSHFixture {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return newPTYSSHFixtureWithHostKey(t, password, exitCode, signer)
}

// newPTYSSHFixtureLike replaces a backend server without changing the host
// key, so the trust revision (and every transport verified under it) stays valid
// (P2-11 B.21 K5-4).
func newPTYSSHFixtureLike(t *testing.T, like *ptySSHFixture, password string, exitCode *uint32) *ptySSHFixture {
	t.Helper()
	return newPTYSSHFixtureWithHostKey(t, password, exitCode, like.signer)
}

func newPTYSSHFixtureWithHostKey(t *testing.T, password string, exitCode *uint32, signer ssh.Signer) *ptySSHFixture {
	t.Helper()
	config := &ssh.ServerConfig{NoClientAuth: password == ""}
	if password != "" {
		config.PasswordCallback = func(_ ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			if string(supplied) == password {
				return nil, nil
			}
			return nil, errors.New("authentication refused")
		}
	}
	config.AddHostKey(signer)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	f := &ptySSHFixture{addr: ln.Addr().String(), key: signer.PublicKey(), signer: signer, colors: make(chan string, 8), starts: make(chan [2]uint32, 8), resizes: make(chan [2]uint32, 8), shells: make(chan ssh.Channel, 32), closed: make(chan struct{}, 32)}
	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go f.serve(raw, config, exitCode)
		}
	}()
	return f
}

func (f *ptySSHFixture) serve(raw net.Conn, config *ssh.ServerConfig, exitCode *uint32) {
	defer raw.Close()
	server, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	defer server.Close()
	go ssh.DiscardRequests(requests)
	for candidate := range channels {
		if candidate.ChannelType() != "session" {
			_ = candidate.Reject(ssh.UnknownChannelType, "session required")
			continue
		}
		ch, reqs, err := candidate.Accept()
		if err == nil {
			go f.serveChannel(ch, reqs, exitCode)
		}
	}
}

func (f *ptySSHFixture) serveChannel(ch ssh.Channel, requests <-chan *ssh.Request, exitCode *uint32) {
	defer ch.Close()
	for req := range requests {
		switch req.Type {
		case "env":
			var env struct{ Name, Value string }
			if ssh.Unmarshal(req.Payload, &env) == nil && env.Name == "COLORTERM" {
				f.colors <- env.Value
			}
			_ = req.Reply(false, nil) // COLORTERM is attempted even on a restrictive SSH server.
		case "pty-req":
			var opening struct {
				Term                      string
				Cols, Rows, Width, Height uint32
				Modes                     string
			}
			if ssh.Unmarshal(req.Payload, &opening) == nil {
				f.starts <- [2]uint32{opening.Cols, opening.Rows}
			}
			_ = req.Reply(true, nil)
		case "window-change":
			var size struct{ Cols, Rows, Width, Height uint32 }
			if ssh.Unmarshal(req.Payload, &size) == nil {
				f.resizes <- [2]uint32{size.Cols, size.Rows}
			}
		case "shell":
			f.shellMu.Lock()
			hook := f.onShellRequest
			f.shellMu.Unlock()
			if hook != nil && hook(req) {
				return
			}
			if f.rejectNextShell.CompareAndSwap(true, false) {
				_ = req.Reply(false, nil)
				return
			}
			f.shells <- ch
			defer func() { f.closed <- struct{}{} }()
			_ = req.Reply(true, nil)
			_, _ = io.WriteString(ch, ptyGreeting)
			if exitCode != nil {
				_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{*exitCode}))
				return
			}
			go func() { _, _ = io.Copy(ch, ch) }()
		case "exec":
			_ = req.Reply(true, nil)
			_, _ = io.Copy(io.Discard, ch)
			_, _ = io.WriteString(ch, "CUR_LANG=en_US.UTF-8\nCUR_LC_CTYPE=en_US.UTF-8\n")
			_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{0}))
			return
		default:
			_ = req.Reply(false, nil)
		}
	}
}

func TestSSHPTYReconnectAndAdminClose(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)

	events := subscribeStreamEvents(t, s)
	golden := httpGolden[conn.StreamParameters](t, "stream.request")
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: golden.Kind, Target: target})
	wire := openTestStream(t, s, golden.Kind, ticket.Ticket)
	readSSHPTYStart(t, wire)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	select {
	case color := <-f.colors:
		if color != "truecolor" {
			t.Fatalf("COLORTERM = %q", color)
		}
	default:
		t.Fatal("SSH server did not receive COLORTERM")
	}

	writer := frame.NewWriter(wire)
	if err := writer.WriteResize(101, 37); err != nil {
		t.Fatal(err)
	}
	if err := writer.WriteData([]byte("echo")); err != nil {
		t.Fatal(err)
	}
	checkPTYOutputSize(t, wire, 101, 37, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "echo" {
		t.Fatalf("PTY echo = %q", got)
	}
	select {
	case size := <-f.resizes:
		if size != [2]uint32{101, 37} {
			t.Fatalf("resize = %v", size)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("SSH server did not receive resize")
	}

	breakPTYSSHTransport(t, s, ticket)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
	if res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/reconnect", nil); res.Code != http.StatusNoContent {
		t.Fatalf("reconnectNow: %d %s", res.Code, res.Body)
	}
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	replaced := decodeHTTPContract[proto.PTYControlPayload](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if replaced.Type != conn.PTYControlTypeShellReplaced || replaced.ShellGeneration != 2 {
		t.Fatalf("replacement = %+v", replaced)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGenExact(t, wire, 2, uint64(len(ptyGreeting)+len("echo")))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("PTY output after reconnect = %q", got)
	}
	res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/close", nil)
	assertHTTPGolden[conn.SessionCloseResponse](t, res, http.StatusOK, "sessions.close")
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateClosed)
	readPTYError(t, wire, conn.ErrCodeCancelled)
	if _, err := wire.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("closed stream read err = %v", err)
	}
}

func TestSSHPTYResizeWhileDisconnectedPublishesAfterReconnect(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	events := subscribeStreamEvents(t, s)
	golden := httpGolden[conn.StreamParameters](t, "stream.request")
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: golden.Kind, Target: target})
	wire := openTestStream(t, s, golden.Kind, ticket.Ticket)
	readSSHPTYStart(t, wire)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	if got := receivePTY(t, f.starts); got != [2]uint32{80, 24} {
		t.Fatalf("initial pty-req = %v", got)
	}

	breakPTYSSHTransport(t, s, ticket)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
	writer := frame.NewWriter(wire)
	if err := writer.WriteResize(110, 28); err != nil {
		t.Fatal(err)
	}
	if err := writer.WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		if kind == proto.PTYFramePong {
			break
		}
		var header struct {
			Type string `json:"type"`
		}
		if kind == proto.PTYFrameControl && json.Unmarshal(payload, &header) == nil && header.Type == conn.PTYControlTypeOutputSize {
			t.Fatalf("disconnected resize published %s", payload)
		}
		t.Fatalf("frame before pong = %d %q", kind, payload)
	}

	if res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/reconnect", nil); res.Code != http.StatusNoContent {
		t.Fatalf("reconnectNow: %d %s", res.Code, res.Body)
	}
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	replaced := decodeHTTPContract[proto.PTYControlPayload](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if replaced.Type != conn.PTYControlTypeShellReplaced || replaced.ShellGeneration != 2 {
		t.Fatalf("replacement = %+v", replaced)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputSize(t, wire, 110, 28, uint64(len(ptyGreeting)))
	checkPTYOutputGenExact(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("new shell greeting = %q", got)
	}
	if got := receivePTY(t, f.starts); got != [2]uint32{110, 28} {
		t.Fatalf("reconnected pty-req = %v", got)
	}
}

func TestSSHPTYReconnectShellStartFailureDoesNotPublishGhostReplacementOrSize(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	events := subscribeStreamEvents(t, s)
	golden := httpGolden[conn.StreamParameters](t, "stream.request")
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: golden.Kind, Target: target})
	wire := openTestStream(t, s, golden.Kind, ticket.Ticket)
	readSSHPTYStart(t, wire)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	if got := receivePTY(t, f.starts); got != [2]uint32{80, 24} {
		t.Fatalf("initial pty-req = %v", got)
	}

	breakPTYSSHTransport(t, s, ticket)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
	writer := frame.NewWriter(wire)
	if err := writer.WriteResize(115, 33); err != nil {
		t.Fatal(err)
	}
	// Reject the first reconnect shell start. That failed attempt must NOT
	// advance shellGeneration or publish outputSize; the next attempt succeeds
	// as generation 2 with 115x33.
	f.rejectNextShell.Store(true)
	if res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/reconnect", nil); res.Code != http.StatusNoContent {
		t.Fatalf("reconnectNow: %d %s", res.Code, res.Body)
	}
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
	if res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/reconnect", nil); res.Code != http.StatusNoContent {
		t.Fatalf("reconnectNow 2: %d %s", res.Code, res.Body)
	}
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)

	replaced := decodeHTTPContract[proto.PTYControlPayload](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if replaced.Type != conn.PTYControlTypeShellReplaced || replaced.ShellGeneration != 2 {
		t.Fatalf("shellReplaced after failed shell start = %+v, want gen=2 (no ghost gen)", replaced)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputSize(t, wire, 115, 33, uint64(len(ptyGreeting)))
	checkPTYOutputGenExact(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("new shell greeting = %q", got)
	}
}

func TestSSHPTYReconnectAppliesResizeArrivedDuringHandshakeWithoutClobber(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	events := subscribeStreamEvents(t, s)
	golden := httpGolden[conn.StreamParameters](t, "stream.request")
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: golden.Kind, Target: target})
	wire := openTestStream(t, s, golden.Kind, ticket.Ticket)
	readSSHPTYStart(t, wire)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	_ = receivePTY(t, f.starts)

	breakPTYSSHTransport(t, s, ticket)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
	writer := frame.NewWriter(wire)
	if err := writer.WriteResize(110, 28); err != nil {
		t.Fatal(err)
	}

	// Pause the reconnect attempt inside "shell" (after RequestPty(110, 28) already
	// ran) so a newer resize(125, 38) arrives during the reconnect handshake.
	shellEntered := make(chan struct{})
	releaseShell := make(chan struct{})
	releaseOnce := sync.OnceFunc(func() { close(releaseShell) })
	defer releaseOnce()
	f.shellMu.Lock()
	f.onShellRequest = func(req *ssh.Request) bool {
		close(shellEntered)
		<-releaseShell
		return false // proceed with normal shell reply
	}
	f.shellMu.Unlock()

	if res := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/reconnect", nil); res.Code != http.StatusNoContent {
		t.Fatalf("reconnectNow: %d %s", res.Code, res.Body)
	}
	select {
	case <-shellEntered:
	case <-time.After(6 * time.Second):
		t.Fatal("reconnect shell start did not begin")
	}
	// Newer resize arrives while reconnect is mid-handshake.
	if err := writer.WriteResize(125, 38); err != nil {
		t.Fatal(err)
	}
	if err := writer.WritePing(); err != nil {
		t.Fatal(err)
	}
	readStreamFrame(t, wire, proto.PTYFramePong)
	releaseOnce()

	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
	replaced := decodeHTTPContract[proto.PTYControlPayload](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if replaced.Type != conn.PTYControlTypeShellReplaced || replaced.ShellGeneration != 2 {
		t.Fatalf("replacement = %+v", replaced)
	}
	checkSSHPTYRoute(t, wire)
	// Must publish the newer 125x38 (not clobbered back to 110x28).
	checkPTYOutputSize(t, wire, 125, 38, uint64(len(ptyGreeting)))
	checkPTYOutputGenExact(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("new shell greeting = %q", got)
	}
	if got := receivePTY(t, f.resizes); got != [2]uint32{125, 38} {
		t.Fatalf("reconnect window-change = %v, want [125 38]", got)
	}
}

func TestSSHPTYWindowChangeFailureRetriesWithoutFalseDedup(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	readSSHPTYStart(t, wire)
	_ = receivePTY(t, f.starts)

	// Locate the hosted sshCorePTY and simulate a closed/broken SSH session on
	// an isolated leg whose WindowChange fails; verify failed applySize(120, 35)
	// leaves applied unchanged so retrying 120x35 on the live leg still sends
	// window-change instead of being falsely deduplicated.
	s.mu.Lock()
	entry := s.sessions[ticket.SessionID]
	s.mu.Unlock()
	if entry == nil || entry.hosted == nil {
		t.Fatal("missing hosted sshCorePTY")
	}
	core := entry.hosted
	liveLeg := core.currentLeg()
	if liveLeg == nil {
		t.Fatal("missing live SSH leg")
	}
	brokenLeg, err := openSSHPTYLeg(t.Context(), liveLeg.pc, conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"})
	if err != nil {
		t.Fatal(err)
	}
	// Close brokenLeg's SSH session so WindowChange deterministically returns an error.
	_ = brokenLeg.session.Close()
	defer brokenLeg.pc.Release()

	probe := &sshCorePTY{}
	probe.storeDesiredSize(80, 24)
	probe.installLeg(brokenLeg)
	if err := probe.Resize(120, 35); err == nil {
		t.Fatal("expected WindowChange failure on closed SSH session")
	}
	if cols, rows := probe.AppliedPTYSize(); cols != 80 || rows != 24 {
		t.Fatalf("failed WindowChange mutated AppliedPTYSize to %dx%d", cols, rows)
	}
	// Retry exact same 120x35 on liveLeg: must NOT be deduplicated.
	probe.installLeg(liveLeg)
	if err := probe.Resize(120, 35); err != nil {
		t.Fatalf("retry Resize(120, 35) failed: %v", err)
	}
	if got := receivePTY(t, f.resizes); got != [2]uint32{120, 35} {
		t.Fatalf("retried window-change = %v, want [120 35]", got)
	}
	if cols, rows := probe.AppliedPTYSize(); cols != 120 || rows != 35 {
		t.Fatalf("retried AppliedPTYSize = %dx%d, want 120x35", cols, rows)
	}
}

func TestSSHPTYCancelUnblocksStalledShellStart(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	shellBlocked := make(chan struct{})
	releaseShell := make(chan struct{})
	defer close(releaseShell)
	f.shellMu.Lock()
	f.onShellRequest = func(req *ssh.Request) bool {
		close(shellBlocked)
		<-releaseShell
		return true
	}
	f.shellMu.Unlock()

	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})

	server, client := net.Pipe()
	defer server.Close()
	defer client.Close()
	reqCtx, cancelReq := context.WithCancel(t.Context())
	defer cancelReq()
	req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/pty?ticket="+ticket.Ticket, nil).WithContext(reqCtx)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	served := make(chan struct{})
	go func() {
		defer close(served)
		s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), server}, req)
	}()
	reader := bufio.NewReader(client)
	if resp, err := http.ReadResponse(reader, req); err != nil || resp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("upgrade: %v %v", resp, err)
	}
	select {
	case <-shellBlocked:
	case <-time.After(6 * time.Second):
		t.Fatal("shell request never reached server")
	}
	cancelReq()
	_ = client.Close()
	select {
	case <-served:
	case <-time.After(6 * time.Second):
		t.Fatal("cancelled openSSHPTYLeg hung inside stalled StartInteractiveSession")
	}
}

func TestSSHPTYExitStatusClosesSession(t *testing.T) {
	for _, exitCode := range []uint32{0, 7} {
		t.Run(strconv.Itoa(int(exitCode)), func(t *testing.T) {
			f := newPTYSSHFixture(t, "", &exitCode)
			s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
			trustPTYFixture(t, s, target, f)
			events := subscribeStreamEvents(t, s)
			ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			readSSHPTYStart(t, wire)
			out := decodeHTTPContract[frame.ExitPayload](t, readStreamFrame(t, wire, proto.PTYFrameExit))
			if out.ExitCode != int(exitCode) {
				t.Fatalf("exit = %+v", out)
			}
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
			closed := waitStreamState(t, events, ticket.SessionID, conn.SessionStateClosed)
			if closed.ExitCode == nil || *closed.ExitCode != int(exitCode) {
				t.Fatalf("closed event = %+v", closed)
			}
			assertHostedEOF(t, wire)
		})
	}
}

func TestSSHPTYReconnectStopsOnAuthAndHostIdentityErrors(t *testing.T) {
	for _, tc := range []struct {
		name string
		code conn.ErrorCode
	}{
		{"auth", conn.ErrCodeAuthRequired},
		{"host identity", conn.ErrCodeHostKeyChanged},
	} {
		t.Run(tc.name, func(t *testing.T) {
			first := newPTYSSHFixture(t, "", nil)
			password := ""
			if tc.code == conn.ErrCodeAuthRequired {
				password = "server-password"
			}
			// The auth case keeps the host key (only the server's
			// authentication changes); the host identity case changes it.
			targetAfter := newPTYSSHFixture(t, password, nil)
			if tc.code == conn.ErrCodeAuthRequired {
				targetAfter = newPTYSSHFixtureLike(t, first, password, nil)
			}
			var next atomic.Pointer[ptySSHFixture]
			next.Store(first)
			s, target := newPTYStreamService(t, next.Load)
			trustPTYFixture(t, s, target, first)
			events := subscribeStreamEvents(t, s)
			interactive := false
			ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, Interactive: &interactive})
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			readSSHPTYStart(t, wire)
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)
			if tc.code == conn.ErrCodeAuthRequired {
				trustPTYFixture(t, s, target, targetAfter)
			}
			next.Store(targetAfter)
			breakPTYSSHTransport(t, s, ticket)
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateReconnecting)
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
			failed := waitStreamState(t, events, ticket.SessionID, conn.SessionStateFailed)
			if failed.Error == nil || failed.Error.Code != tc.code || failed.Error.Retryable {
				t.Fatalf("failed event = %+v", failed.Error)
			}
			waitStreamState(t, events, ticket.SessionID, conn.SessionStateClosed)
			if got := readPTYError(t, wire, tc.code); got != *failed.Error {
				t.Fatalf("PTY error = %+v, want %+v", got, failed.Error)
			}
			assertHostedEOF(t, wire)
		})
	}
}

func TestSSHPTYInitialAuthFailureOnStream(t *testing.T) {
	f := newPTYSSHFixture(t, "server-password", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	interactive := false
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, Interactive: &interactive})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	readPTYError(t, wire, conn.ErrCodeAuthRequired)
	assertHostedEOF(t, wire)
}

func newPTYStreamService(t *testing.T, backend func() *ptySSHFixture) (*Service, conn.ConnectionTarget) {
	t.Helper()
	svc := newHTTPContractService(t, Hooks{Caps: conn.PlatformCaps{BypassTUN: true}, DialTCP: func(ctx context.Context, _, _ string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		var d net.Dialer
		if !opts.SSHTransport || !opts.Bypass {
			return nil, bypass.Bound{}, errors.New("SSH transport and socket bypass expected")
		}
		wire, err := d.DialContext(ctx, "tcp", backend().addr)
		return wire, bypass.Bound{Index: 1, Name: "en0"}, err
	}})
	return svc, conn.ConnectionTarget{Host: "192.0.2.1", Username: "pty", ServerID: "ssh-pty", Port: 22, BypassOverride: proto.BypassOn}
}

func trustPTYFixture(t *testing.T, s *Service, target conn.ConnectionTarget, f *ptySSHFixture) {
	t.Helper()
	if err := s.trust.Accept(target.Host, target.Port, f.key, true); err != nil {
		t.Fatal(err)
	}
}

func issueStreamTicket(t *testing.T, s *Service, request conn.TicketRequest) conn.TicketResponse {
	t.Helper()
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, request))
	if res.Code != http.StatusOK {
		t.Fatalf("ticket status = %d: %s", res.Code, res.Body)
	}
	return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
}

func subscribeStreamEvents(t *testing.T, s *Service) *eventTestStream {
	t.Helper()
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	return openEventTestStream(t, server)
}

func waitStreamState(t *testing.T, events *eventTestStream, id string, want conn.SessionState) conn.StateEvent {
	t.Helper()
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventState {
			if event.kind == conn.SSEEventPrompt {
				t.Fatalf("unexpected prompt: %s", event.data)
			}
			continue
		}
		state := decodeHTTPContract[conn.StateEvent](t, event.data)
		if state.SessionID != id || state.State != want {
			t.Fatalf("SSE state = %+v, want %s for %s", state, want, id)
		}
		return state
	}
}

func readStreamFrame(t *testing.T, r io.Reader, want byte) []byte {
	t.Helper()
	kind, data, err := frame.Read(r)
	if err != nil || kind != want {
		t.Fatalf("frame kind %d, want %d: %v, data = %q", kind, want, err, data)
	}
	return data
}

func checkSSHPTYRoute(t *testing.T, wire io.Reader) {
	t.Helper()
	raw := readStreamFrame(t, wire, proto.PTYFrameControl)
	golden := readHTTPGolden(t, "stream.pty.route")
	if !matchesHTTPShape(decodeHTTPContract[any](t, raw), decodeHTTPContract[any](t, golden)) {
		t.Fatalf("wrong PTY route JSON shape: %s", raw)
	}
	got := decodeHTTPContract[conn.PTYRouteControlMessage](t, raw)
	want := decodeHTTPContract[conn.PTYRouteControlMessage](t, golden)
	if got.Route.RTTms < 0 || got.Route.ObservedAt.IsZero() {
		t.Fatalf("missing observed RTT or time in PTY route: %+v", got)
	}
	got.Route.RTTms, got.Route.ObservedAt = want.Route.RTTms, want.Route.ObservedAt
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("PTY route = %+v, want %+v", got, want)
	}
}

func checkPTYOutputSize(t *testing.T, wire io.Reader, cols, rows uint16, atOffset uint64) {
	t.Helper()
	got := decodeHTTPContract[conn.PTYOutputSizeControlMessage](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if got.Type != conn.PTYControlTypeOutputSize || got.Cols != cols || got.Rows != rows || got.AtOffset != atOffset {
		t.Fatalf("PTY outputSize = %+v, want %dx%d at %d", got, cols, rows, atOffset)
	}
}

func checkPTYOutputGenExact(t *testing.T, wire io.Reader, wantGen, wantOffset uint64) {
	t.Helper()
	got := decodeHTTPContract[conn.PTYOutputGenerationControlMessage](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if got.Type != conn.PTYControlTypeOutputGeneration || got.ShellGeneration != wantGen || got.AtOffset != wantOffset {
		t.Fatalf("PTY outputGeneration = %+v, want gen=%d atOffset=%d", got, wantGen, wantOffset)
	}
}

func checkPTYOutputGen(t *testing.T, wire io.Reader, wantGen, wantOffset uint64) {
	t.Helper()
	raw := readStreamFrame(t, wire, proto.PTYFrameControl)
	var header struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(raw, &header); err != nil {
		t.Fatal(err)
	}
	if header.Type == conn.PTYControlTypeOutputSize {
		size := decodeHTTPContract[conn.PTYOutputSizeControlMessage](t, raw)
		if size.AtOffset != wantOffset || size.Cols < 2 || size.Rows < 1 {
			t.Fatalf("outputSize before outputGeneration = %+v, want atOffset=%d", size, wantOffset)
		}
		raw = readStreamFrame(t, wire, proto.PTYFrameControl)
	}
	got := decodeHTTPContract[conn.PTYOutputGenerationControlMessage](t, raw)
	if got.Type != conn.PTYControlTypeOutputGeneration || got.ShellGeneration != wantGen || got.AtOffset != wantOffset {
		t.Fatalf("PTY outputGeneration = %+v, want gen=%d atOffset=%d", got, wantGen, wantOffset)
	}
}

func readSSHPTYStart(t *testing.T, wire io.Reader) {
	t.Helper()
	got := decodeHTTPContract[conn.PTYSessionControlMessage](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if got.PTYSessionID == "" || got.Type != conn.PTYControlTypeSession || got.Resumed ||
		got.ReplayFrom != 0 || got.ReplayUntil > uint64(len(ptyGreeting)) || got.ShellGeneration != 1 ||
		got.Control.Role != proto.PTYRoleController || got.Control.WriteMode != proto.PTYWriteModeExclusive ||
		got.Control.ControllerDeviceName != "" || got.Control.ControlLease == "" ||
		got.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("PTY session = %+v", got)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputSize(t, wire, 80, 24, 0)
	checkPTYOutputGenExact(t, wire, 1, 0)
	if data := readStreamFrame(t, wire, proto.PTYFrameData); !bytes.Equal(data, []byte(ptyGreeting)) {
		t.Fatalf("PTY greeting = %q", data)
	}
}

func breakPTYSSHTransport(t *testing.T, s *Service, ticket conn.TicketResponse) {
	t.Helper()
	_, pc := s.sessionSSH(ticket.SessionID)
	if pc == nil {
		t.Fatal("SSH transport missing from session")
	}
	pc.Invalidate()
}

type testSSHMeshPath struct {
	route   proto.RouteInfo
	changed chan struct{}
}

type testSSHMeshTransport struct {
	net.Conn
	path *atomic.Pointer[testSSHMeshPath]
}

func (m *testSSHMeshTransport) ObserveMeshRoute() (proto.RouteInfo, <-chan struct{}) {
	path := m.path.Load()
	return path.route, path.changed
}

func TestSSHPTYAnnouncesMeshMigrationWithoutReopeningShell(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	var path atomic.Pointer[testSSHMeshPath]
	path.Store(&testSSHMeshPath{
		route:   proto.RouteInfo{Kind: proto.RouteMeshRelay, Via: []string{"relay", "peer"}, RTTms: 20},
		changed: make(chan struct{}),
	})
	s := newHTTPContractService(t, Hooks{DialPeerSubnet: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var d net.Dialer
		wire, err := d.DialContext(ctx, "tcp", f.addr)
		if err != nil {
			return nil, err
		}
		return &testSSHMeshTransport{Conn: wire, path: &path}, nil
	}})
	target := conn.ConnectionTarget{Host: "192.0.2.1", Username: "pty", Port: 22, PeerNodeID: "peer", PeerService: proto.PeerServiceSubnet}
	trustPTYFixture(t, s, target, f)
	events := subscribeStreamEvents(t, s)
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = readStreamFrame(t, wire, proto.PTYFrameControl) // session
	first := decodeHTTPContract[conn.PTYRouteControlMessage](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if first.Route.Kind != proto.RouteMeshRelay {
		t.Fatalf("initial SSH Mesh route = %+v", first)
	}
	checkPTYOutputGen(t, wire, 1, 0)
	_ = readStreamFrame(t, wire, proto.PTYFrameData)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, ticket.SessionID, conn.SessionStateConnected)

	old := path.Swap(&testSSHMeshPath{
		route:   proto.RouteInfo{Kind: proto.RouteLAN, Via: []string{"peer"}, RTTms: 2},
		changed: make(chan struct{}),
	})
	close(old.changed)
	got := decodeHTTPContract[conn.PTYRouteControlMessage](t, readStreamFrame(t, wire, proto.PTYFrameControl))
	if got.Route.Kind != proto.RouteLAN || got.Route.RTTms != 2 || got.Route.Engine != proto.EngineSSHCore {
		t.Fatalf("SSH Mesh migration route = %+v", got)
	}
	event := events.next(t)
	if event.kind != conn.SSEEventRoute {
		t.Fatalf("route update expected without reconnecting: %s %s", event.kind, event.data)
	}
	updated := decodeHTTPContract[conn.RouteEvent](t, event.data)
	if updated.SessionID != ticket.SessionID || updated.Route.Kind != proto.RouteLAN {
		t.Fatalf("SSE route after migration = %+v", updated)
	}
	if err := frame.NewWriter(wire).WriteData([]byte("same shell")); err != nil {
		t.Fatal(err)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "same shell" {
		t.Fatalf("existing PTY output = %q", got)
	}
}
