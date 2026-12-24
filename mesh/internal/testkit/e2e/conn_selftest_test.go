//go:build darwin || linux

package e2e

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

const fixtureHost = "192.0.2.10" // TEST-NET-1, intercepted before any OS dial.

func TestConnScripts(t *testing.T) {
	root := os.Getenv("AIRTTY_E2E_SELFTEST_DIR")
	if root == "" {
		t.Skip("run via scripts/e2e/selftest.sh")
	}
	listener, signer := startSSHServer(t)
	socket := startNetd(t, root, listener, signer.PublicKey())
	t.Run("direct", func(t *testing.T) {
		runScenario(t, "direct", socket, "")
	})
	t.Run("openssh", func(t *testing.T) {
		if !executable(filepath.Join(root, "netd")) {
			t.Skip("/usr/bin/ssh is unavailable")
		}
		runScenario(t, "openssh", socket, writeSecurityKeyFixture(t, root))
	})
	t.Run("script-wire", testScriptWire)
	t.Run("shared-password-transport", func(t *testing.T) {
		testSharedPasswordTransport(t, root)
	})
	t.Run("openssh-maintenance", func(t *testing.T) {
		if !executable(filepath.Join(root, "netd")) {
			t.Skip("/usr/bin/ssh is unavailable")
		}
		testOpenSSHMaintenance(t, root)
	})
	t.Run("scoped-trust-reset", func(t *testing.T) {
		testScopedTrustReset(t, root)
	})
}

func startNetd(t *testing.T, root string, sshListener net.Listener, hostKey ssh.PublicKey) string {
	t.Helper()
	socket := filepath.Join(root, "netd.sock")
	trust, err := conn.NewFileTrustStore(filepath.Join(root, "known_hosts"), conn.WithUserKnownHostsPath(""))
	if err != nil {
		t.Fatal(err)
	}
	if err := trust.Accept(fixtureHost, 22, hostKey, false); err != nil {
		t.Fatal(err)
	}
	// Keep the real planner and control server. Intercept only the reserved
	// documentation address so the SSH wire travels over a loopback socket.
	svc, err := connsvc.New(connsvc.Hooks{
		StateDir: root, ControlSocket: socket, Executable: filepath.Join(root, "netd"),
		Caps: conn.PlatformCaps{OpenSSH: executable(filepath.Join(root, "netd"))},
		DialTCP: func(ctx context.Context, network, addr string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			if addr != fixtureHost+":22" || opts.Bypass {
				return nil, bypass.Bound{}, fmt.Errorf("unexpected fixture dial %s, bypass=%v", addr, opts.Bypass)
			}
			var dialer net.Dialer
			c, err := dialer.DialContext(ctx, network, sshListener.Addr().String())
			return c, bypass.Bound{}, err
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)
	startFixtureDaemon(t, netd.Config{
		StateDir: root, ControlSocket: socket, ConnService: svc,
		LANMulticastPort: -1, DisableHardwareMachineID: true,
	})
	return socket
}

func startFixtureDaemon(t *testing.T, config netd.Config) {
	t.Helper()
	// Isolate netd's test state from the network, including router mappings.
	prefs := []byte(`{"enablePortMap":false,"enablePublicStun":false}`)
	if err := os.WriteFile(filepath.Join(config.StateDir, "net_prefs.json"), prefs, 0o600); err != nil {
		t.Fatal(err)
	}
	daemon, err := netd.NewDaemon(t.Context(), config)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = daemon.Close() })
	if config.ConnService == nil {
		daemon.SetOwnerUserForTest(proto.UserInfo{ID: "fixture-owner"})
	}
	if err := daemon.Start(); err != nil {
		t.Fatal(err)
	}
}

func runScenario(t *testing.T, scenario, socket, identity string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	script := filepath.Join(os.Getenv("AIRTTY_E2E_SELFTEST_SCRIPTS"), "conn-"+scenario+".sh")
	cmd := exec.CommandContext(ctx, script)
	cmd.Env = slices.DeleteFunc(os.Environ(), func(entry string) bool {
		return strings.HasPrefix(entry, "AIRTTY_E2E_")
	})
	cmd.Env = append(cmd.Env,
		"AIRTTY_E2E_CONTROL_SOCKET="+socket,
		"AIRTTY_E2E_HOST="+fixtureHost,
		"AIRTTY_E2E_USER=fixture",
		"AIRTTY_E2E_IDENTITY_FILE="+identity,
		"AIRTTY_E2E_IDENTITY_AGENT=none",
	)
	output, err := cmd.CombinedOutput()
	if err != nil || !bytes.HasSuffix(output, []byte("\nPASS\n")) {
		t.Fatalf("%s: %v\n%s", script, err, output)
	}
	t.Logf("%s\n%s", filepath.Base(script), output)
}

func executable(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0
}

func writeSecurityKeyFixture(t *testing.T, dir string) string {
	t.Helper()
	// A public-only, synthetic security key takes the production FIDO2 fallback
	// path. The loopback fixture doesn't request authentication or touch a token.
	public, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	wire := ssh.Marshal(struct {
		Type        string
		Key         []byte
		Application string
	}{ssh.KeyAlgoSKED25519, public, "ssh:airtty-selftest"})
	key, err := ssh.ParsePublicKey(wire)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "id_selftest_sk.pub")
	if err := os.WriteFile(path, ssh.MarshalAuthorizedKey(key), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func startSSHServer(t *testing.T) (net.Listener, ssh.Signer) {
	t.Helper()
	return startSSHFixture(t, &ssh.ServerConfig{NoClientAuth: true}, nil, serveEcho, nil)
}

func startSSHFixture(t *testing.T, config *ssh.ServerConfig, onAccept func(), serveChannel func(ssh.Channel, <-chan *ssh.Request), serveDirectTCP func(ssh.NewChannel)) (net.Listener, ssh.Signer) {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	config.AddHostKey(signer)
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			if onAccept != nil {
				onAccept()
			}
			go serveSSH(raw, config, serveChannel, serveDirectTCP)
		}
	}()
	return listener, signer
}

func serveSSH(raw net.Conn, config *ssh.ServerConfig, serveChannel func(ssh.Channel, <-chan *ssh.Request), serveDirectTCP func(ssh.NewChannel)) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(time.Minute))
	connection, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	defer connection.Close()
	go ssh.DiscardRequests(requests)
	for channel := range channels {
		if channel.ChannelType() == "direct-tcpip" && serveDirectTCP != nil {
			go serveDirectTCP(channel)
			continue
		}
		if channel.ChannelType() != "session" {
			_ = channel.Reject(ssh.UnknownChannelType, "only session channels are supported")
			continue
		}
		out, requests, err := channel.Accept()
		if err == nil {
			go serveChannel(out, requests)
		}
	}
}

var echoMarker = regexp.MustCompile(`^echo (airtty-e2e-[0-9a-f]{32})\n$`)

func serveEcho(channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	for request := range requests {
		var argv struct{ Command string }
		if request.Type != "exec" || ssh.Unmarshal(request.Payload, &argv) != nil ||
			(argv.Command != "sh -s" && argv.Command != "LC_ALL=C sh -s") {
			_ = request.Reply(false, nil)
			continue
		}
		_ = request.Reply(true, nil)
		data, readErr := io.ReadAll(io.LimitReader(channel, 128))
		match := echoMarker.FindSubmatch(data)
		var status uint32
		if readErr == nil && match != nil {
			_, _ = fmt.Fprintln(channel, string(match[1]))
		} else {
			status = 2
		}
		_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
		return
	}
}
