// A loopback SSH fixture for the Swift client's real netd integration test.
// As in mesh/internal/testkit/e2e, a fresh host key is trusted just for this run.
package main

import (
	"bufio"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"sshmon/mesh/sshcore"
)

type sshFixture struct {
	home          string
	deployCommand string
	echoAddress   *net.TCPAddr
}

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: connection-ssh <readiness-file>")
	}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	check(err)
	signer, err := ssh.NewSignerFromKey(key)
	check(err)
	echoListener, err := net.Listen("tcp4", "127.0.0.1:0")
	check(err)
	defer echoListener.Close()
	go func() {
		check(http.Serve(echoListener, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(w, http.MaxBytesReader(w, r.Body, 4096))
		})))
	}()
	fixture := sshFixture{
		home:        filepath.Join(filepath.Dir(os.Args[1]), "fixture-home"),
		echoAddress: echoListener.Addr().(*net.TCPAddr),
	}
	check(os.Mkdir(fixture.home, 0700))
	publicKey := string(ssh.MarshalAuthorizedKey(signer.PublicKey()))
	// The fixture only executes the canonical key installation script in its private home.
	_, err = sshcore.DeployPublicKeyWithCommand(strings.TrimSpace(publicKey), func(command, _ string) (string, error) {
		fixture.deployCommand = command
		return "", nil
	})
	check(err)
	config := &ssh.ServerConfig{
		PasswordCallback: func(meta ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if meta.User() != "fixture" || string(password) != "loopback-fixture-password" {
				return nil, fmt.Errorf("invalid fixture credentials")
			}
			return nil, nil
		},
		PublicKeyCallback: fixture.authorizeKey,
	}
	config.AddHostKey(signer)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	check(err)
	defer listener.Close()

	ready := struct {
		Port      int    `json:"port"`
		PublicKey string `json:"publicKey"`
		EchoPort  int    `json:"echoPort"`
	}{listener.Addr().(*net.TCPAddr).Port, strings.TrimSpace(publicKey), fixture.echoAddress.Port}
	data, err := json.Marshal(ready)
	check(err)
	check(os.WriteFile(os.Args[1]+".tmp", data, 0600))
	check(os.Rename(os.Args[1]+".tmp", os.Args[1]))
	for {
		raw, err := listener.Accept()
		check(err)
		go fixture.serveSSH(raw, config)
	}
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}

func (f sshFixture) authorizeKey(meta ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
	if meta.User() == "fixture" {
		data, err := os.ReadFile(filepath.Join(f.home, ".ssh", "authorized_keys"))
		for err == nil && len(data) != 0 {
			var authorized ssh.PublicKey
			authorized, _, _, data, err = ssh.ParseAuthorizedKey(data)
			if err == nil && bytes.Equal(authorized.Marshal(), key.Marshal()) {
				return nil, nil
			}
		}
	}
	return nil, fmt.Errorf("fixture public key is not installed")
}

// Count server-side attempts independently of the Swift coordinator. No endpoint or
// secret is written, and the optional sidecar lives in the fixture's private home.
func (f sshFixture) traceAuth(event byte) {
	if os.Getenv("AIRTTY_R2_FIXTURE_AUTH_TRACE") != "1" {
		return
	}
	out, err := os.OpenFile(filepath.Join(f.home, "auth.trace"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	check(err)
	_, err = out.Write([]byte{event})
	check(err)
	check(out.Close())
}

func (f sshFixture) serveSSH(raw net.Conn, config *ssh.ServerConfig) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(time.Minute))
	f.traceAuth('S')
	connection, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	f.traceAuth('A')
	defer connection.Close()
	go ssh.DiscardRequests(requests)
	for channel := range channels {
		if channel.ChannelType() == "direct-tcpip" {
			go f.serveForward(channel)
			continue
		}
		if channel.ChannelType() != "session" {
			_ = channel.Reject(ssh.UnknownChannelType, "fixture accepts only session channels")
			continue
		}
		stream, requests, err := channel.Accept()
		if err == nil {
			go f.serveSession(stream, requests)
		}
	}
}

func (f sshFixture) serveForward(channel ssh.NewChannel) {
	var address struct {
		Host       string
		Port       uint32
		OriginHost string
		OriginPort uint32
	}
	if ssh.Unmarshal(channel.ExtraData(), &address) != nil || address.Host != "127.0.0.1" || int(address.Port) != f.echoAddress.Port {
		_ = channel.Reject(ssh.Prohibited, "fixture only forwards to its loopback echo endpoint")
		return
	}
	echo, err := net.DialTCP("tcp4", nil, f.echoAddress)
	if err != nil {
		_ = channel.Reject(ssh.ConnectionFailed, err.Error())
		return
	}
	defer echo.Close()
	stream, requests, err := channel.Accept()
	if err != nil {
		return
	}
	defer stream.Close()
	go ssh.DiscardRequests(requests)
	go func() {
		_, _ = io.Copy(echo, stream)
		_ = echo.CloseWrite()
	}()
	_, _ = io.Copy(stream, echo)
}

func (f sshFixture) serveSession(stream ssh.Channel, requests <-chan *ssh.Request) {
	defer stream.Close()
	for request := range requests {
		switch request.Type {
		case "env", "pty-req", "window-change":
			_ = request.Reply(true, nil)
		case "shell":
			_ = request.Reply(true, nil)
			go ssh.DiscardRequests(requests)
			_, _ = fmt.Fprintln(stream, "pty-ready")
			input := bufio.NewScanner(io.LimitReader(stream, 4096))
			for input.Scan() {
				_, _ = fmt.Fprintln(stream, "pty-reply:"+input.Text())
			}
			return
		case "subsystem":
			var subsystem struct{ Name string }
			if ssh.Unmarshal(request.Payload, &subsystem) != nil || subsystem.Name != "sftp" {
				_ = request.Reply(false, nil)
				continue
			}
			_ = request.Reply(true, nil)
			go ssh.DiscardRequests(requests)
			server := sftp.NewRequestServer(stream, sftp.InMemHandler())
			defer server.Close()
			_ = server.Serve()
			return
		case "exec":
			var argv struct{ Command string }
			if ssh.Unmarshal(request.Payload, &argv) != nil {
				_ = request.Reply(false, nil)
				continue
			}
			switch argv.Command {
			case "uname -srm", "sh -s", "LC_ALL=C sh -s", f.deployCommand:
				_ = request.Reply(true, nil)
				status := f.runCommand(stream, argv.Command)
				_, _ = stream.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
				return
			default:
				_ = request.Reply(false, nil)
			}
		default:
			_ = request.Reply(false, nil)
		}
	}
}

func (f sshFixture) runCommand(stream ssh.Channel, command string) uint32 {
	if command == "uname -srm" {
		_, _ = fmt.Fprintln(stream, "Loopback 1.0 fixture")
		return 0
	}
	input, err := io.ReadAll(io.LimitReader(stream, 256*1024))
	if err != nil {
		return 2
	}
	if command == f.deployCommand {
		child := exec.Command("/bin/sh", "-c", command)
		child.Dir = f.home
		child.Env = []string{"HOME=" + f.home, "PATH=/usr/bin:/bin"}
		child.Stdin = bytes.NewReader(input)
		child.Stdout, child.Stderr = stream, stream.Stderr()
		if child.Run() != nil {
			return 2
		}
		return 0
	}
	script := strings.TrimSpace(string(input))
	// The production Fleet caller uses the OS-dispatch collector. Recognize
	// the script as data only, never execute anything supplied by the client.
	if script == "airtty fixture monitor" || (strings.HasPrefix(script, "case $(uname -s) in") && strings.Contains(script, "/proc/uptime")) {
		_, _ = fmt.Fprintln(stream, "SM2\t"+`{"kind":"basic","sequence":1,"uptime":42,"bootID":"fixture","hostname":"loopback-fixture","coreCount":2,"cpuPercent":17}`)
		return 0
	}
	if marker, ok := strings.CutPrefix(script, "echo "); ok {
		_, _ = fmt.Fprintln(stream, marker)
		return 0
	}
	return 2
}
