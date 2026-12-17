//go:build darwin

package connsvc

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type fakeGSSOpenSSHResolver struct{ exe string }

func (f fakeGSSOpenSSHResolver) Executable() string { return f.exe }
func (f fakeGSSOpenSSHResolver) Resolve(_ context.Context, host, _ string) (conn.SSHConfigResult, error) {
	return conn.SSHConfigResult{Hostname: host, GSSAPIAuthentication: true}, nil
}

// Item 4b [P0/R4]: Hosted OpenSSH PTY MUST route stderr through the unified consumer
// so late auth-phase stderr arriving right as master resolves cannot leak raw secrets.
func TestP209C1Item4HostedOpenSSHPTYLateAuthStderrSanitized(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	const secretVal = "C1_HOSTED_PTY_LATE_STDERR_SECRET_9f2a"
	dir, err := os.MkdirTemp("/tmp", "c1-pty-r4-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	// Fake ssh writes auth-phase stderr burst containing secretVal into stderr pipe,
	// immediately links ControlPath socket (triggering master auth done while pipe bytes
	// are still draining), then exits 255!
	readyFile := filepath.Join(dir, "route-ready")
	fakeSSH := filepath.Join(dir, "fake-pty-ssh.sh")
	script := `#!/bin/sh
CTRL=""
PREV=""
for arg in "$@"; do
  if [ "$PREV" = "-S" ]; then
    rm -f "$arg"
    exit 0
  fi
  PREV="$arg"
  case "$arg" in
    ControlPath=*) CTRL="${arg#ControlPath=}"; CTRL="${CTRL#\"}"; CTRL="${CTRL%\"}" ;;
  esac
done
if [ -z "$CTRL" ]; then
  exit 0
fi
while [ ! -f "` + readyFile + `" ]; do sleep 0.01; done
python3 - "$CTRL" "` + secretVal + `" <<'PY'
import os, socket, sys, time
path, sec = sys.argv[1], sys.argv[2]
os.write(2, ("Permission denied (" + sec + ")\n").encode())
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
time.sleep(0.05)
s.close()
try:
    os.unlink(path)
except OSError:
    pass
PY
exit 255
`
	if err := os.WriteFile(fakeSSH, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	s := newHTTPContractService(t, Hooks{
		StateDir:      dir,
		Caps:          conn.PlatformCaps{OpenSSH: true},
		SSHConfig:     fakeGSSOpenSSHResolver{exe: fakeSSH},
		Executable:    "/bin/sh",
		ControlSocket: filepath.Join(dir, "ctrl.sock"),
		PTYHost:       ptyhost.NewHost(),
	})

	target := conn.ConnectionTarget{ServerID: "srv-c1-r4-pty", Host: "198.51.100.240", Port: 22, Username: "ops", SSHConfigAlias: "c1-r4", AuthMethod: "password"}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: secretVal}})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: target,
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	// Publish route on the active helperGrant's master so watchSocket treats ControlPath as authenticated.
	go func() {
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			s.mu.Lock()
			for _, g := range s.helpers {
				if g != nil && g.master != nil {
					g.master.PublishRoute(proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineOpenSSH})
					s.mu.Unlock()
					_ = os.WriteFile(readyFile, []byte("ok"), 0o600)
					return
				}
			}
			s.mu.Unlock()
			time.Sleep(5 * time.Millisecond)
		}
	}()
	// Read frames until EOF/Exit and ensure ZERO occurrences of secretVal!
	var leaked bool
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			break
		}
		if bytes.Contains(payload, []byte(secretVal)) {
			leaked = true
		}
		if kind == proto.PTYFrameExit {
			break
		}
	}
	if leaked {
		t.Fatal("R4 VIOLATION: hosted OpenSSH PTY leaked late auth-phase stderr secret")
	}
}

// Item 7 [P1/R11]: Real successful OpenSSH ControlMaster lifecycle using actual /usr/bin/ssh
// against a local Go SSH server: real askpass + real temp identity file deleted immediately
// once master resolves WHILE the session stays alive + mux reuse on 2nd command.
func TestP209C1Item7RealOpenSSHControlMasterLifecycle(t *testing.T) {
	if origHome := os.Getenv("HOME"); origHome != "" {
		if os.Getenv("GOMODCACHE") == "" {
			t.Setenv("GOMODCACHE", filepath.Join(origHome, "go", "pkg", "mod"))
		}
		if os.Getenv("GOCACHE") == "" {
			t.Setenv("GOCACHE", filepath.Join(origHome, "Library", "Caches", "go-build"))
		}
	}
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	const keyPassphrase = "C1_REAL_OPENSSH_PASSPHRASE_7b3e"
	_, keyPub, keyPEM := generateP209Key(t, "c1-real-openssh", keyPassphrase)

	mem := newP209MemNet()
	const serverAddr = "127.0.0.1:2249"
	hostSigner, _, _ := generateP209Key(t, "c1-real-host", "")
	ln := mem.Listen(serverAddr)
	t.Cleanup(func() { _ = ln.Close() })

	var authSuccesses, dials atomic.Int32
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() == "fixture" && bytes.Equal(key.Marshal(), keyPub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("pubkey rejected")
		},
	}
	cfg.AddHostKey(hostSigner)
	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			dials.Add(1)
			go func(c net.Conn) {
				defer c.Close()
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				authSuccesses.Add(1)
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for newCh := range chans {
					if newCh.ChannelType() != "session" {
						_ = newCh.Reject(ssh.UnknownChannelType, "no")
						continue
					}
					ch, chReqs, err := newCh.Accept()
					if err != nil {
						continue
					}
					go func() {
						defer ch.Close()
						for r := range chReqs {
							switch r.Type {
							case "pty-req", "window-change", "env":
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
							case "shell":
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
								_, _ = ch.Write([]byte(ptyGreeting))
								go ssh.DiscardRequests(chReqs)
								buf := make([]byte, 256)
								for {
									n, rerr := ch.Read(buf)
									if n > 0 {
										_, _ = ch.Write(buf[:n])
									}
									if rerr != nil {
										return
									}
								}
							case "exec":
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
								_, _ = ch.Write([]byte("mux-ok\n"))
								_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
								return
							default:
								if r.WantReply {
									_ = r.Reply(false, nil)
								}
							}
						}
					}()
				}
			}(raw)
		}
	}()

	s, _ := newOpenSSHIntegration(t, serverAddr, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, derr := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, derr
		},
	})
	target := sshFixtureTarget(serverAddr)
	target.AuthMethod = "privateKey"
	target.InlineIdentity = &conn.InlineIdentity{
		Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
		PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(keyPub))),
	}
	seedSSHFixtureTrust(t, s, target, hostSigner.PublicKey())

	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{
		PrivateKeyPEM: keyPEM, Passphrase: keyPassphrase,
	}})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: target,

		PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"},
	})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	start := readOpenSSHPTYStartSession(t, wire, false)
	readPTYFixtureText(t, wire, ptyGreeting)

	// Session is STILL ALIVE! Verify:
	// 1. Real ControlMaster authenticated with 1 dial / 1 auth.
	// 2. Zero staged temp identity files remain on disk (deleted immediately at auth end!).
	// 3. Zero active helper credentials remain in memory.
	if dials.Load() != 1 || authSuccesses.Load() != 1 {
		t.Fatalf("real OpenSSH ControlMaster initial counts: dials=%d auths=%d, want (1, 1)", dials.Load(), authSuccesses.Load())
	}
	if remaining := s.activeHelperCredentialCount(); remaining != 0 {
		t.Fatalf("helper credentials still retained while OpenSSH PTY is alive: count=%d", remaining)
	}
	// Check staging dirs under StateDir/ssh (and temp control dir) contain ZERO *.key files while PTY is alive!
	physical := s.hooks.PTYHost.Lookup(start.PTYSessionID)
	metadata := physical.AttachmentMetadata().(*openSSHPTY)
	socket := metadata.grant.master.ControlSocket()
	controlDir := filepath.Dir(socket)
	var survivingKeys []string
	_ = filepath.WalkDir(controlDir, func(path string, d os.DirEntry, werr error) error {
		if werr == nil && !d.IsDir() && strings.HasSuffix(d.Name(), ".key") {
			survivingKeys = append(survivingKeys, path)
		}
		return nil
	})
	if len(survivingKeys) > 0 {
		t.Fatalf("S5 VIOLATION: temp identity file(s) survived while real OpenSSH PTY is still alive: %v", survivingKeys)
	}

	// Verify 2nd exec command reuses the live ControlMaster with 0 extra dials/auths!
	interactiveFalse := false
	execTk := issuePullTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindExec, Target: target,

		Exec:        &conn.ExecTicketOptions{Command: "check"},
		Interactive: &interactiveFalse,
	})
	execWire := openTestStream(t, s, conn.StreamKindExec, execTk.Ticket)
	readSuccessfulOpenSSHExec(t, execWire)
	if dials.Load() != 1 || authSuccesses.Load() != 1 {
		t.Fatalf("2nd command over real ControlMaster triggered re-auth: dials=%d auths=%d, want (1, 1)", dials.Load(), authSuccesses.Load())
	}

	_ = frame.NewWriter(wire).WriteCloseRequest("req-real-openssh-close")
	readHostedFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
}

// Item 7 [P1/R11]: Pre-fix checks proving R11 scanner gaps:
// (a) SSE structural whitelist rejects unknown nested fields,
// (b) live scanner traverses atomic.Pointer / Pool / ForwardManager / ptyhost,
// (c) real handshake TIMEOUT releases all credentials with zero retention.
func TestP209C1R11ScannerGapsAndHandshakeTimeout(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	t.Run("atomic_pointer_holder_must_be_scanned", func(t *testing.T) {
		const secret = "C1_ATOMIC_HOLDER_CANARY_88aa"
		type inner struct{ secret string }
		type outer struct{ ptr atomic.Pointer[inner] }
		var holder outer
		holder.ptr.Store(&inner{secret: secret})
		hits := scanP209Value("atomic-holder", &holder, []p209Canary{{label: "atomic.secret", tokens: []string{secret}}})
		if len(hits) == 0 {
			t.Fatal("R11 GAP: scanP209Value skipped sync/atomic.Pointer and missed live secret holder")
		}
	})

	t.Run("pool_holder_must_be_scanned", func(t *testing.T) {
		const secret = "C1_POOL_META_CANARY_44cc"
		s := newHTTPContractService(t, Hooks{})
		mem := newP209MemNet()
		srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.245:22", user: "ops", password: "ok", mem: mem})
		s2 := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		_ = s
		_ = s2.trust.Accept("198.51.100.245", 22, srv.hostKey, true)
		// Embed marker in ServerID (non-secret meta stored inside Pool.byServer / poolEntry.serverKeys)
		// to prove scanP209Value actually traverses inside *sshcore.Pool!
		target := conn.ConnectionTarget{ServerID: secret, Host: "198.51.100.245", Port: 22, Username: "ops", AuthMethod: "password"}
		interactiveFalse := false
		installPullProvider(t, s2, &providerFixture{Target: &conn.EndpointCredentials{Password: "ok"}})
		res := requestHTTP(t, s2, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
			Target: target, Interactive: &interactiveFalse,
		}))
		if res.Code != http.StatusOK {
			t.Fatalf("seed pool: %d %s", res.Code, res.Body)
		}
		hits := scanP209Value("live-pool", s2.pool, []p209Canary{{label: "pool.reachability", tokens: []string{secret}}})
		if len(hits) == 0 {
			t.Fatal("R11 GAP: scanP209Value skipped *sshcore.Pool instead of traversing live pool entries")
		}
	})

	t.Run("sse_structural_whitelist_rejects_unknown_nested_key", func(t *testing.T) {
		raw, _ := json.Marshal(map[string]any{
			"sessionId": "s1",
			"state":     "connected",
			"error": map[string]any{
				"code":          "internal",
				"message":       "ok",
				"unknownNested": "sneaky",
			},
		})
		hits := scanP209SSE("SSE-state-nested-check", conn.SSEEventState, raw, nil)
		if len(hits) == 0 {
			t.Fatal("R11 GAP: scanP209SSE accepted unknown nested field")
		}
	})

	t.Run("real_handshake_timeout_clears_all_secrets", func(t *testing.T) {
		const timeoutSecret = "C1_TIMEOUT_CANARY_55ee"
		mem := newP209MemNet()
		releaseBlock := make(chan struct{})
		defer close(releaseBlock)
		started := make(chan struct{}, 2)
		startP209SSHServer(t, p209SSHServerSpec{
			addr: "198.51.100.246:22", user: "ops", password: timeoutSecret, mem: mem,
			blockHandshake: releaseBlock, onHandshakeHook: func() { started <- struct{}{} },
		})
		s := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		target := conn.ConnectionTarget{
			ServerID: "srv-c1-timeout", Host: "198.51.100.246", Port: 22, Username: "ops",
			AuthMethod: "password", TimeoutSeconds: 3,
		}
		interactiveFalse := false
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: timeoutSecret}})
		issued := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: target,

			Exec: &conn.ExecTicketOptions{Command: "id"}, Interactive: &interactiveFalse,
		})
		s.mu.Lock()
		tk := s.tickets[issued.Ticket]
		s.mu.Unlock()

		wire := openP209Stream(t, s, conn.StreamKindExec, issued.Ticket)
		defer wire.Close()
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			t.Fatal("timeout server never saw dial")
		}
		// Wait for real 3s handshake timeout without manual cancel!
		doneRead := make(chan struct{})
		go func() {
			defer close(doneRead)
			for {
				if _, _, err := frame.Read(wire); err != nil {
					return
				}
			}
		}()
		select {
		case <-doneRead:
		case <-time.After(6 * time.Second):
			t.Fatal("handshake did not time out within 6s")
		}
		canary := []p209Canary{{label: "timeoutSecret", tokens: []string{timeoutSecret}}}
		s.mu.Lock()
		hits := scanP209Value("post-timeout-sessions", s.sessions, canary)
		hits = append(hits, scanP209Value("post-timeout-ticket", tk, canary)...)
		s.mu.Unlock()
		if len(hits) > 0 {
			t.Fatalf("handshake timeout retained secret: %v", hits)
		}
	})
}

var _ = fmt.Sprintf
var _ = openssh.InternalAskpassPath
