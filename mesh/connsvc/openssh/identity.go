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

func identityArguments(args []string, target conn.ConnectionTarget, ep conn.EndpointCredentials, stage, filePrefix string) ([]string, []string, error) {
	if len(target.ExternalKeys) != 0 {
		return nil, nil, fmt.Errorf("%w: OpenSSH cannot use an app-owned external signing key", conn.ErrOpenSSHUnsupported)
	}
	switch strings.ToLower(strings.TrimSpace(target.AuthMethod)) {
	case "password":
		return append(args, "-o", "LogLevel=VERBOSE", "-o", "PreferredAuthentications=password",
			"-o", "KbdInteractiveAuthentication=no", "-o", "PubkeyAuthentication=no"), nil, nil
	case "privatekey":
		args = append(args, "-o", "PreferredAuthentications=publickey,keyboard-interactive", "-o", "IdentitiesOnly=yes")
	}
	var tempFiles []string
	identity := sshcore.ExpandPath(target.PrivateKeyPath)
	if ep.PrivateKeyPEM != "" {
		identity = filepath.Join(stage, filePrefix+".key")
		if err := writeIdentity(identity, ep.PrivateKeyPEM); err != nil {
			return nil, tempFiles, err
		}
		tempFiles = append(tempFiles, identity)
	}
	identities := append([]string{identity}, target.IdentityFiles...)
	seen := make(map[string]bool)
	for _, path := range identities {
		path = sshcore.ExpandPath(path)
		if path == "" || seen[path] {
			continue
		}
		if strings.ContainsAny(path, "\x00\r\n") {
			return nil, tempFiles, fmt.Errorf("%w: invalid OpenSSH identity file", conn.ErrInvalidTarget)
		}
		args = append(args, "-i", path)
		seen[path] = true
	}
	if agent := target.IdentityAgent; agent != "" {
		if strings.ContainsAny(agent, "\x00\r\n") {
			return nil, tempFiles, fmt.Errorf("%w: invalid OpenSSH identity agent", conn.ErrInvalidTarget)
		}
		args = append(args, "-o", "IdentityAgent="+configLiteral(agent))
	}
	cert := sshcore.ExpandPath(target.CertificatePath)
	if ep.CertificatePEM != "" {
		cert = filepath.Join(stage, filePrefix+"-cert.pub")
		if err := writeIdentity(cert, ep.CertificatePEM); err != nil {
			return nil, tempFiles, err
		}
		tempFiles = append(tempFiles, cert)
	}
	if cert != "" {
		if !validConfigLiteral(cert) {
			return nil, tempFiles, fmt.Errorf("%w: invalid OpenSSH certificate file", conn.ErrInvalidTarget)
		}
		args = append(args, "-o", "CertificateFile="+configLiteral(strings.ReplaceAll(cert, "%", "%%")))
	}
	return args, tempFiles, nil
}

// Resolve agent discovery once so the control key and command line refer to
// the same sockets even if the available agents change during preparation.
func resolveIdentityAgents(target conn.ConnectionTarget) conn.ConnectionTarget {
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
	buf := []byte(strings.TrimSpace(value) + "\n")
	defer clear(buf)
	return os.WriteFile(path, buf, 0o600)
}
