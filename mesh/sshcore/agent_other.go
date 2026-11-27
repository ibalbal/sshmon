//go:build !unix || ios

package sshcore

import "golang.org/x/crypto/ssh"

func collectAgentSigners() ([]ssh.Signer, func(), bool) {
	return nil, nil, false
}
