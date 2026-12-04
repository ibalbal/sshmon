//go:build !unix || ios

package sshcore

import "golang.org/x/crypto/ssh"

type AgentSocketCandidate struct {
	Kind string `json:"kind"`
	Path string `json:"path"`
}

func DiscoverAgentSockets() []AgentSocketCandidate {
	return nil
}

func collectAgentSigners() ([]ssh.Signer, func(), bool) {
	return nil, nil, false
}

func collectAgentSignersWithConfig(_ string) ([]ssh.Signer, func(), bool) {
	return nil, nil, false
}
