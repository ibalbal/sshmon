package connsvc

import (
	"context"
	"net"
	"os"
	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"strings"
	"testing"
)

type cp2Fixture struct {
	s      *Service
	srv    *p209SSHServer
	mem    *p209MemNet
	target conn.ConnectionTarget
}

func newCP2Fixture(t *testing.T, addr string, spec p209SSHServerSpec, target conn.ConnectionTarget) *cp2Fixture {
	t.Helper()
	if os.Getenv("HOME") == "" || !strings.HasPrefix(os.Getenv("HOME"), os.TempDir()) {
		t.Setenv("HOME", t.TempDir())
	}
	t.Setenv("SSH_AUTH_SOCK", "")
	mem := newP209MemNet()
	spec.addr, spec.mem = addr, mem
	if spec.user == "" {
		spec.user = "ops"
	}
	srv := startP209SSHServer(t, spec)
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, a string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, a)
			return c, bypass.Bound{}, err
		},
	})
	host, _, _ := net.SplitHostPort(addr)
	if err := s.trust.Accept(host, 22, srv.hostKey, true); err != nil {
		t.Fatal(err)
	}
	target.Host, target.Port, target.Username = host, 22, spec.user
	return &cp2Fixture{s: s, srv: srv, mem: mem, target: target}
}
