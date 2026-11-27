package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/sshcore"
)

type testAsyncPipeWriter struct {
	pw     *io.PipeWriter
	ch     chan []byte
	closed chan struct{}
	once   sync.Once
}

func newTestAsyncPipeWriter(pw *io.PipeWriter) *testAsyncPipeWriter {
	aw := &testAsyncPipeWriter{pw: pw, ch: make(chan []byte, 256), closed: make(chan struct{})}
	go func() {
		defer pw.Close()
		for {
			select {
			case b, ok := <-aw.ch:
				if !ok {
					return
				}
				if _, err := pw.Write(b); err != nil {
					return
				}
			case <-aw.closed:
				for {
					select {
					case b, ok := <-aw.ch:
						if !ok {
							return
						}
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

func (aw *testAsyncPipeWriter) Write(p []byte) (int, error) {
	cp := append([]byte(nil), p...)
	select {
	case <-aw.closed:
		return 0, io.ErrClosedPipe
	case aw.ch <- cp:
		return len(p), nil
	}
}

func (aw *testAsyncPipeWriter) Close() error {
	aw.once.Do(func() { close(aw.closed) })
	return nil
}

type testMemSSHConn struct {
	r   *io.PipeReader
	w   *testAsyncPipeWriter
	loc net.Addr
	rem net.Addr
}

func newTestMemSSHConnPair(addr string) (net.Conn, net.Conn) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	c1 := &testMemSSHConn{r: r2, w: newTestAsyncPipeWriter(w1), loc: meshNetAddr("local"), rem: meshNetAddr(addr)}
	c2 := &testMemSSHConn{r: r1, w: newTestAsyncPipeWriter(w2), loc: meshNetAddr(addr), rem: meshNetAddr("local")}
	return c1, c2
}

func (c *testMemSSHConn) Read(b []byte) (int, error)         { return c.r.Read(b) }
func (c *testMemSSHConn) Write(b []byte) (int, error)        { return c.w.Write(b) }
func (c *testMemSSHConn) Close() error                       { _ = c.w.Close(); return c.r.Close() }
func (c *testMemSSHConn) LocalAddr() net.Addr                { return c.loc }
func (c *testMemSSHConn) RemoteAddr() net.Addr               { return c.rem }
func (c *testMemSSHConn) SetDeadline(t time.Time) error      { return nil }
func (c *testMemSSHConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *testMemSSHConn) SetWriteDeadline(t time.Time) error { return nil }

func makeInMemoryMockSSHD(t *testing.T, user, pass string) func(ctx context.Context, addr string) (net.Conn, error) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen host key: %v", err)
	}
	hostSigner, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("host signer: %v", err)
	}

	serve := func(c net.Conn) {
		cfg := &ssh.ServerConfig{
			ServerVersion: "SSH-2.0-NetdMockSSH_1.0",
			PasswordCallback: func(cm ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
				if cm.User() == user && string(p) == pass {
					return nil, nil
				}
				return nil, errors.New("denied")
			},
		}
		cfg.AddHostKey(hostSigner)
		sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
		if serr != nil {
			_ = c.Close()
			return
		}
		defer sc.Close()
		go func() {
			for r := range reqs {
				if r.WantReply {
					_ = r.Reply(true, nil)
				}
			}
		}()
		for newCh := range chans {
			if newCh.ChannelType() != "session" {
				_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
				continue
			}
			ch, chReqs, aerr := newCh.Accept()
			if aerr != nil {
				continue
			}
			go func(channel ssh.Channel, creqs <-chan *ssh.Request) {
				for req := range creqs {
					switch req.Type {
					case "pty-req", "window-change":
						if req.WantReply {
							_ = req.Reply(true, nil)
						}
					case "shell":
						if req.WantReply {
							_ = req.Reply(true, nil)
						}
						go func() {
							_, _ = io.WriteString(channel, "PROMPT> ")
							buf := make([]byte, 512)
							for {
								n, rerr := channel.Read(buf)
								if n > 0 {
									chunk := string(buf[:n])
									if strings.Contains(chunk, "bye") {
										_, _ = io.WriteString(channel, "GOODBYE\n")
										var st [4]byte
										binary.BigEndian.PutUint32(st[:], 7)
										_, _ = channel.SendRequest("exit-status", false, st[:])
										_ = channel.Close()
										return
									}
									_, _ = io.WriteString(channel, "ECHO:"+chunk)
								}
								if rerr != nil {
									_ = channel.Close()
									return
								}
							}
						}()
					case "subsystem":
						if req.WantReply {
							_ = req.Reply(true, nil)
						}
						go func() {
							_, _ = io.Copy(channel, channel)
							_ = channel.Close()
						}()
					case "exec":
						var payload struct{ Command string }
						_ = ssh.Unmarshal(req.Payload, &payload)
						if req.WantReply {
							_ = req.Reply(true, nil)
						}
						go func(cmd string) {
							defer channel.Close()
							if strings.TrimSpace(cmd) == "uname -srm" {
								_, _ = io.WriteString(channel, "Linux 6.8.0-netd x86_64\n")
								var st [4]byte
								_, _ = channel.SendRequest("exit-status", false, st[:])
								return
							}
							scriptBytes, _ := io.ReadAll(channel)
							script := string(scriptBytes)
							var code uint32
							switch {
							case strings.Contains(script, "BASIC_MON"):
								_, _ = io.WriteString(channel, "SM2\t{\"kind\":\"basic\",\"seq\":1}\n")
								time.Sleep(150 * time.Millisecond)
								_, _ = io.WriteString(channel, "SM2\t{\"kind\":\"basic\",\"seq\":2}\n")
							case strings.Contains(script, "SLOW_MON"):
								_, _ = io.WriteString(channel, "SM2\t{\"kind\":\"containers\",\"seq\":1}\n")
							case strings.Contains(script, "FAIL_42"):
								_, _ = io.WriteString(channel, "out-line\n")
								_, _ = io.WriteString(channel.Stderr(), "err-line\n")
								code = 42
							default:
								_, _ = io.WriteString(channel, "EXEC_OK:"+strings.TrimSpace(script)+"\n")
							}
							var st [4]byte
							binary.BigEndian.PutUint32(st[:], code)
							_, _ = channel.SendRequest("exit-status", false, st[:])
						}(payload.Command)
					default:
						if req.WantReply {
							_ = req.Reply(false, nil)
						}
					}
				}
			}(ch, chReqs)
		}
	}

	return func(_ context.Context, addr string) (net.Conn, error) {
		c1, c2 := newTestMemSSHConnPair(addr)
		go serve(c2)
		return c1, nil
	}
}

func TestNativeSSHControlEndpointsAndBridges(t *testing.T) {
	// Keep Unix socket path well under Darwin's 104-byte sockaddr_un limit.
	shortDir, err := os.MkdirTemp("/tmp", "smnssh-")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
	sockPath := filepath.Join(shortDir, "c.sock")

	d, err := NewDaemon(Config{
		StateDir:      shortDir,
		ControlSocket: sockPath,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	d.NativeSSH().SetDirectDialForTest(makeInMemoryMockSSHD(t, "admin", "pass999"))

	if err := d.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer d.Close()

	khPath := filepath.Join(shortDir, "known_hosts")
	connReq := sshcore.ConnectionRequest{
		ServerID:       "srv-netd-1",
		Host:           "10.0.0.42",
		Port:           22,
		Username:       "admin",
		AuthMethod:     "password",
		Password:       "pass999",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}

	handler := d.ControlHandler()
	postJSON := func(path string, body any) *httptest.ResponseRecorder {
		raw, _ := json.Marshal(body)
		req := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(raw))
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec
	}

	// Auto-approve unknown host key prompts over HTTP /v1/ssh/prompts/poll + /respond!
	promptDone := make(chan struct{})
	go func() {
		defer close(promptDone)
		for i := 0; i < 8; i++ {
			req := httptest.NewRequest(http.MethodGet, "/v1/ssh/prompts/poll?sessionId=test-s1&timeoutMs=400", nil)
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			var poll struct {
				Prompts []sshcore.PromptItem `json:"prompts"`
			}
			if json.Unmarshal(rec.Body.Bytes(), &poll) == nil && len(poll.Prompts) > 0 {
				for _, p := range poll.Prompts {
					_ = postJSON("/v1/ssh/prompts/respond", sshcore.PromptResponse{
						PromptID: p.PromptID,
						Accepted: true,
						Remember: true,
					})
				}
				return
			}
		}
	}()

	// 1. POST /v1/ssh/test
	rec := postJSON("/v1/ssh/test", map[string]any{
		"connection":      connReq,
		"promptSessionId": "test-s1",
	})
	<-promptDone
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/test status=%d body=%s", rec.Code, rec.Body.String())
	}
	var report sshcore.ProbeReport
	if err := json.Unmarshal(rec.Body.Bytes(), &report); err != nil || !report.OK {
		t.Fatalf("unexpected probe report: err=%v report=%+v", err, report)
	}
	if report.RemoteSystemSummary != "Linux 6.8.0-netd x86_64" {
		t.Fatalf("unexpected remote summary: %q", report.RemoteSystemSummary)
	}

	// 2. POST /v1/ssh/keygen
	rec = postJSON("/v1/ssh/keygen", map[string]any{"comment": "netd-test"})
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/keygen status=%d body=%s", rec.Code, rec.Body.String())
	}
	var kp sshcore.GeneratedKeyPair
	if err := json.Unmarshal(rec.Body.Bytes(), &kp); err != nil || !strings.HasPrefix(kp.PublicKey, "ssh-ed25519 ") {
		t.Fatalf("unexpected keygen response: err=%v kp=%+v", err, kp)
	}

	// 3. POST /v1/ssh/ticket (exec) + RunSSHExec over real Unix control socket
	rec = postJSON("/v1/ssh/ticket", map[string]any{
		"kind":       "exec",
		"connection": connReq,
		"script":     "FAIL_42",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/ticket exec status=%d body=%s", rec.Code, rec.Body.String())
	}
	var tokResp struct {
		Ticket    string `json:"ticket"`
		ExpiresAt string `json:"expiresAt"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &tokResp); err != nil {
		t.Fatalf("unmarshal ticket response: %v (body=%s)", err, rec.Body.String())
	}
	if _, err := time.Parse(time.RFC3339, tokResp.ExpiresAt); err != nil {
		t.Fatalf("expected RFC3339 expiresAt string, got %q: %v", tokResp.ExpiresAt, err)
	}

	var execOut, execErr bytes.Buffer
	code, err := RunSSHExec(context.Background(), sockPath, tokResp.Ticket, &execOut, &execErr)
	if err != nil || code != 42 || strings.TrimSpace(execOut.String()) != "out-line" || strings.TrimSpace(execErr.String()) != "err-line" {
		t.Fatalf("RunSSHExec mismatch: code=%d err=%v out=%q stderr=%q", code, err, execOut.String(), execErr.String())
	}

	// Single-use ticket must reject replay with OpenSSH-compatible transport exit code 255!
	if replayCode, replayErr := RunSSHExec(context.Background(), sockPath, tokResp.Ticket, &execOut, &execErr); replayErr == nil || replayCode != 255 {
		t.Fatalf("expected single-use ticket replay to fail with code 255, got code=%d err=%v", replayCode, replayErr)
	}

	// 4. POST /v1/ssh/rtt on pooled connection
	rec = postJSON("/v1/ssh/rtt", map[string]any{"serverId": "srv-netd-1", "timeoutMs": 3000})
	var rttResp struct {
		OK    bool   `json:"ok"`
		RTTMs int64  `json:"rttMs"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &rttResp); err != nil || !rttResp.OK {
		t.Fatalf("/v1/ssh/rtt failed: err=%v resp=%+v", err, rttResp)
	}

	// 5. POST /v1/ssh/ticket (monitor) + RunSSHMonitor with detail toggle
	rec = postJSON("/v1/ssh/ticket", map[string]any{
		"kind":                  "monitor",
		"connection":            connReq,
		"script":                "BASIC_MON",
		"slowScript":            "SLOW_MON",
		"detailInitiallyActive": false,
	})
	_ = json.Unmarshal(rec.Body.Bytes(), &tokResp)
	var monOut bytes.Buffer
	if err := RunSSHMonitor(context.Background(), sockPath, tokResp.Ticket, strings.NewReader("detail\n"), &monOut); err != nil {
		t.Fatalf("RunSSHMonitor failed: %v", err)
	}
	if !strings.Contains(monOut.String(), `"kind":"basic"`) || !strings.Contains(monOut.String(), `"kind":"containers"`) {
		t.Fatalf("RunSSHMonitor missing basic/slow SM2 lines: %q", monOut.String())
	}

	// 6. POST /v1/ssh/ticket (sftp) + RunSSHSFTP raw binary pass-through
	rec = postJSON("/v1/ssh/ticket", map[string]any{
		"kind":       "sftp",
		"connection": connReq,
	})
	_ = json.Unmarshal(rec.Body.Bytes(), &tokResp)
	var sftpOut bytes.Buffer
	samplePacket := []byte{0x00, 0x00, 0x00, 0x05, 0x01, 0x00, 0x00, 0x00, 0x03}
	if err := RunSSHSFTP(context.Background(), sockPath, tokResp.Ticket, bytes.NewReader(samplePacket), &sftpOut); err != nil {
		t.Fatalf("RunSSHSFTP failed: %v", err)
	}
	if !bytes.Equal(sftpOut.Bytes(), samplePacket) {
		t.Fatalf("RunSSHSFTP binary mismatch: %x", sftpOut.Bytes())
	}

	// 7. POST /v1/ssh/ticket (pty) + RunSSHPTY interactive stdin/stdout + exit code
	rec = postJSON("/v1/ssh/ticket", map[string]any{
		"kind":       "pty",
		"connection": connReq,
		"cols":       100,
		"rows":       30,
	})
	_ = json.Unmarshal(rec.Body.Bytes(), &tokResp)
	pr, pw, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	go func() {
		time.Sleep(50 * time.Millisecond)
		_, _ = io.WriteString(pw, "hello\n")
		time.Sleep(50 * time.Millisecond)
		_, _ = io.WriteString(pw, "bye\n")
		_ = pw.Close()
	}()
	var ptyOut bytes.Buffer
	ptyCode, err := RunSSHPTY(context.Background(), sockPath, tokResp.Ticket, pr, &ptyOut)
	_ = pr.Close()
	if err != nil || ptyCode != 7 || !strings.Contains(ptyOut.String(), "PROMPT>") || !strings.Contains(ptyOut.String(), "GOODBYE") {
		t.Fatalf("RunSSHPTY mismatch: code=%d err=%v out=%q", ptyCode, err, ptyOut.String())
	}

	// 8. GET /v1/ssh/forwards/status & POST /v1/ssh/disconnect
	getReq := httptest.NewRequest(http.MethodGet, "/v1/ssh/forwards/status?serverId=srv-netd-1", nil)
	getRec := httptest.NewRecorder()
	handler.ServeHTTP(getRec, getReq)
	if getRec.Code != http.StatusOK || !strings.Contains(getRec.Body.String(), `"statuses":[]`) {
		t.Fatalf("/v1/ssh/forwards/status unexpected: code=%d body=%s", getRec.Code, getRec.Body.String())
	}

	rec = postJSON("/v1/ssh/disconnect", map[string]any{"serverId": "srv-netd-1"})
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/disconnect status=%d body=%s", rec.Code, rec.Body.String())
	}
}
