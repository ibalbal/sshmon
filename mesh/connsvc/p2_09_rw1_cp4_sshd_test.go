package connsvc

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/ptyhost"
)

// Pass an already connected loopback socket to sshd in inetd mode. No
// readiness probes, system configuration, pid file or persistent listener.
func cp4SSHDPair(t *testing.T, config, log string) net.Conn {
	t.Helper()
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	addr := l.Addr().(*net.TCPAddr)
	client, err := net.DialTCP("tcp4", nil, addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	server, err := l.AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	if server.RemoteAddr().String() != client.LocalAddr().String() {
		t.Fatal("unexpected loopback peer")
	}
	fd, err := server.File()
	if err != nil {
		t.Fatal(err)
	}
	defer fd.Close()
	stderr, err := os.Create(log)
	if err != nil {
		t.Fatal(err)
	}
	defer stderr.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, "/usr/sbin/sshd", "-i", "-e", "-f", config)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = fd, fd, stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		client.Close()
		_ = cmd.Wait()
		if t.Failed() {
			b, _ := os.ReadFile(log)
			t.Logf("sshd: %s", b)
		}
	})
	return client
}

func cp4SSHDExec(t *testing.T, s *Service, req conn.TicketRequest) string {
	t.Helper()
	wire := openP209Stream(t, s, req.Kind, issuePullTicket(t, s, req).Ticket)
	defer wire.Close()
	readStreamFrame(t, wire, conn.ExecFrameRoute)
	var out strings.Builder
	for {
		k, b, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		switch k {
		case conn.ExecFrameStdout:
			out.Write(b)
		case conn.ExecFrameExit:
			x := decodeHTTPContract[conn.ExecExitPayload](t, b)
			if x.Error != nil || x.ExitCode == nil || *x.ExitCode != 0 {
				t.Fatalf("exec exit: %s", b)
			}
			if len(strings.Fields(out.String())) != 4 {
				t.Fatalf("missing SSH_CONNECTION: %q", out.String())
			}
			return out.String()
		default:
			t.Fatalf("unexpected exec frame %d: %s", k, b)
		}
	}
}

func TestP209RealSSHDIdentity(t *testing.T) {
	if _, err := os.Stat("/usr/sbin/sshd"); err != nil && os.Getenv("AIRTTY_P209_REQUIRE_REAL_SSHD") != "1" {
		t.Skip("system sshd unavailable")
	}
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	write := func(name, data string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	_, host, hostPEM := generateP209Key(t, "host", "")
	_, pub, keyPEM := generateP209Key(t, "client", "")
	key := write("id_client", keyPEM)
	_, pubB, pemB := generateP209Key(t, "client-b", "")
	// Keep the fixture confined to an echo PTY, read-only SFTP and test scripts.
	var subsystem string
	for _, path := range []string{"/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server", "/usr/libexec/openssh/sftp-server"} {
		if _, err := os.Stat(path); err == nil {
			subsystem = path
			break
		}
	}
	if subsystem == "" {
		t.Fatal("missing system sftp-server")
	}
	handler := write("commands", fmt.Sprintf(`case "$SSH_ORIGINAL_COMMAND" in
 "") stty -echo; echo READY; while IFS= read -r line; do echo "reply:$line"; done ;;
 "%s") exec %s -R -d "%s" ;;
 "LC_ALL=C sh -s") exec /bin/sh -s ;;
 *) exit 1 ;;
esac
`, subsystem, subsystem, dir))
	config := write("sshd_config", fmt.Sprintf(`HostKey %q
AuthorizedKeysFile %q
StrictModes no
UsePAM no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
DisableForwarding yes
PermitUserRC no
Subsystem sftp %s
ForceCommand /bin/sh %q
`, write("host", hostPEM), write("authorized_keys", string(ssh.MarshalAuthorizedKey(pub))+string(ssh.MarshalAuthorizedKey(pubB))), subsystem, handler))
	// Feed each transport a separate inetd socket for the same logical endpoint.
	var peers [4]net.Conn
	var logs [4]string
	for i := range peers {
		logs[i] = filepath.Join(dir, fmt.Sprintf("sshd-%d.log", i))
		peers[i] = cp4SSHDPair(t, config, logs[i])
	}
	checkAuth := func(i int, want ssh.PublicKey) {
		t.Helper()
		raw, err := os.ReadFile(logs[i])
		if err != nil {
			t.Fatal(err)
		}
		if strings.Count(string(raw), "Accepted publickey") != 1 || !strings.Contains(string(raw), ssh.FingerprintSHA256(want)) {
			t.Fatalf("transport %d: expected one authentication with fixture key", i+1)
		}
	}
	var dials atomic.Int32
	release := make(chan struct{})
	s := newHTTPContractService(t, Hooks{PTYHost: ptyhost.NewHost(), DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		i := int(dials.Add(1)) - 1
		if i >= len(peers) || addr != peers[0].RemoteAddr().String() {
			return nil, bypass.Bound{}, fmt.Errorf("unexpected dial %d to %s", i+1, addr)
		}
		select {
		case <-ctx.Done():
			return nil, bypass.Bound{}, ctx.Err()
		case <-release:
		}
		return peers[i], bypass.Bound{}, nil
	}})
	port := peers[0].RemoteAddr().(*net.TCPAddr).Port
	if err := s.trust.Accept("127.0.0.1", port, host, true); err != nil {
		t.Fatal(err)
	}
	installPullProvider(t, s, nil)
	target := conn.ConnectionTarget{ServerID: "cp4-a", Host: "127.0.0.1", Port: port, Username: u.Username, AuthMethod: "privateKey", PrivateKeyPath: key, IdentityAgent: "none", CredentialRevision: testTargetRevision}
	open := func(req conn.TicketRequest) (net.Conn, string) {
		req.Target = target
		ticket := issuePullTicket(t, s, req)
		return openP209Stream(t, s, req.Kind, ticket.Ticket), ticket.SessionID
	}
	pty, sid := open(conn.TicketRequest{Kind: conn.StreamKindPTY, PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm"}})
	monitor, _ := open(conn.TicketRequest{Kind: conn.StreamKindMonitor, Monitor: &conn.MonitorTicketOptions{BasicScript: `printf 'SM2\t{"kind":"basic"}\n'` + "\n"}})
	files, _ := open(conn.TicketRequest{Kind: conn.StreamKindSFTP})
	// No handshake may complete before all three real stream handlers join.
	deadline := time.Now().Add(5 * time.Second)
	for {
		s.businesses.mu.Lock()
		joined := false
		for _, a := range s.businesses.attempts {
			joined = joined || a.users == 3
		}
		s.businesses.mu.Unlock()
		if joined {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("three stream requests did not join one attempt")
		}
		runtime.Gosched()
	}
	close(release)
	readPTYFixtureText(t, pty, "READY\n")
	lines := bufio.NewReader(monitor)
	readMonitorPreamble(t, lines)
	if string(readMonitorTestLine(t, lines)) != `{"kind":"basic"}` {
		t.Fatal("missing monitor sample")
	}
	monitor.Close()
	fs, err := sftp.NewClientPipe(files, files)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fs.Stat("commands"); err != nil {
		t.Fatal(err)
	}
	fs.Close()
	if dials.Load() != 1 {
		t.Fatalf("concurrent dials=%d", dials.Load())
	}
	checkAuth(0, pub)
	t.Log("PTY + monitor sample + SFTP stat: 3 concurrent participants, 1 TCP dial, 1 accepted public key A")
	s.mu.Lock()
	h := s.sessions[sid].hosted
	s.mu.Unlock()
	original := h.client().Identity()
	states, stop := s.ptyLifecycle.States(sid)
	defer stop()
	if receivePTY(t, states).State != conn.SessionStateConnected {
		t.Fatal("PTY not connected")
	}
	peers[0].Close()
	if receivePTY(t, states).State != conn.SessionStateReconnecting {
		t.Fatal("expected transport loss")
	}
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	readPTYFixtureText(t, pty, "READY\n")
	if pc := h.client(); pc == nil || !pc.Identity().Equal(original) || dials.Load() != 2 {
		t.Fatal("recovery lost original identity")
	}
	checkAuth(1, pub)
	t.Log("transport loss: hosted PTY recovered once with equal AuthIdentity and accepted key A")
	write("id_client", pemB)
	target.CredentialRevision = "90a38f5e-928e-4721-9375-9b5683abbd4c"
	req := conn.TicketRequest{Target: target, Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: `printf '%s' "$SSH_CONNECTION"`}}
	connection := cp4SSHDExec(t, s, req)
	if cp4SSHDExec(t, s, req) != connection || dials.Load() != 3 {
		t.Fatal("new revision did not reuse its own connection")
	}
	checkAuth(2, pubB)
	writer := frame.NewWriter(pty)
	if err := writer.WriteControlJSON(conn.PTYAckShellGenerationControlMessage{Type: conn.PTYControlTypeAckShellGeneration, ShellGeneration: 2}); err != nil {
		t.Fatal(err)
	}
	if err := writer.WriteData([]byte("still-A\n")); err != nil {
		t.Fatal(err)
	}
	readPTYFixtureText(t, pty, "reply:still-A\n")
	if !h.client().Identity().Equal(original) {
		t.Fatal("old PTY changed identity")
	}
	t.Log("configuration edit: old PTY echoed on A; two new exec requests shared one connection authenticated with B")
	// Bind a business to B, then replace the file without advancing its
	// revision. A is also accepted by sshd, but cannot resume B.
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest(http.MethodPost, "/", nil)
	r.Header.Set("AirTTY-Instance", "primary")
	b, err := s.beginSSH(r, plan, "recovery", "")
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	pc, err := s.dialBusiness(t.Context(), b, "")
	if err != nil {
		t.Fatal(err)
	}
	if dials.Load() != 3 || pc.Identity().Equal(original) {
		t.Fatal("expected cached B")
	}
	pc.Invalidate()
	write("id_client", keyPEM)
	if replacement, err := s.dialBusiness(t.Context(), b, ""); err == nil || replacement != nil || conn.ToAPIError(err, "").Code != conn.ErrCodeAuthRequired {
		t.Fatalf("expected authRequired for substituted key, got %v", err)
	}
	if dials.Load() != 4 || s.pool.ActiveCount() != 1 {
		t.Fatal("unexpected transport published after failed recovery")
	}
	t.Log("recovery rejected substituted key A for B, no replacement published")
	pending := issuePullTicket(t, s, req)
	before := dials.Load()
	resp := requestHTTP(t, s, http.MethodPost, "servers/"+target.ServerID+"/evict", nil)
	if resp.Code != http.StatusOK {
		t.Fatal(resp.Body.String())
	}
	select {
	case <-h.done:
	case <-time.After(5 * time.Second):
		t.Fatal("disconnect left hosted PTY running")
	}
	if _, err := s.consume(pending.Ticket, req.Kind); err == nil {
		t.Fatal("stale ticket survived disconnect")
	}
	if _, err := s.dialBusiness(t.Context(), b, ""); err == nil {
		t.Fatal("invalidated owner survived disconnect")
	}
	if dials.Load() != before || s.pool.ActiveCount() != 0 {
		t.Fatalf("post-disconnect dials=%d active=%d", dials.Load()-before, s.pool.ActiveCount())
	}
	t.Log("explicit disconnect: PTY stopped, pending ticket and recovery rejected, 0 redials, 0 active transports")
}
