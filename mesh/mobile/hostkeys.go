package mobile

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/netd"
	"sshmon/mesh/sshcore"
)

var (
	ErrHostTrustFailed = errors.New("服务器身份未获信任，连接已停止")
	ErrHostKeyChanged  = errors.New("服务器主机密钥已变化，连接已阻止")
)

// TrustedHostKey stores a verified SSH server public key fingerprint in the local trust store.
type TrustedHostKey struct {
	ScopeKey    string    `json:"scopeKey"`
	Target      string    `json:"target"`
	KeyType     string    `json:"keyType"`
	Fingerprint string    `json:"fingerprint"`
	TrustedAt   time.Time `json:"trustedAt"`
}

// HostKeyCheck describes an unknown or changed SSH host key requiring verification.
type HostKeyCheck struct {
	ScopeKey            string `json:"scopeKey"`
	Target              string `json:"target"`
	KeyType             string `json:"keyType"`
	Fingerprint         string `json:"fingerprint"`
	IsJumpHost          bool   `json:"isJumpHost"`
	Changed             bool   `json:"changed"`
	PreviousKeyType     string `json:"previousKeyType,omitempty"`
	PreviousFingerprint string `json:"previousFingerprint,omitempty"`
}

// HostKeyPromptFunc asks the interactive caller whether to trust an unknown or changed host key.
// Returning true trusts (and updates) the key in the store; returning false aborts the connection.
type HostKeyPromptFunc func(check HostKeyCheck) (approve bool, err error)

// HostKeyTrustStore persists verified SSH host key fingerprints per connection scope.
type HostKeyTrustStore struct {
	mu   sync.RWMutex
	path string
	keys map[string]TrustedHostKey
}

func NewHostKeyTrustStore(path string) (*HostKeyTrustStore, error) {
	s := &HostKeyTrustStore{
		path: strings.TrimSpace(path),
		keys: make(map[string]TrustedHostKey),
	}
	if s.path != "" {
		if err := s.load(); err != nil {
			return nil, err
		}
	}
	return s, nil
}

func (s *HostKeyTrustStore) load() error {
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read known hosts %s: %w", s.path, err)
	}
	var list []TrustedHostKey
	if err := json.Unmarshal(raw, &list); err != nil {
		return fmt.Errorf("parse known hosts %s: %w", s.path, err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, item := range list {
		if item.ScopeKey != "" && item.Fingerprint != "" {
			s.keys[item.ScopeKey] = item
		}
	}
	return nil
}

func (s *HostKeyTrustStore) saveLocked() error {
	if s.path == "" {
		return nil
	}
	if err := netd.EnsureSecureDir(filepath.Dir(s.path)); err != nil {
		return err
	}
	list := make([]TrustedHostKey, 0, len(s.keys))
	for _, v := range s.keys {
		list = append(list, v)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ScopeKey < list[j].ScopeKey
	})
	raw, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	return netd.WriteSecureFile(s.path, raw)
}

func (s *HostKeyTrustStore) Lookup(scopeKey string) (TrustedHostKey, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	v, ok := s.keys[scopeKey]
	return v, ok
}

func (s *HostKeyTrustStore) Trust(scopeKey, target, keyType, fingerprint string) error {
	scopeKey = strings.TrimSpace(scopeKey)
	fingerprint = strings.TrimSpace(fingerprint)
	if scopeKey == "" || fingerprint == "" {
		return errors.New("empty scopeKey or fingerprint")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.saveKeyLocked(scopeKey, target, keyType, fingerprint)
}

// rememberApprovedKey binds a prompt approval to the pin observed before it
// opened. The file policy is rechecked while competing pin writes are blocked.
func (s *HostKeyTrustStore) rememberApprovedKey(scopeKey, target, keyType, fingerprint string, previous TrustedHostKey, verify func() error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	current := s.keys[scopeKey]
	if current != previous && current.Fingerprint != fingerprint {
		return fmt.Errorf("%w: %s", sshcore.ErrHostKeyChanged, target)
	}
	if verify != nil {
		if err := verify(); err != nil {
			return err
		}
	}
	if current.Fingerprint == fingerprint {
		return nil
	}
	return s.saveKeyLocked(scopeKey, target, keyType, fingerprint)
}

func (s *HostKeyTrustStore) saveKeyLocked(scopeKey, target, keyType, fingerprint string) error {
	existing, found := s.keys[scopeKey]
	s.keys[scopeKey] = TrustedHostKey{
		ScopeKey:    scopeKey,
		Target:      strings.TrimSpace(target),
		KeyType:     strings.TrimSpace(keyType),
		Fingerprint: fingerprint,
		TrustedAt:   time.Now().UTC(),
	}
	if err := s.saveLocked(); err != nil {
		if found {
			s.keys[scopeKey] = existing
		} else {
			delete(s.keys, scopeKey)
		}
		return fmt.Errorf("%w: save host key: %w", sshcore.ErrHostTrustRejected, err)
	}
	return nil
}

func (s *HostKeyTrustStore) Reset(scopeKey string) error {
	scopeKey = strings.TrimSpace(scopeKey)
	s.mu.Lock()
	defer s.mu.Unlock()
	existing, found := s.keys[scopeKey]
	if !found {
		return nil
	}
	delete(s.keys, scopeKey)
	if err := s.saveLocked(); err != nil {
		s.keys[scopeKey] = existing
		return err
	}
	return nil
}

// ResetByHostPort removes all trusted host keys matching host:port across direct, jump, and peer scopes.
func (s *HostKeyTrustStore) ResetByHostPort(host string, port int) (int, error) {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "" {
		return 0, nil
	}
	normPort := normalizePort(port)
	target := net.JoinHostPort(h, fmt.Sprintf("%d", normPort))
	suffix := ":" + target
	var hostSSHScope string
	if strings.HasPrefix(h, "mesh-host-ssh:") {
		hostSSHScope = h
	} else if strings.HasPrefix(h, "mesh-host-ssh-") {
		hostSSHScope = "mesh-host-ssh:" + strings.TrimPrefix(h, "mesh-host-ssh-")
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	removed := make(map[string]TrustedHostKey)
	for k, v := range s.keys {
		if strings.HasSuffix(strings.ToLower(k), suffix) ||
			strings.EqualFold(strings.TrimSpace(v.Target), target) ||
			(hostSSHScope != "" && (strings.EqualFold(k, hostSSHScope) || strings.EqualFold(strings.TrimSpace(v.Target), hostSSHScope))) {
			delete(s.keys, k)
			removed[k] = v
		}
	}
	if len(removed) == 0 {
		return 0, nil
	}
	if err := s.saveLocked(); err != nil {
		for k, v := range removed {
			s.keys[k] = v
		}
		return 0, err
	}
	return len(removed), nil
}

func (s *HostKeyTrustStore) List() []TrustedHostKey {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]TrustedHostKey, 0, len(s.keys))
	for _, v := range s.keys {
		out = append(out, v)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].ScopeKey < out[j].ScopeKey
	})
	return out
}

// MakeScopeKey isolates host keys across direct, jump-tunneled, mesh-subnet, and mesh-host-ssh networks.
func MakeScopeKey(transport TransportMode, viaID, host string, port int) string {
	h := strings.ToLower(strings.TrimSpace(host))
	if transport == TransportMeshHostSSH {
		if h == "" || h == "127.0.0.1" || h == "localhost" || h == "::1" ||
			strings.HasPrefix(h, "mesh-host-ssh:") || strings.HasPrefix(h, "mesh-host-ssh-") {
			return "mesh-host-ssh:" + strings.ToLower(strings.TrimSpace(viaID))
		}
		if port <= 0 {
			port = 22
		}
		addr := net.JoinHostPort(h, fmt.Sprintf("%d", port))
		return "mesh-host-ssh:" + strings.ToLower(strings.TrimSpace(viaID)) + ":" + addr
	}
	if port <= 0 {
		port = 22
	}
	addr := net.JoinHostPort(h, fmt.Sprintf("%d", port))
	switch transport {
	case TransportJump:
		return "jump:" + strings.TrimSpace(viaID) + ":" + addr
	case TransportMeshSubnet:
		return "peer:" + strings.TrimSpace(viaID) + ":" + addr
	default:
		return "direct:" + addr
	}
}

// Callback builds a strict ssh.HostKeyCallback backed by this store and an optional interactive prompt.
func (s *HostKeyTrustStore) Callback(scopeKey, target string, isJumpHost bool, prompt HostKeyPromptFunc) ssh.HostKeyCallback {
	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		host, portText, err := net.SplitHostPort(hostname)
		if err != nil {
			return fmt.Errorf("%w: %w", sshcore.ErrHostTrustRejected, err)
		}
		port, err := strconv.Atoi(portText)
		if err != nil {
			return fmt.Errorf("%w: %w", sshcore.ErrHostTrustRejected, err)
		}
		// This legacy mobile path has pins but no configured host CA files.
		// A certificate rejected by the verifier must not become a raw pin.
		if err := sshcore.VerifyKnownHost(host, port, remote, key); err != nil && !errors.Is(err, sshcore.ErrHostKeyUnknown) {
			return err
		}
		fp := ssh.FingerprintSHA256(key)
		kt := key.Type()
		dispTarget := strings.TrimSpace(target)
		if dispTarget == "" {
			dispTarget = hostname
		}

		existing, found := s.Lookup(scopeKey)
		if found && existing.Fingerprint == fp {
			return nil
		}

		check := HostKeyCheck{
			ScopeKey:    scopeKey,
			Target:      dispTarget,
			KeyType:     kt,
			Fingerprint: fp,
			IsJumpHost:  isJumpHost,
			Changed:     found,
		}
		if found {
			check.PreviousKeyType = existing.KeyType
			check.PreviousFingerprint = existing.Fingerprint
		}

		if prompt == nil {
			if found {
				return fmt.Errorf("%w: %s (%s -> %s)", ErrHostKeyChanged, dispTarget, existing.Fingerprint, fp)
			}
			return fmt.Errorf("%w: %s (%s)", ErrHostTrustFailed, dispTarget, fp)
		}

		approved, err := prompt(check)
		if err != nil {
			return err
		}
		if !approved {
			if found {
				return fmt.Errorf("%w: %s", ErrHostKeyChanged, dispTarget)
			}
			return fmt.Errorf("%w: %s", ErrHostTrustFailed, dispTarget)
		}
		return s.rememberApprovedKey(scopeKey, dispTarget, kt, fp, existing, nil)
	}
}
