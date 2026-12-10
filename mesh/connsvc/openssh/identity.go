package openssh

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func identityArguments(args []string, target conn.Target, stage, filePrefix string) ([]string, error) {
	if len(target.ExternalKeys) != 0 {
		return nil, fmt.Errorf("%w: OpenSSH cannot use an app-owned external signing key", conn.ErrOpenSSHUnsupported)
	}
	switch strings.ToLower(strings.TrimSpace(target.AuthMethod)) {
	case "password":
		return append(args, "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"), nil
	case "privatekey":
		args = append(args, "-o", "PreferredAuthentications=publickey,keyboard-interactive", "-o", "IdentitiesOnly=yes")
	}
	identity := sshcore.ExpandPath(target.PrivateKeyPath)
	if target.PrivateKeyPEM != "" {
		identity = filepath.Join(stage, filePrefix+".key")
		if err := writeIdentity(identity, target.PrivateKeyPEM); err != nil {
			return nil, err
		}
	}
	identities := append([]string{identity}, target.IdentityFiles...)
	seen := make(map[string]bool)
	for _, path := range identities {
		path = sshcore.ExpandPath(path)
		if path == "" || seen[path] {
			continue
		}
		if strings.ContainsAny(path, "\x00\r\n") {
			return nil, fmt.Errorf("%w: invalid OpenSSH identity file", conn.ErrInvalidTarget)
		}
		args = append(args, "-i", path)
		seen[path] = true
	}
	if agent := target.IdentityAgent; agent != "" {
		if strings.ContainsAny(agent, "\x00\r\n") {
			return nil, fmt.Errorf("%w: invalid OpenSSH identity agent", conn.ErrInvalidTarget)
		}
		args = append(args, "-o", "IdentityAgent="+configLiteral(agent))
	}
	cert := sshcore.ExpandPath(target.CertificatePath)
	if target.CertificatePEM != "" {
		cert = filepath.Join(stage, filePrefix+"-cert.pub")
		if err := writeIdentity(cert, target.CertificatePEM); err != nil {
			return nil, err
		}
	}
	if cert != "" {
		if !validConfigLiteral(cert) {
			return nil, fmt.Errorf("%w: invalid OpenSSH certificate file", conn.ErrInvalidTarget)
		}
		args = append(args, "-o", "CertificateFile="+configLiteral(strings.ReplaceAll(cert, "%", "%%")))
	}
	return args, nil
}

// Resolve agent discovery once so the control key and command line refer to
// the same sockets even if the available agents change during preparation.
func resolveIdentityAgents(target conn.Target) conn.Target {
	target.IdentityAgent = identityAgent(target.IdentityAgent)
	target.JumpChain = slices.Clone(target.JumpChain)
	for index := range target.JumpChain {
		hop := &target.JumpChain[index]
		hop.IdentityAgent = identityAgent(hop.IdentityAgent)
	}
	return target
}

func identityAgent(spec string) string {
	switch kind := strings.ToLower(strings.TrimSpace(spec)); kind {
	case "none":
		return "none"
	case "ssh_auth_sock":
		return "SSH_AUTH_SOCK"
	case "auto", "1password", "secretive":
		for _, candidate := range sshcore.DiscoverAgentSockets() {
			if kind == "auto" || candidate.Kind == kind {
				return candidate.Path
			}
		}
		return "none"
	default:
		return sshcore.ExpandPath(spec)
	}
}

func writeIdentity(path, value string) error {
	value = strings.TrimSpace(value) + "\n"
	return os.WriteFile(path, []byte(value), 0o600)
}
