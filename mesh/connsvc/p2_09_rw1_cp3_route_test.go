package connsvc

import (
	"context"
	"encoding/pem"
	"net"

	"sync/atomic"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const cp3Peer = "peer-cp3"

type cp3HostFixture struct {
	s      *Service
	srv    *p209SSHServer
	online atomic.Bool // the peer advertises metrics and SFTP
	target conn.ConnectionTarget
}

// newCP3HostFixture serves the peer's own SSH (HOST_SSH) from a password
// server; the peer's native services are online only when online is set.
func newCP3HostFixture(t *testing.T) *cp3HostFixture {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	mem := newP209MemNet()
	f := &cp3HostFixture{}
	f.srv = startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.90:22", user: "ops", passwords: []string{"pw-host"}, mem: mem})
	f.s = newHTTPContractService(t, Hooks{
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			if id != cp3Peer {
				return conn.PeerRouteState{}, false
			}
			on := f.online.Load()
			return conn.PeerRouteState{Online: true, Direct: true, SupportsPeerMetrics: on, SupportsPeerPTY: on}, true
		},
		DialPeerHostSSH: func(ctx context.Context, peerID string) (net.Conn, error) {
			return mem.Dial(ctx, "198.51.100.90:22")
		},
		DialTCP: func(ctx context.Context, _, a string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, a)
			return c, bypass.Bound{}, err
		},
	})
	if err := f.s.trust.Accept(sshcore.HostSSHKnownHostAlias(cp3Peer), 22, f.srv.hostKey, false); err != nil {
		t.Fatal(err)
	}
	f.target = conn.ConnectionTarget{ServerID: "srv-cp3-host", PeerService: proto.PeerServiceHostSSH, PeerNodeID: cp3Peer, Username: "ops", AuthMethod: "password"}
	return f
}

// cp3SKPrivateKey is an OpenSSH private key container of a FIDO2
// (sk-ssh-ed25519) key; only its body says so.
func cp3SKPrivateKey(t *testing.T) string {
	t.Helper()
	body := []byte("openssh-key-v1\x00\x00\x00\x00\x04none\x00\x00\x00\x04none\x00\x00\x00\x00\x00\x00\x00\x01" +
		"\x00\x00\x00\x1ask-ssh-ed25519@openssh.com")
	return string(pem.EncodeToMemory(&pem.Block{Type: "OPENSSH PRIVATE KEY", Bytes: body}))
}
