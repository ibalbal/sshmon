package openssh

import (
	"bytes"
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/conn"
)

func TestExplicitPasswordRejectsZeroQuestionKeyboardInteractive(t *testing.T) {
	binary := testOpenSSH(t)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	var passwords, interactive atomic.Int32
	config := &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if string(password) == "fixture" {
				passwords.Add(1)
			}
			return nil, errors.New("password rejected")
		},
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, _ ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			interactive.Add(1)
			return nil, nil
		},
	}
	key := testHostKey(t)
	config.AddHostKey(key)
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			go serveKnownHostsConn(raw, config)
		}
	}()
	dir := t.TempDir()
	hosts, helper := filepath.Join(dir, "known_hosts"), filepath.Join(dir, "askpass")
	if err := os.WriteFile(hosts, []byte(knownhosts.Line([]string{listener.Addr().String()}, key.PublicKey())+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(helper, []byte("#!/bin/sh\necho fixture\n"), 0700); err != nil {
		t.Fatal(err)
	}
	target := conn.ConnectionTarget{Host: "127.0.0.1", Port: listener.Addr().(*net.TCPAddr).Port, Username: "fixture", AuthMethod: "password"}
	args, _, err := endpointArguments(target, conn.EndpointCredentials{}, "", hosts, "", "none", dir, "target")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, append(args, "-T", target.Host, "true")...)
	cmd.Env = append(os.Environ(), "SSH_ASKPASS_REQUIRE=force", "SSH_ASKPASS="+helper)
	output, err := cmd.CombinedOutput()
	if err == nil || ctx.Err() != nil || passwords.Load() != 1 || interactive.Load() != 0 {
		t.Fatalf("ssh=%v, password=%d, keyboard-interactive=%d, output=%s", err, passwords.Load(), interactive.Load(), output)
	}
	for _, option := range []string{"PreferredAuthentications=password", "KbdInteractiveAuthentication=no", "PubkeyAuthentication=no"} {
		if !slices.Contains(args, option) {
			t.Errorf("missing %s", option)
		}
	}
}

func TestPasswordMethodProven(t *testing.T) {
	const valid = "Authenticated to fixture ([127.0.0.1]:2222) using \"password\".\r\n"
	const none = "Authenticated to fixture (via proxy) using \"none\".\r\n"
	for _, tc := range []struct {
		label, text string
		want        bool
	}{
		{"password", "warning\n" + valid, true},
		{"none", none, false},
		{"missing", "warning\n", false},
		{"incomplete", valid[:len(valid)-2], false},
		{"ambiguous", valid + none, false},
		{"other", "Authenticated to fixture using \"publickey\".\n", false},
	} {
		raw := []byte(tc.text)
		if got := consumePasswordProof(raw); got != tc.want || bytes.Contains(raw, []byte("fixture")) {
			t.Errorf("%s: proof %t, expected %t with no exposed diagnostic", tc.label, got, tc.want)
		}
	}
}
