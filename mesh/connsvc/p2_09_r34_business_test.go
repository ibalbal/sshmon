//go:build darwin

package connsvc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/sshcore"
)

// One inetd connection is the entire capacity of the fixture. Only the
// loopback sink may be forwarded and no user-supplied command is evaluated.
func TestP209R34MasterBusiness(t *testing.T) {
	requireR34OpenSSH(t)
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	sink, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer sink.Close()
	dir := t.TempDir()
	write := func(name, content string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	_, host, hostPEM := generateP209Key(t, "host", "")
	_, pub, pem := generateP209Key(t, "client", "")
	public := string(ssh.MarshalAuthorizedKey(pub))
	handler := write("commands", fmt.Sprintf(`if [ -t 0 ]; then
    stty -echo
    echo READY
    while IFS= read -r line; do echo "reply:$line"; done
elif [ "$SSH_ORIGINAL_COMMAND" = /usr/libexec/sftp-server ]; then
    exec /usr/libexec/sftp-server -R -d %q
elif [ "$SSH_ORIGINAL_COMMAND" = "LC_ALL=C sh -s" ] && [ "$(cat)" = heartbeat ]; then
    while echo ACTIVE; do sleep 1; done
else
    exit 1
fi
`, dir))
	config := write("sshd_config", fmt.Sprintf(`HostKey %q
AuthorizedKeysFile %q
StrictModes no
UsePAM no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowTcpForwarding local
PermitOpen %s
PermitUserRC no
Subsystem sftp /usr/libexec/sftp-server
ForceCommand /bin/sh %q
`, write("host", hostPEM), write("authorized_keys", public), sink.Addr(), handler))
	var dials atomic.Int32
	peer := cp4SSHDPair(t, config, filepath.Join(dir, "sshd.log"))
	s, _ := newOpenSSHIntegration(t, "", Hooks{
		DialTCP: func(_ context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			if dials.Add(1) != 1 || addr != peer.RemoteAddr().String() {
				return nil, bypass.Bound{}, fmt.Errorf("unexpected transport dial to %s", addr)
			}
			return peer, bypass.Bound{}, nil
		},
	})
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	target := sshFixtureTarget(peer.RemoteAddr().String())
	target.Engine, target.Username, target.AuthMethod = conn.EnginePreferOpenSSH, u.Username, "privateKey"
	target.InlineIdentity = &conn.InlineIdentity{
		Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519, PublicKey: strings.TrimSpace(public),
	}
	seedSSHFixtureTrust(t, s, target, host)
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: pem}})
	open := func(req conn.TicketRequest) net.Conn {
		req.Target = target
		ticket := issuePullTicket(t, s, req)
		return openTestStream(t, s, req.Kind, ticket.Ticket)
	}
	pty := open(conn.TicketRequest{Kind: conn.StreamKindPTY, PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm"}})
	start := readOpenSSHPTYStartSession(t, pty, false)
	readPTYFixtureText(t, pty, "READY\n")
	physical := s.hooks.PTYHost.Lookup(start.PTYSessionID)
	socket := physical.AttachmentMetadata().(*openSSHPTY).grant.master.ControlSocket()
	files := open(conn.TicketRequest{Kind: conn.StreamKindSFTP})
	fs, err := sftp.NewClientPipe(files, files)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()
	command := open(conn.TicketRequest{Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: "heartbeat"}})
	assertOpenSSHStreamRoute(t, decodeHTTPContract[conn.RouteInfo](t, readExecPreamble(t, command)))
	rule := sshcore.PortForwardRule{ID: "sink", Enabled: true, Kind: sshcore.ForwardKindLocal,
		BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: sink.Addr().(*net.TCPAddr).Port}
	req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: []sshcore.PortForwardRule{rule}}
	res := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
	synced := decodeHTTPContract[conn.ForwardsSyncResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || !synced.OK || len(synced.Statuses) != 1 || synced.Statuses[0].State != sshcore.ForwardStateActive {
		t.Fatalf("forward sync HTTP %d: %+v", res.Code, synced)
	}
	bound := synced.Statuses[0].BoundAddress
	tunnel, err := net.DialTimeout("tcp", bound, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer tunnel.Close()
	sink.SetDeadline(time.Now().Add(3 * time.Second))
	dest, err := sink.AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	defer dest.Close()
	tunnel.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := dest.Write([]byte("ok")); err != nil {
		t.Fatal(err)
	}
	var data [2]byte
	if _, err := io.ReadFull(tunnel, data[:]); err != nil || string(data[:]) != "ok" {
		t.Fatalf("forward data %q: %v", data, err)
	}
	if _, err := fs.Stat("commands"); err != nil {
		t.Fatal(err)
	}
	r34RejectOldInput(t, physical, pty)
	if out := readStreamFrame(t, command, conn.ExecFrameStdout); !strings.Contains(string(out), "ACTIVE") {
		t.Fatalf("missing exec heartbeat: %q", out)
	}
	if _, err := os.Stat(socket); err != nil || dials.Load() != 1 {
		t.Fatalf("master socket: %v, dials=%d", err, dials.Load())
	}

	res = requestHTTP(t, s, http.MethodPost, "servers/"+target.ServerID+"/evict", nil)
	if res.Code != http.StatusOK || decodeHTTPContract[conn.EvictResponse](t, res.Body.Bytes()).Evicted != 1 {
		t.Fatalf("evict one master: HTTP %d %s", res.Code, res.Body)
	}
	if _, err := os.Stat(socket); !os.IsNotExist(err) {
		t.Fatalf("master socket survived eviction: %v", err)
	}
	if c, err := net.DialTimeout("tcp", bound, time.Second); err == nil {
		c.Close()
		t.Fatal("forward listener survived eviction")
	}
	// Drain any terminal frames already buffered. Only actual peer shutdown
	// counts as closure, never a client-side timeout or cleanup.
	deadline := time.Now().Add(4 * time.Second)
	for name, wire := range map[string]net.Conn{"PTY": pty, "exec": command, "forward": tunnel, "sink": dest} {
		wire.SetReadDeadline(deadline)
		if _, err := io.Copy(io.Discard, wire); err != nil && !errors.Is(err, syscall.ECONNRESET) {
			t.Fatalf("%s failed to close after eviction: %v", name, err)
		}
	}
	done := make(chan error, 1)
	go func() { done <- fs.Wait() }()
	select {
	case err := <-done:
		if errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatalf("SFTP timed out instead of closing: %v", err)
		}
	case <-time.After(time.Until(deadline)):
		t.Fatal("SFTP survived eviction")
	}
	if dials.Load() != 1 {
		t.Fatalf("redial on eviction: %d dials", dials.Load())
	}
}
