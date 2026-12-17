//go:build darwin

package connsvc

import (
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/ptyhost"
)

var (
	helperBuildOnce sync.Once
	helperBuildDir  string
	helperBuildErr  error
	helperBuildLog  []byte
)

func TestMain(m *testing.M) {
	code := m.Run()
	if helperBuildDir != "" {
		_ = os.RemoveAll(helperBuildDir)
	}
	os.Exit(code)
}

func newOpenSSHIntegration(t *testing.T, _ string, hooks Hooks) (*Service, *httptest.Server) {
	t.Helper()
	sshPath := conn.NewOpenSSHConfigResolver().Executable()
	if _, err := exec.LookPath(sshPath); err != nil {
		t.Skipf("local OpenSSH binary unavailable: %v", err)
	}
	helperBuildOnce.Do(func() {
		helperBuildDir, helperBuildErr = os.MkdirTemp("/tmp", "airtty-3d-netd-")
		if helperBuildErr != nil {
			return
		}
		cmd := exec.Command("go", "build", "-o", filepath.Join(helperBuildDir, "netd"), "./netd/cmd/sshmon-netd")
		cmd.Dir = ".."
		helperBuildLog, helperBuildErr = cmd.CombinedOutput()
	})
	if helperBuildErr != nil {
		t.Fatalf("build netd helper: %v\n%s", helperBuildErr, helperBuildLog)
	}
	dir, err := os.MkdirTemp("/tmp", "airtty-3d-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	hooks.Caps.OpenSSH = true
	if hooks.SSHConfig == nil {
		hooks.SSHConfig = streamOpenSSHResolver{}
	}
	hooks.StateDir = dir
	hooks.Executable = filepath.Join(helperBuildDir, "netd")
	hooks.ControlSocket = filepath.Join(dir, "netd.sock")
	if hooks.PTYHost == nil {
		hooks.PTYHost = ptyhost.NewHost()
	}
	listener, err := net.Listen("unix", hooks.ControlSocket)
	if err != nil {
		t.Fatal(err)
	}
	s, err := New(hooks)
	if err != nil {
		_ = listener.Close()
		t.Fatal(err)
	}
	declareTestInstance(t, s, "primary")
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case openssh.InternalAskpassPath, openssh.InternalDialPath:
			if r.Header.Get(openssh.HelperTokenHeader) == "" || r.Header.Values("AirTTY-Protocol") != nil ||
				r.Header.Values("X-SSHMon-Control-Token") != nil {
				t.Errorf("unexpected control headers or missing helper credential on %s", r.URL.Path)
			}
			t.Logf("%s %s AirTTY-Protocol absent, helper credential only", r.Method, r.URL.Path)
		}
		s.Handler().ServeHTTP(w, r)
	}))
	_ = server.Listener.Close()
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	t.Cleanup(s.Close)
	return s, server
}

func sshFixtureTarget(addr string) conn.ConnectionTarget {
	host, port, _ := net.SplitHostPort(addr)
	number, _ := strconv.Atoi(port)
	return conn.ConnectionTarget{Host: host, Port: number, Username: "fixture", ServerID: "fixture", SSHConfigAlias: "fixture"}
}

func seedSSHFixtureTrust(t *testing.T, s *Service, target conn.ConnectionTarget, key ssh.PublicKey) {
	t.Helper()
	host, port, scope := conn.TrustName(target)
	if err := s.trust.AcceptWithScope(host, port, key, false, scope); err != nil {
		t.Fatal(err)
	}
}
