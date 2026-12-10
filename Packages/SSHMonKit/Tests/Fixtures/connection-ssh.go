// A loopback SSH fixture for the Swift client's real netd integration test.
// As in mesh/internal/testkit/e2e, a fresh host key is trusted just for this run.
package main

import (
	"bufio"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"strings"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: connection-ssh <readiness-file>")
	}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	check(err)
	signer, err := ssh.NewSignerFromKey(key)
	check(err)
	config := &ssh.ServerConfig{
		PasswordCallback: func(meta ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if meta.User() != "fixture" || string(password) != "loopback-fixture-password" {
				return nil, fmt.Errorf("invalid fixture credentials")
			}
			return nil, nil
		},
	}
	config.AddHostKey(signer)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	check(err)
	defer listener.Close()

	ready := struct {
		Port      int    `json:"port"`
		PublicKey string `json:"publicKey"`
	}{listener.Addr().(*net.TCPAddr).Port, strings.TrimSpace(string(ssh.MarshalAuthorizedKey(signer.PublicKey())))}
	data, err := json.Marshal(ready)
	check(err)
	check(os.WriteFile(os.Args[1]+".tmp", data, 0600))
	check(os.Rename(os.Args[1]+".tmp", os.Args[1]))
	for {
		raw, err := listener.Accept()
		check(err)
		go serveSSH(raw, config)
	}
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}

func serveSSH(raw net.Conn, config *ssh.ServerConfig) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(time.Minute))
	connection, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	defer connection.Close()
	go ssh.DiscardRequests(requests)
	for channel := range channels {
		if channel.ChannelType() != "session" {
			_ = channel.Reject(ssh.UnknownChannelType, "fixture accepts only session channels")
			continue
		}
		stream, requests, err := channel.Accept()
		if err == nil {
			go serveSession(stream, requests)
		}
	}
}

func serveSession(stream ssh.Channel, requests <-chan *ssh.Request) {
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
			if ssh.Unmarshal(request.Payload, &argv) != nil ||
				(argv.Command != "sh -s" && argv.Command != "LC_ALL=C sh -s") {
				_ = request.Reply(false, nil)
				continue
			}
			_ = request.Reply(true, nil)
			command, err := io.ReadAll(io.LimitReader(stream, 4096))
			status := uint32(2)
			script := strings.TrimSpace(string(command))
			if err == nil && script == "airtty fixture monitor" {
				_, _ = fmt.Fprintln(stream, "SM2\t"+`{"kind":"basic","sequence":1,"uptime":42,"bootID":"fixture","hostname":"loopback-fixture","coreCount":2,"cpuPercent":17}`)
				status = 0
			} else if marker, ok := strings.CutPrefix(script, "echo "); err == nil && ok {
				_, _ = fmt.Fprintln(stream, marker)
				status = 0
			}
			_, _ = stream.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
			return
		default:
			_ = request.Reply(false, nil)
		}
	}
}
