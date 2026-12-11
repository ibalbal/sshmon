package connsvc

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestHTTPMaintenanceGoldens(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	target := httpGolden[conn.TestRequest](t, "test.request").Target
	cwdSample := httpGolden[conn.CWDResponse](t, "cwd.response")
	mock := startHTTPContractSSHServer(t, cwdSample.CWD, "")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	if err := s.trust.Accept(target.Host, target.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}
	// The fixture address is never dialed. The service's host hook maps it to the
	// loopback mock, which responds to SSH requests without executing commands.

	t.Run("test", func(t *testing.T) {
		res := requestHTTPGolden(t, s, http.MethodPost, "test", "test")
		report := assertHTTPGolden[conn.TestResponse](t, res, http.StatusOK, "test")
		if !report.OK || !report.Authenticated || len(report.Stages) == 0 || report.HostKeyFingerprint != ssh.FingerprintSHA256(mock.key) || report.RemoteSystemSummary != "Linux 6.8 x86_64" {
			t.Fatalf("probe: %+v", report)
		}
		if report.Engine != proto.EngineSSHCore || report.EngineReasons == nil || len(report.EngineReasons) != 0 {
			t.Fatalf("probe engine = %q %v, want sshcore and no reasons", report.Engine, report.EngineReasons)
		}
	})
	t.Run("keygen", func(t *testing.T) {
		req := httpGolden[conn.KeygenRequest](t, "keygen.request")
		req.SavePath = filepath.Join(t.TempDir(), filepath.Base(req.SavePath))
		res := requestHTTP(t, s, http.MethodPost, "keygen", marshalHTTPFixture(t, req))
		generated := assertHTTPGolden[conn.KeygenResponse](t, res, http.StatusOK, "keygen")
		if generated.PrivateKeyPath != req.SavePath || generated.Comment != req.Comment || !strings.HasPrefix(generated.PublicKey, "ssh-ed25519 ") {
			t.Fatalf("wrong generated key format or metadata: path=%q comment=%q", generated.PrivateKeyPath, generated.Comment)
		}
		if _, err := os.Stat(generated.PublicKeyPath); err != nil {
			t.Fatal(err)
		}
	})
	t.Run("deploy-key", func(t *testing.T) {
		res := requestHTTPGolden(t, s, http.MethodPost, "deploy-key", "deploy-key")
		deployed := assertHTTPGolden[conn.DeployKeyResponse](t, res, http.StatusOK, "deploy-key")
		if !deployed.OK || deployed.AlreadyInstalled || deployed.Fingerprint == "" {
			t.Fatalf("deploy: %+v", deployed)
		}
	})
	t.Run("cwd", func(t *testing.T) {
		// Bind the fixture session to its actual pooled connection.
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		plan, err := s.planner.Plan(ctx, target)
		if err != nil {
			t.Fatal(err)
		}
		req := plan.ConnectionRequest(plan.Candidates[0])
		active, err := s.pool.Acquire(ctx, req, s.dialOptions(req, ""))
		if err != nil {
			t.Fatal(err)
		}
		defer active.Release()
		sessionCtx, sessionCancel := context.WithCancel(s.ctx)
		s.mu.Lock()
		s.sessions[cwdSample.SessionID] = &session{
			id: cwdSample.SessionID, kind: conn.StreamKindPTY, target: target, ssh: active,
			ctx: sessionCtx, cancel: sessionCancel,
		}
		s.mu.Unlock()
		defer s.closeSession(cwdSample.SessionID)
		res := requestHTTPGolden(t, s, http.MethodPost, "cwd", "cwd")
		got := assertHTTPGolden[conn.CWDResponse](t, res, http.StatusOK, "cwd")
		if got != cwdSample {
			t.Fatalf("cwd = %+v, want %+v", got, cwdSample)
		}
	})
	t.Run("forwards", func(t *testing.T) {
		req := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request")
		req.Rules[0].BindPort = 0 // Let the kernel pick a free port on this host.
		res := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
		synced := assertHTTPGolden[conn.ForwardsSyncResponse](t, res, http.StatusOK, "forwards.sync")
		if !synced.OK || len(synced.Statuses) != 1 || synced.Statuses[0].State != "active" {
			t.Fatalf("forward sync: %+v", synced)
		}
		query := httpGolden[conn.ForwardsStatusQuery](t, "forwards.status.request")
		path := "forwards/status?" + url.Values{"serverId": {query.ServerID}}.Encode()
		res = requestHTTP(t, s, http.MethodGet, path, nil)
		current := assertHTTPGolden[conn.ForwardsStatusResponse](t, res, http.StatusOK, "forwards.status")
		if !current.OK || current.ServerID != query.ServerID || len(current.Statuses) != 1 || current.Statuses[0] != synced.Statuses[0] {
			t.Fatalf("forward status: %+v, sync: %+v", current, synced)
		}
	})
}

func TestHTTPAgentsGolden(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	s := newHTTPContractService(t, Hooks{})
	if runtime.GOOS == "windows" || runtime.GOOS == "ios" {
		res := requestHTTPGolden(t, s, http.MethodGet, "agents", "agents")
		shape := httpGolden[conn.AgentsResponse](t, "agents.response")
		shape.Agents = []sshcore.AgentSocketCandidate{}
		got := assertHTTPResponse[conn.AgentsResponse](t, res, http.StatusOK, marshalHTTPFixture(t, shape))
		if !got.OK || len(got.Agents) != 0 {
			t.Fatalf("unexpected agent support: %+v", got)
		}
		return
	}

	// Keep the Unix socket path under Darwin's 104-byte limit.
	dir, err := os.MkdirTemp("", "connsvc-agent-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "agent.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	t.Setenv("SSH_AUTH_SOCK", socket)

	res := requestHTTPGolden(t, s, http.MethodGet, "agents", "agents")
	agents := assertHTTPGolden[conn.AgentsResponse](t, res, http.StatusOK, "agents")
	if !agents.OK || len(agents.Agents) != 1 || agents.Agents[0].Kind != "system" || agents.Agents[0].Path != socket {
		t.Fatalf("agent discovery: %+v", agents)
	}
}

func TestHTTPEvictIdleLeavesActiveConnection(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	target := httpGolden[conn.TestRequest](t, "test.request").Target
	target.Password = "mock-ssh-password"
	mock := startHTTPContractSSHServer(t, "", "")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	if err := s.trust.Accept(target.Host, target.Port, mock.key, true); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	plan, err := s.planner.Plan(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	req := plan.ConnectionRequest(plan.Candidates[0])
	active, err := s.pool.Acquire(ctx, req, s.dialOptions(req, ""))
	if err != nil {
		t.Fatal(err)
	}
	defer active.Release()
	req.Password = "different-mock-ssh-password"
	idle, err := s.pool.Acquire(ctx, req, s.dialOptions(req, ""))
	if err != nil {
		t.Fatal(err)
	}
	idle.Release()

	path := "servers/" + url.PathEscape(target.ServerID) + "/evict"
	res := requestHTTPGolden(t, s, http.MethodPost, path, "servers.evict")
	evicted := assertHTTPGolden[conn.EvictResponse](t, res, http.StatusOK, "servers.evict")
	if !evicted.OK || evicted.ServerID != target.ServerID || evicted.Evicted != 1 || !active.IsAlive() || s.pool.ActiveCount() != 1 {
		t.Fatalf("idle eviction = %+v, active channel still alive = %v, pool count = %d", evicted, active.IsAlive(), s.pool.ActiveCount())
	}
}

func TestHTTPDiagnosticMessagesRedactCredentials(t *testing.T) {
	const password = "fixture-session-password"
	const passphrase = "fixture-key-passphrase"
	const privateKey = "fixture-private-key-material"
	s := newHTTPContractService(t, Hooks{DialTCP: func(context.Context, string, string, bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		return nil, bypass.Bound{}, errors.New("test dial rejected " + password + " " + passphrase + " " + privateKey)
	}})
	req := httpGolden[conn.TestRequest](t, "test.request")
	req.Target.Password, req.Target.Passphrase, req.Target.PrivateKeyPEM = password, passphrase, privateKey
	res := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, req))
	report := assertHTTPGolden[conn.TestResponse](t, res, http.StatusOK, "test")
	if report.OK || !strings.Contains(report.Error, "[REDACTED]") {
		t.Fatalf("failed diagnostic was not sanitized: HTTP %d", res.Code)
	}
	for _, secret := range []string{password, passphrase, privateKey} {
		if strings.Contains(res.Body.String(), secret) {
			t.Fatal("credential leaked in response")
		}
	}
}

func TestHTTPMaintenanceHostKeyPrompt(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	const password = "fixture-password"
	mock := startHTTPContractSSHServer(t, "", password)
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	events := subscribeStreamEvents(t, s)
	req := httpGolden[conn.TestRequest](t, "test.request")
	req.Target.Password = password
	probeBody := marshalHTTPFixture(t, req)
	res := make(chan *httptest.ResponseRecorder, 1)
	go func() { res <- requestHTTP(t, s, http.MethodPost, "test", probeBody) }()

	waitStreamState(t, events, req.SessionID, conn.SessionStateConnecting)
	event := events.next(t)
	prompt := decodeHTTPContract[conn.Prompt](t, event.data)
	if event.kind != conn.SSEEventPrompt || prompt.Kind != sshcore.PromptHostKeyUnknown ||
		prompt.SessionID != req.SessionID || prompt.Fingerprint != ssh.FingerprintSHA256(mock.key) {
		t.Fatalf("unexpected host key prompt: %s %+v", event.kind, prompt)
	}
	answerBody := marshalHTTPFixture(t, conn.PromptRespondRequest{Accepted: true, Remember: true})
	answer := requestHTTP(t, s, http.MethodPost, "prompts/"+prompt.PromptID, answerBody)
	if answer.Code != http.StatusNoContent {
		t.Fatalf("answer returned HTTP %d: %s", answer.Code, answer.Body)
	}
	event = events.next(t)
	closed := decodeHTTPContract[conn.PromptClosedEvent](t, event.data)
	if event.kind != conn.SSEEventPromptClosed || closed.PromptID != prompt.PromptID ||
		closed.SessionID != req.SessionID || closed.Reason != conn.PromptClosedAnswered {
		t.Fatalf("unexpected prompt closure: %s %+v", event.kind, closed)
	}

	select {
	case got := <-res:
		report := assertHTTPGolden[conn.TestResponse](t, got, http.StatusOK, "test")
		if !report.Authenticated || !report.OK {
			t.Fatalf("accepted trust did not unblock the test: %+v", report)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("connection test remained blocked after answering the host key prompt")
	}
	list := requestHTTP(t, s, http.MethodGet, "trust", nil)
	if list.Code != http.StatusOK {
		t.Fatalf("trust returned HTTP %d: %s", list.Code, list.Body)
	}
	entries := decodeHTTPContract[[]conn.TrustEntry](t, list.Body.Bytes())
	if len(entries) != 1 || entries[0].FingerprintSHA256 != prompt.Fingerprint {
		t.Fatalf("accepted host key missing from trust: %+v", entries)
	}
}

func TestHTTPNonInteractiveSSH(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	mock := startHTTPContractSSHServer(t, "", "mock-required-password")
	s := newHTTPContractService(t, Hooks{DialTCP: mock.dial})
	req := httpGolden[conn.TestRequest](t, "test.request")
	interactive := false
	req.Interactive = &interactive
	body := marshalHTTPFixture(t, req)
	pending, unsubscribe := subscribeTestPrompts(s.prompts)
	defer unsubscribe()

	unknownHost := requestHTTP(t, s, http.MethodPost, "test", body)
	assertHTTPAPIError(t, unknownHost, http.StatusBadRequest, conn.ErrCodeHostKeyUnknown)
	if err := s.trust.Accept(req.Target.Host, req.Target.Port, mock.key, false); err != nil {
		t.Fatal(err)
	}
	authRequired := requestHTTP(t, s, http.MethodPost, "test", body)
	assertHTTPAPIError(t, authRequired, http.StatusBadRequest, conn.ErrCodeAuthRequired)
	select {
	case p := <-pending:
		t.Fatalf("noninteractive SSH published prompt %q", p.Kind)
	default:
	}
}

type httpContractSSHServer struct {
	addr string
	key  ssh.PublicKey
	cwd  string
}

func startHTTPContractSSHServer(t *testing.T, cwd, password string) *httpContractSSHServer {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &ssh.ServerConfig{NoClientAuth: password == ""}
	if password != "" {
		cfg.PasswordCallback = func(_ ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			if string(supplied) != password {
				return nil, errors.New("mock SSH password rejected")
			}
			return nil, nil
		}
	}
	cfg.AddHostKey(signer)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	mock := &httpContractSSHServer{addr: listener.Addr().String(), key: signer.PublicKey(), cwd: cwd}
	var server sync.WaitGroup
	var connections sync.WaitGroup
	server.Add(1)
	go func() {
		defer server.Done()
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			connections.Add(1)
			go func() {
				defer connections.Done()
				mock.serveConn(raw, cfg)
			}()
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		server.Wait()
		connections.Wait()
	})
	return mock
}

func (m *httpContractSSHServer) dial(ctx context.Context, _, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
	var d net.Dialer
	raw, err := d.DialContext(ctx, "tcp", m.addr)
	return raw, bypass.Bound{}, err
}

func (m *httpContractSSHServer) serveConn(raw net.Conn, cfg *ssh.ServerConfig) {
	defer raw.Close()
	sc, channels, requests, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	defer sc.Close()
	go ssh.DiscardRequests(requests)
	for candidate := range channels {
		if candidate.ChannelType() != "session" {
			_ = candidate.Reject(ssh.UnknownChannelType, "session channel is required")
			continue
		}
		channel, requests, err := candidate.Accept()
		if err != nil {
			continue
		}
		go m.serveChannel(channel, requests)
	}
}

func (m *httpContractSSHServer) serveChannel(ch ssh.Channel, requests <-chan *ssh.Request) {
	defer ch.Close()
	for req := range requests {
		if req.Type != "exec" {
			_ = req.Reply(false, nil)
			continue
		}
		var args struct{ Command string }
		if err := ssh.Unmarshal(req.Payload, &args); err != nil {
			_ = req.Reply(false, nil)
			return
		}
		_ = req.Reply(true, nil)
		// Consume stdin before replying, as the real deploy command does.
		_, _ = io.Copy(io.Discard, ch)
		switch {
		case strings.Contains(args.Command, "authorized_keys"):
			_, _ = io.WriteString(ch, "INSTALLED\n")
		case args.Command == sshcore.RemoteCWDProbeScript():
			_, _ = io.WriteString(ch, m.cwd+"\n")
		default:
			_, _ = io.WriteString(ch, "Linux 6.8 x86_64\n")
		}
		_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{}))
		return
	}
}
