package sshcore

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
)

// The pool and ControlMaster identify transports with the same process key.
// It stays in memory and is never written to the control socket directory.
var connectionFingerprintKey = func() [32]byte {
	var key [32]byte
	rand.Read(key[:])
	return key
}()

func normalizedServerKey(req ConnectionRequest) string {
	if sid := strings.TrimSpace(req.ServerID); sid != "" {
		return sid
	}
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		return fmt.Sprintf("%s@%s", strings.TrimSpace(req.Username), HostSSHScopeKey(req.PeerNodeID))
	}
	return fmt.Sprintf("%s@%s:%d", strings.TrimSpace(req.Username), fingerprintHost(req.Host), normalizePort(req.Port))
}

type endpointIdentity struct {
	Host, User, ConfigAlias string
	Port                    int
	Credentials             [sha256.Size]byte
}

func fingerprintHost(host string) string {
	return strings.ToLower(strings.TrimSuffix(strings.TrimPrefix(strings.TrimSpace(host), "["), "]"))
}

func fingerprintEndpoint(hop JumpConfig, alias string) endpointIdentity {
	var files []string
	for _, path := range hop.IdentityFiles {
		if expanded := ExpandPath(path); expanded != "" {
			files = append(files, expanded)
		}
	}
	credentials := struct {
		KeyPath, CertificatePath, Agent        string
		Key, Certificate, Password, Passphrase [sha256.Size]byte
		IdentityFiles, AgentSockets            []string
		ExternalKeys                           []ExternalKeySpec
	}{
		KeyPath: ExpandPath(hop.PrivateKeyPath), Key: fingerprintDigest([]byte(strings.TrimSpace(hop.PrivateKeyPEM))),
		CertificatePath: ExpandPath(hop.CertificatePath), Certificate: fingerprintDigest([]byte(strings.TrimSpace(hop.CertificatePEM))),
		Password: fingerprintDigest([]byte(hop.Password)), Passphrase: fingerprintDigest([]byte(hop.Passphrase)),
		Agent:         ExpandPath(hop.IdentityAgent),
		IdentityFiles: files, AgentSockets: resolveIdentityAgentSocketPaths(hop.IdentityAgent),
		ExternalKeys: hop.ExternalKeys,
	}
	return endpointIdentity{
		Host: fingerprintHost(hop.Host), Port: normalizePort(hop.Port), User: strings.TrimSpace(hop.Username),
		ConfigAlias: strings.TrimSpace(alias), Credentials: fingerprintFields(credentials),
	}
}

// ConnectionFingerprint identifies one multiplexed SSH transport for both
// sshcore and OpenSSH. The server record ID is used separately for eviction.
func ConnectionFingerprint(req ConnectionRequest) string {
	hops, _ := EffectiveJumpChain(req)
	target := fingerprintEndpoint(JumpConfig{
		Host: req.Host, Port: req.Port, Username: req.Username,
		PrivateKeyPath: req.PrivateKeyPath, PrivateKeyPEM: req.PrivateKeyPEM,
		Password: req.Password, Passphrase: req.Passphrase, IdentityFiles: req.IdentityFiles,
		CertificatePath: req.CertificatePath, CertificatePEM: req.CertificatePEM,
		IdentityAgent: req.IdentityAgent, ExternalKeys: req.ExternalKeys,
	}, req.SSHConfigAlias)
	peer := strings.TrimSpace(req.PeerNodeID)
	service := ""
	if peer != "" {
		service = NormalizePeerRoute(req.PeerRoute)
	}
	if service == PeerRouteHostSSH && len(hops) == 0 {
		target.Host, target.Port = HostSSHKnownHostAlias(peer), 22
	}

	chain := make([]endpointIdentity, 0, len(hops))
	for i, hop := range hops {
		alias := ""
		if i < len(req.JumpAliases) {
			alias = req.JumpAliases[i]
		}
		endpoint := fingerprintEndpoint(hop, alias)
		if i == 0 && service == PeerRouteHostSSH {
			endpoint.Host, endpoint.Port = HostSSHKnownHostAlias(peer), 22
		}
		chain = append(chain, endpoint)
	}
	sum := fingerprintFields(struct {
		Target                     endpointIdentity
		JumpChain                  []endpointIdentity
		Peer, Service, TrustSource string
		DialCommand                [sha256.Size]byte
	}{
		Target: target, JumpChain: chain, Peer: peer, Service: service,
		TrustSource: ExpandPath(req.KnownHostsPath), DialCommand: fingerprintDigest([]byte(req.DialCommand)),
	})
	return hex.EncodeToString(sum[:])
}

func fingerprintFields(fields any) [sha256.Size]byte {
	// Only primitive fields, arrays, and structs defined here are encoded.
	encoded, _ := json.Marshal(fields)
	return fingerprintDigest(encoded)
}

func fingerprintDigest(value []byte) [sha256.Size]byte {
	mac := hmac.New(sha256.New, connectionFingerprintKey[:])
	_, _ = mac.Write(value)
	return [sha256.Size]byte(mac.Sum(nil))
}
