//go:build darwin

package connsvc

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
)

func requireR34OpenSSH(t *testing.T) {
	t.Helper()
	for _, path := range []string{conn.NewOpenSSHConfigResolver().Executable(), "/usr/sbin/sshd"} {
		if _, err := exec.LookPath(path); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("SSH_AUTH_SOCK", "")
}

// Each -W connects to one loopback port, relayed to a single inetd sshd.
// The previous hop's PermitOpen allows only this destination.
func r34Relay(t *testing.T, peer net.Conn) int {
	t.Helper()
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		defer peer.Close()
		go io.Copy(peer, c)
		io.Copy(c, peer)
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

func TestP209R34ProxyJumpCertificate(t *testing.T) {
	requireR34OpenSSH(t)
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	write := func(name, contents string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	_, jumpPub, jumpPEM := generateP209Key(t, "jump", "")
	jumpKey := write("jump", jumpPEM)
	authorized := write("jump.pub", string(ssh.MarshalAuthorizedKey(jumpPub)))
	_, clientPub, clientPEM := generateP209Key(t, "client", "R34_ENCRYPTED_4a90c2")
	ca, caPub, _ := generateP209Key(t, "ca", "")
	cert := signP209UserCert(t, ca, clientPub, u.Username, "R34_CERT_729c6e")
	caFile := write("ca.pub", string(ssh.MarshalAuthorizedKey(caPub)))
	var hostKeys [3]ssh.PublicKey
	start := func(index, nextPort int) net.Conn {
		name := fmt.Sprintf("leg-%d", index)
		_, pub, pem := generateP209Key(t, name, "")
		hostKeys[index] = pub
		config := fmt.Sprintf(`HostKey %q
StrictModes no
UsePAM no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitUserRC no
AllowAgentForwarding no
X11Forwarding no
`, write(name, pem))
		if nextPort == 0 {
			config += fmt.Sprintf("AuthorizedKeysFile none\nTrustedUserCAKeys %q\nDisableForwarding yes\nForceCommand /bin/echo \"$SSH_CONNECTION\"\n", caFile)
		} else {
			config += fmt.Sprintf("AuthorizedKeysFile %q\nAllowTcpForwarding local\nPermitOpen 127.0.0.1:%d\nMaxSessions 0\n", authorized, nextPort)
		}
		return cp4SSHDPair(t, write(name+".conf", config), filepath.Join(dir, name+".log"))
	}
	dstPort := r34Relay(t, start(2, 0))
	secondPort := r34Relay(t, start(1, dstPort))
	first := start(0, secondPort)
	firstPort := first.RemoteAddr().(*net.TCPAddr).Port
	config := write("ssh_config", fmt.Sprintf(`Host r34-dst
 Port %d
 ProxyJump r34-first,r34-second
Host r34-first
 Port %d
 IdentityFile %q
Host r34-second
 Port %d
 IdentityFile %q
Host *
 HostName 127.0.0.1
 User %s
 IdentityAgent none
`, dstPort, firstPort, jumpKey, secondPort, jumpKey, u.Username))
	var dials atomic.Int32
	s, _ := newOpenSSHIntegration(t, first.RemoteAddr().String(), Hooks{
		SSHConfig: conn.NewOpenSSHConfigResolver(conn.WithSSHConfigFile(config)),
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			if dials.Add(1) != 1 || addr != first.RemoteAddr().String() {
				return nil, bypass.Bound{}, fmt.Errorf("unexpected first hop %s", addr)
			}
			return first, bypass.Bound{}, nil
		},
	})
	target := conn.ConnectionTarget{ServerID: "r34-dst", SSHConfigAlias: "r34-dst", Engine: conn.EnginePreferOpenSSH, AuthMethod: "privateKey",
		InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519, PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(clientPub))), HasCertificate: true, CertificateFingerprint: p209CertificateFingerprint(t, cert)}}
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	resolved := plan.Target
	if !slices.Equal(plan.OpenSSHJumpAliases(), []string{"r34-first", "r34-second"}) || len(resolved.JumpChain) != 2 || resolved.Host != "127.0.0.1" || resolved.Port != dstPort || resolved.Username != u.Username {
		t.Fatal("incorrect ssh_config alias resolution")
	}
	for i, want := range []int{firstPort, secondPort} {
		h, p, scope := conn.TrustNameForHop(resolved, i)
		if p != want || resolved.JumpChain[i].Host != "127.0.0.1" {
			t.Fatalf("incorrect hop %d", i)
		}
		if err := s.trust.AcceptWithScope(h, p, hostKeys[i], false, scope); err != nil {
			t.Fatal(err)
		}
	}
	seedSSHFixtureTrust(t, s, resolved, hostKeys[2])
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: clientPEM, Passphrase: "R34_ENCRYPTED_4a90c2", CertificatePEM: cert}})
	cp4SSHDExec(t, s, conn.TicketRequest{Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "echo connected"}})
	if dials.Load() != 1 {
		t.Fatalf("got %d outer dials", dials.Load())
	}
}

func TestP209R34CancelDial(t *testing.T) {
	requireR34OpenSSH(t)
	started, stopped := make(chan struct{}), make(chan struct{})
	const addr = "127.0.0.1:2249"
	s, _ := newOpenSSHIntegration(t, addr, Hooks{DialTCP: func(ctx context.Context, _, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		close(started)
		<-ctx.Done()
		close(stopped)
		return nil, bypass.Bound{}, ctx.Err()
	}})
	target := sshFixtureTarget(addr)
	target.Engine = conn.EnginePreferOpenSSH
	plan, err := s.planner.Plan(t.Context(), target)
	if err != nil {
		t.Fatal(err)
	}
	entry := &session{id: "r34-cancel", target: plan.Target, plan: plan}
	attachOpenSSHBusiness(t, s, entry)
	defer entry.business.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := s.runOpenSSHMaintenance(ctx, entry.id, entry.plan, entry.business, true, openssh.Command, "true", "")
		done <- err
	}()
	select {
	case <-started:
	case err := <-done:
		t.Fatalf("exited before dialing: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("helper never dialed")
	}
	cancel()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("canceled master succeeded")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("master survived cancellation")
	}
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("dial survived cancellation")
	}
}
