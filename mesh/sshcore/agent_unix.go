//go:build unix && !ios

package sshcore

import (
	"net"
	"os"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

func collectAgentSigners() ([]ssh.Signer, func(), bool) {
	sock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK"))
	if sock == "" {
		return nil, nil, false
	}
	conn, err := net.DialTimeout("unix", sock, 1500*time.Millisecond)
	if err != nil {
		return nil, nil, false
	}
	ag := agent.NewClient(conn)
	signers, err := ag.Signers()
	if err != nil {
		_ = conn.Close()
		return nil, nil, false
	}
	closer := func() {
		_ = conn.Close()
	}
	return signers, closer, true
}
