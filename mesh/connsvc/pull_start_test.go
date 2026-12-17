package connsvc

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/sshcore"
)

// Pause after sampling the caller's cancellation state, before exec.Start.
type beforeExec struct {
	context.Context
	checked func()
}

func (c beforeExec) Err() error {
	err := c.Context.Err()
	c.checked()
	return err
}

func TestRealSSHDInvalidateBeforeMuxStart(t *testing.T) {
	if _, err := os.Stat("/usr/sbin/sshd"); err != nil && os.Getenv("AIRTTY_P209_REQUIRE_REAL_SSHD") != "1" {
		t.Skip(err)
	}
	dir := t.TempDir()
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	write := func(name, data string) string {
		file := filepath.Join(dir, name)
		if err := os.WriteFile(file, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		return file
	}
	_, host, hostPEM := generateP209Key(t, "host", "")
	_, pub, keyPEM := generateP209Key(t, "client", "")
	marker := filepath.Join(dir, "ran")
	config := write("config", fmt.Sprintf("HostKey %q\nAuthorizedKeysFile %q\nStrictModes no\nUsePAM no\nAuthenticationMethods publickey\nPermitUserRC no\nDisableForwarding yes\nForceCommand /bin/sh %q\n", write("host", hostPEM), write("authorized", string(ssh.MarshalAuthorizedKey(pub))), write("handler", fmt.Sprintf("if [ \"$SSH_ORIGINAL_COMMAND\" = hold ]; then echo READY; cat; else touch %q; fi\n", marker))))
	peer := cp4SSHDPair(t, config, filepath.Join(dir, "log"))
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		c, e := l.Accept()
		if e != nil {
			return
		}
		defer c.Close()
		go io.Copy(peer, c)
		io.Copy(c, peer)
	}()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	socketDir, err := os.MkdirTemp("/tmp", "mux-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(socketDir)
	socket := filepath.Join(socketDir, "s")
	port := l.Addr().(*net.TCPAddr).Port
	known := write("known", fmt.Sprintf("[127.0.0.1]:%d %s", port, ssh.MarshalAuthorizedKey(host)))
	args := []string{"-F", "/dev/null", "-S", socket, "-p", fmt.Sprint(port), "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-i", write("key", keyPEM), "-o", "UserKnownHostsFile=" + known, "-l", u.Username}
	master := exec.CommandContext(ctx, "/usr/bin/ssh", append(args, "-M", "127.0.0.1", "hold")...)
	master.Stderr = os.Stderr
	in, _ := master.StdinPipe()
	out, _ := master.StdoutPipe()
	if err := master.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { in.Close(); master.Wait() }()
	if line, err := bufio.NewReader(out).ReadString('\n'); line != "READY\n" || err != nil {
		t.Fatalf("master %q %v", line, err)
	}
	pool := sshcore.NewPool()
	defer pool.Close()
	owner, err := pool.BeginBusiness(sshcore.ConnectionRequest{ServerID: "mux", Host: "127.0.0.1", Port: port, Username: u.Username}, sshcore.DialOptions{})
	if err != nil {
		t.Fatal(err)
	}
	inv := openssh.Invocation{Owner: owner, Executable: "/usr/bin/ssh", Args: append(args, "127.0.0.1", "late"), Reused: true}
	proc, err := inv.Start(beforeExec{ctx, sync.OnceFunc(func() { pool.Invalidate(owner.Key()) })}, nil)
	if proc != nil {
		proc.Wait()
		proc.Close()
	}
	_, statErr := os.Stat(marker)
	if proc != nil || !errors.Is(err, sshcore.ErrScopeInvalidated) || !os.IsNotExist(statErr) {
		t.Fatalf("started=%t command=%t err=%v", proc != nil, statErr == nil, err)
	}
}
