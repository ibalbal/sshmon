package openssh

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

type endpointIdentity struct {
	Host, Username, Alias, AuthMethod string
	Port                              int
	KeyPath, CertificatePath, Agent   string
	AgentSocket                       string
	IdentityFiles                     []string
	Key, Certificate                  [32]byte
	Password, Passphrase              [32]byte
}

type hopIdentity struct {
	ID       string
	Endpoint endpointIdentity
}

func (m *MasterManager) controlPath(opts Options) (string, error) {
	target := opts.Target
	server := target.ServerID
	if server == "" {
		host, port, _ := conn.TrustName(target)
		server = strings.Join([]string{host, strconv.Itoa(port), target.Username, target.PeerNodeID}, "\x00")
	}
	dir := filepath.Join(m.dir, digest(server, serverDirBytes/2))
	if err := privateDirectory(dir); err != nil {
		return "", err
	}
	key := struct {
		Server, Peer, Service string
		Target                endpointIdentity
		Hops                  []hopIdentity
		DialCommand           [32]byte
	}{
		Server: server, Peer: target.PeerNodeID, Service: string(target.PeerService),
		Target: m.endpointKey(target), DialCommand: m.credentialDigest(target.DialCommand),
	}
	for index, hop := range target.JumpChain {
		endpoint := targetForHop(opts, index, hop)
		endpoint.Password, endpoint.Passphrase = hop.Password, hop.Passphrase
		key.Hops = append(key.Hops, hopIdentity{hop.ID, m.endpointKey(endpoint)})
	}
	// Encode field boundaries explicitly. Credentials enter the identity only
	// as keyed digests so the socket name alone cannot verify guesses.
	encoded, err := json.Marshal(key)
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, digest(string(encoded), controlHashBytes/2)), nil
}

func (m *MasterManager) endpointKey(target conn.Target) endpointIdentity {
	key := endpointIdentity{
		Host: effectiveHost(target), Port: effectivePort(target.Port),
		Username: target.Username, Alias: target.SSHConfigAlias,
		AuthMethod: strings.ToLower(strings.TrimSpace(target.AuthMethod)),
		KeyPath:    sshcore.ExpandPath(target.PrivateKeyPath), CertificatePath: sshcore.ExpandPath(target.CertificatePath),
		Agent:       target.IdentityAgent,
		Key:         m.credentialDigest(strings.TrimSpace(target.PrivateKeyPEM)),
		Certificate: sha256.Sum256([]byte(strings.TrimSpace(target.CertificatePEM))),
		Password:    m.credentialDigest(target.Password),
		Passphrase:  m.credentialDigest(target.Passphrase),
	}
	if key.Agent == "" || key.Agent == "SSH_AUTH_SOCK" {
		key.AgentSocket = os.Getenv("SSH_AUTH_SOCK")
	}
	for _, path := range target.IdentityFiles {
		key.IdentityFiles = append(key.IdentityFiles, sshcore.ExpandPath(path))
	}
	return key
}

func (m *MasterManager) credentialDigest(value string) [sha256.Size]byte {
	mac := hmac.New(sha256.New, m.controlKey[:])
	_, _ = mac.Write([]byte(value))
	return [sha256.Size]byte(mac.Sum(nil))
}
