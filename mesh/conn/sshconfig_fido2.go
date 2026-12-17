package conn

import (
	"bytes"
	"context"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

// fido2Probe uses declared public metadata, file names and public companions.
// A missing public half keeps the route local without opening the private file.
type fido2Probe struct {
	offline    bool
	unresolved []struct{}
	sensitive  []os.FileInfo
}

func (f *fido2Probe) requires(ctx context.Context, t ConnectionTarget, sshCfg SSHConfigResult, mergedSSHConfigIdentities bool) bool {
	// A private key or certificate may have an arbitrary extension, or
	// be aliased by another slot's .pub sidecar. Compare metadata only.
	f.protect(t.PrivateKeyPath, t.CertificatePath, t.IdentityFiles)
	for _, hop := range t.JumpChain {
		f.protect(hop.PrivateKeyPath, hop.CertificatePath, hop.IdentityFiles)
	}
	implicitTarget := mergedSSHConfigIdentities && isDefaultOpenSSHIdentityList(sshCfg.IdentityFiles)
	if f.endpoint(ctx, t.ExternalKeys, t.InlineIdentity, t.PrivateKeyPath, t.CertificatePath, t.IdentityFiles, t.IdentityAgent, implicitTarget) {
		return true
	}
	for _, hop := range t.JumpChain {
		implicitHop := isDefaultOpenSSHIdentityList(hop.IdentityFiles)
		if f.endpoint(ctx, hop.ExternalKeys, hop.InlineIdentity, hop.PrivateKeyPath, hop.CertificatePath, hop.IdentityFiles, hop.IdentityAgent, implicitHop) {
			return true
		}
	}
	return false
}

func (f *fido2Probe) protect(private, certificate string, identities []string) {
	mark := func(path string) {
		if path = expandedKeyPath(path); path != "" {
			if info, err := os.Stat(path); err == nil {
				f.sensitive = append(f.sensitive, info)
			}
		}
	}
	mark(private)
	mark(certificate)
	for _, path := range identities {
		if path != publicHalfPath(path) {
			mark(path)
		}
	}
}

func (f *fido2Probe) endpoint(
	ctx context.Context,
	externalKeys []ExternalKey,
	inline *InlineIdentity,
	privateKeyPath string,
	certificatePath string,
	identityFiles []string,
	identityAgent string,
	implicitIdentities bool,
) bool {
	if len(externalKeys) > 0 {
		return false
	}
	var keys []ssh.PublicKey
	if inline != nil {
		if pubLine := strings.TrimSpace(inline.PublicKey); pubLine != "" {
			if key, ok := sshcore.ParseFIDO2PublicKey([]byte(pubLine)); ok {
				keys = append(keys, key)
			} else if inline.IsFIDO2() {
				return true
			}
		} else if inline.IsFIDO2() {
			return true
		}
	}
	type keySlot struct {
		path     string
		implicit bool
	}
	slots := []keySlot{
		{path: privateKeyPath},
		{path: certificatePath},
	}
	for _, raw := range identityFiles {
		slots = append(slots, keySlot{path: raw, implicit: implicitIdentities})
	}
	for _, slot := range slots {
		key, suspected := f.inspect(slot.path, slot.implicit)
		if key != nil {
			keys = append(keys, key)
		} else if suspected {
			return true
		}
	}
	return len(keys) > 0 && (f.offline || !sshcore.AgentContainsKeys(ctx, identityAgent, keys))
}

// inspect reports the security-key public key of one identity file, or
// whether its name alone marks it as one. The public half (the path itself
// when it is a .pub, otherwise path.pub; a certificate's key.pub) is always
// consulted. An unknown identity keeps the route local.
func (f *fido2Probe) inspect(identityFile string, implicit bool) (ssh.PublicKey, bool) {
	path := expandedKeyPath(identityFile)
	// `ssh -G` lists default sk identities even when their files don't exist.
	suspected := isSKKeyPath(path) && (!implicit || expandedFileExists(path))
	pub := publicHalfPath(path)
	if pub == "" {
		return nil, suspected
	}
	if info, err := os.Stat(pub); err == nil {
		for _, protected := range f.sensitive {
			if os.SameFile(info, protected) {
				if expandedFileExists(path) {
					f.unresolved = append(f.unresolved, struct{}{})
				}
				return nil, suspected
			}
		}
	}
	text := readPublicKeyFile(pub)
	if key, ok := sshcore.ParseFIDO2PublicKey([]byte(text)); ok {
		return key, true
	}
	if suspected || containsSKKeyMarker(text) {
		return nil, true
	}
	if pub != path && expandedFileExists(path) {
		if _, _, _, _, err := ssh.ParseAuthorizedKey([]byte(text)); err != nil {
			f.unresolved = append(f.unresolved, struct{}{})
		}
	}
	return nil, false
}

// publicHalfPath returns the public key file that describes path: path itself
// for a plain .pub, key.pub for a certificate (key-cert.pub), else path.pub.
func publicHalfPath(path string) string {
	lower := strings.ToLower(path)
	switch {
	case path == "":
		return ""
	case strings.HasSuffix(lower, "-cert.pub"):
		return path[:len(path)-len("-cert.pub")] + ".pub"
	case strings.HasSuffix(lower, ".pub"):
		return path
	default:
		return path + ".pub"
	}
}

func isDefaultOpenSSHIdentityList(files []string) bool {
	if len(files) < 5 {
		return false
	}
	var mask uint8
	for _, f := range files {
		switch strings.TrimSpace(f) {
		case "~/.ssh/id_rsa":
			mask |= 1 << 0
		case "~/.ssh/id_ecdsa":
			mask |= 1 << 1
		case "~/.ssh/id_ecdsa_sk":
			mask |= 1 << 2
		case "~/.ssh/id_ed25519":
			mask |= 1 << 3
		case "~/.ssh/id_ed25519_sk":
			mask |= 1 << 4
		case "~/.ssh/id_dsa", "~/.ssh/id_xmss":
		default:
			return false
		}
	}
	return mask == 0x1f
}

func isSKKeyPath(path string) bool {
	base := strings.TrimSuffix(strings.TrimSuffix(strings.ToLower(filepath.Base(strings.TrimSpace(path))), ".pub"), "-cert")
	return strings.Contains(base, "id_ed25519_sk") || strings.Contains(base, "id_ecdsa_sk") ||
		strings.HasSuffix(base, "_sk") || strings.Contains(base, "_sk.")
}

func containsSKKeyMarker(text string) bool {
	if text == "" {
		return false
	}
	lower := strings.ToLower(text)
	if strings.Contains(lower, "sk-ssh-ed25519") || strings.Contains(lower, "sk-ecdsa-sha2-nistp256") {
		return true
	}
	block, _ := pem.Decode([]byte(text))
	return block != nil && (bytes.Contains(block.Bytes, []byte("sk-ssh-ed25519")) || bytes.Contains(block.Bytes, []byte("sk-ecdsa-sha2-nistp256")))
}

// readPublicKeyFile reads a small public key file for planning. It refuses
// every path that is not a plain .pub (never a private key or certificate).
var readPublicKeyFile = func(path string) string {
	lower := strings.ToLower(path)
	if !strings.HasSuffix(lower, ".pub") || strings.HasSuffix(lower, "-cert.pub") {
		return ""
	}
	return readSmallFile(path)
}

func readSmallFile(path string) string {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > maxInspectedKeyFileBytes {
		return ""
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return string(data)
}

func expandedKeyPath(path string) string {
	p := strings.TrimSpace(path)
	if p == "" || (p != "~" && !strings.HasPrefix(p, "~/")) {
		return p
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	if p == "~" {
		return home
	}
	return filepath.Join(home, p[2:])
}

func expandedFileExists(path string) bool {
	p := expandedKeyPath(path)
	if p == "" {
		return false
	}
	info, err := os.Stat(p)
	return err == nil && !info.IsDir()
}
