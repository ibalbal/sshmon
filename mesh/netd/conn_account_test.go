package netd

import (
	"context"
	"crypto/ed25519"
	"encoding/pem"
	"fmt"
	"net"
	"net/http/httptest"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

type accountTransport struct {
	net.Conn
	closed atomic.Bool
}

func (c *accountTransport) Close() error {
	c.closed.Store(true)
	return c.Conn.Close()
}

// Drive the real state transitions while a direct PTY is active. The only
// observation after the change is the underlying socket's Close, not an API call.
func TestAccountEventsCloseDirectSSH(t *testing.T) {
	if _, err := os.Stat("/usr/sbin/sshd"); err != nil && os.Getenv("AIRTTY_P209_REQUIRE_REAL_SSHD") != "1" {
		t.Skip("system sshd unavailable")
	}
	current, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	write := func(name, contents string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	key := func(name string) (string, string) {
		pub, priv, err := ed25519.GenerateKey(nil)
		if err != nil {
			t.Fatal(err)
		}
		block, err := ssh.MarshalPrivateKey(priv, "")
		if err != nil {
			t.Fatal(err)
		}
		pk, err := ssh.NewPublicKey(pub)
		if err != nil {
			t.Fatal(err)
		}
		return write(name, string(pem.EncodeToMemory(block))), string(ssh.MarshalAuthorizedKey(pk))
	}
	host, hostPub := key("host")
	client, clientPub := key("client")
	config := write("sshd_config", fmt.Sprintf(`HostKey %q
AuthorizedKeysFile %q
StrictModes no
UsePAM no
AuthenticationMethods publickey
DisableForwarding yes
PermitUserRC no
ForceCommand echo READY && exec cat
`, host, write("authorized_keys", clientPub)))

	for _, event := range []string{"logout", "ABA"} {
		t.Run(event, func(t *testing.T) {
			// Give sshd a single preconnected loopback socket in inetd mode.
			listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			addr := listener.Addr().(*net.TCPAddr)
			raw, err := net.DialTCP("tcp4", nil, addr)
			if err != nil {
				t.Fatal(err)
			}
			defer raw.Close()
			wire := &accountTransport{Conn: raw}
			server, err := listener.AcceptTCP()
			if err != nil {
				t.Fatal(err)
			}
			defer server.Close()
			if server.RemoteAddr().String() != raw.LocalAddr().String() {
				t.Fatal("unexpected loopback peer")
			}
			fd, err := server.File()
			if err != nil {
				t.Fatal(err)
			}
			defer fd.Close()
			cmd := exec.CommandContext(t.Context(), "/usr/sbin/sshd", "-i", "-e", "-f", config)
			cmd.Stdin, cmd.Stdout, cmd.Stderr = fd, fd, os.Stderr
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = cmd.Wait() })

			d := newStatusMutationTestDaemon(t)
			d.cfg.StateDir = t.TempDir()
			svc, err := connsvc.New(connsvc.Hooks{StateDir: d.cfg.StateDir, LocalPTYCaller: d.connLocalPTYCaller, DialTCP: func(context.Context, string, string, bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				return wire, bypass.Bound{}, nil
			}})
			if err != nil {
				t.Fatal(err)
			}
			d.Service = svc
			defer svc.Close()
			d.SetOwnerUserForTest(proto.UserInfo{ID: "A"})
			http := httptest.NewServer(svc.Handler())
			defer http.Close()
			connControlJSON(t, svc.Handler(), "POST", "trust", conn.TrustAcceptRequest{Host: "127.0.0.1", Port: addr.Port, PublicKey: hostPub}, 204, nil)
			target := conn.ConnectionTarget{Host: "127.0.0.1", Port: addr.Port, Username: current.Username, ServerID: "account", AuthMethod: "privateKey", PrivateKeyPath: client, IdentityAgent: "none", CredentialRevision: "90a38f5e-928e-4721-9375-9b5683abbd4c"}
			stream, _ := openPeerTicketWire(t, http, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm"}})
			var output strings.Builder
			for !strings.Contains(output.String(), "READY") {
				kind, data, err := frame.Read(stream)
				if err != nil {
					t.Fatalf("waiting for shell: %v (%q)", err, output.String())
				}
				if kind == proto.PTYFrameData {
					output.Write(data)
				}
			}
			if wire.closed.Load() {
				t.Fatal("transport already closed")
			}
			if event == "logout" {
				if _, err := d.Logout(); err != nil {
					t.Fatal(err)
				}
			} else {
				d.SetOwnerUserForTest(proto.UserInfo{ID: "B"})
				d.SetOwnerUserForTest(proto.UserInfo{ID: "A"})
			}
			if !wire.closed.Load() {
				t.Fatal("account transition left the direct SSH transport open")
			}
		})
	}
}
