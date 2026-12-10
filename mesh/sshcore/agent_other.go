//go:build !unix || ios

package sshcore

import (
	"context"

	"golang.org/x/crypto/ssh"
)

type AgentSocketCandidate struct {
	Kind string `json:"kind"`
	Path string `json:"path"`
}

func DiscoverAgentSockets() []AgentSocketCandidate {
	return nil
}

func resolveIdentityAgentSocketPaths(string) []string { return nil }

func AgentContainsKeys(context.Context, string, []ssh.PublicKey) bool { return false }

func collectAgentSigners() ([]ssh.Signer, func(), bool) {
	return nil, nil, false
}

func collectAgentSignersWithConfig(_ string) ([]ssh.Signer, func(), bool) {
	return nil, nil, false
}
