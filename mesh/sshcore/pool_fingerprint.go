package sshcore

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
)

// hashSecret returns a short SHA-256 hex digest so pool fingerprints distinguish credentials without retaining plaintext.
func hashSecret(s string) string {
	if s == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:12])
}

func hashExternalKeys(specs []ExternalKeySpec) string {
	if len(specs) == 0 {
		return ""
	}
	var b strings.Builder
	for _, s := range specs {
		b.WriteString(strings.TrimSpace(s.KeyRef))
		b.WriteByte(':')
		b.WriteString(strings.TrimSpace(s.PublicKey))
		b.WriteByte(':')
		b.WriteString(hashSecret(strings.TrimSpace(s.Certificate)))
		b.WriteByte(';')
	}
	return hashSecret(b.String())
}

func hashIdentityFiles(files []string) string {
	if len(files) == 0 {
		return ""
	}
	expanded := make([]string, 0, len(files))
	for _, f := range files {
		if e := ExpandPath(f); e != "" {
			expanded = append(expanded, e)
		}
	}
	if len(expanded) == 0 {
		return ""
	}
	return hashSecret(strings.Join(expanded, ","))
}

func normalizedServerKey(req ConnectionRequest) string {
	if sid := strings.TrimSpace(req.ServerID); sid != "" {
		return sid
	}
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		return fmt.Sprintf("%s@%s", strings.TrimSpace(req.Username), HostSSHScopeKey(req.PeerNodeID))
	}
	return fmt.Sprintf("%s@%s:%d", strings.TrimSpace(req.Username), strings.ToLower(strings.TrimSpace(req.Host)), normalizePort(req.Port))
}

// ConnectionFingerprint returns a normalized deterministic key identifying one multiplexed SSH transport.
func ConnectionFingerprint(req ConnectionRequest) string {
	return connectionFingerprintInternal(req, false)
}

func connectionFingerprintInternal(req ConnectionRequest, isJumpHop bool) string {
	_, khHost, khPort := resolveTargetHostKeyIdentity(req)
	fpHost := strings.ToLower(strings.TrimSpace(req.Host))
	fpPort := normalizePort(req.Port)
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		fpHost = khHost
		fpPort = khPort
	}
	var parts []string
	parts = append(parts,
		"srv="+strings.TrimSpace(req.ServerID),
		"lane="+NormalizePoolLane(req.PoolLane),
		"jumpRole="+strconv.FormatBool(isJumpHop),
		"host="+fpHost,
		"port="+strconv.Itoa(fpPort),
		"user="+strings.TrimSpace(req.Username),
		"auth="+normalizeAuthMethod(req.AuthMethod),
		"kp="+ExpandPath(req.PrivateKeyPath),
		"ifiles="+hashIdentityFiles(req.IdentityFiles),
		"kpem="+hashSecret(strings.TrimSpace(req.PrivateKeyPEM)),
		"pw="+hashSecret(req.Password),
		"certp="+ExpandPath(req.CertificatePath),
		"certpem="+hashSecret(strings.TrimSpace(req.CertificatePEM)),
		"iagent="+ExpandPath(req.IdentityAgent),
		"extk="+hashExternalKeys(req.ExternalKeys),
		"kh="+ExpandPath(req.KnownHostsPath),
		"bypass="+strconv.FormatBool(req.BypassTUN),
		"peer="+strings.TrimSpace(req.PeerNodeID),
		"proute="+NormalizePeerRoute(req.PeerRoute),
	)
	if req.DialCommand != "" {
		parts = append(parts, "proxyCommand="+hashSecret(req.DialCommand))
	}
	hops, _ := EffectiveJumpChain(req)
	for idx, hop := range hops {
		prefix := fmt.Sprintf("j%d_", idx)
		parts = append(parts,
			prefix+"id="+strings.TrimSpace(hop.ID),
			prefix+"host="+strings.ToLower(strings.TrimSpace(hop.Host)),
			prefix+"port="+strconv.Itoa(normalizePort(hop.Port)),
			prefix+"user="+strings.TrimSpace(hop.Username),
			prefix+"auth="+normalizeAuthMethod(hop.AuthMethod),
			prefix+"kp="+ExpandPath(hop.PrivateKeyPath),
			prefix+"ifiles="+hashIdentityFiles(hop.IdentityFiles),
			prefix+"kpem="+hashSecret(strings.TrimSpace(hop.PrivateKeyPEM)),
			prefix+"pw="+hashSecret(hop.Password),
			prefix+"certp="+ExpandPath(hop.CertificatePath),
			prefix+"certpem="+hashSecret(strings.TrimSpace(hop.CertificatePEM)),
			prefix+"iagent="+ExpandPath(hop.IdentityAgent),
			prefix+"extk="+hashExternalKeys(hop.ExternalKeys),
		)
	}
	sum := sha256.Sum256([]byte(strings.Join(parts, "|")))
	return hex.EncodeToString(sum[:])
}
