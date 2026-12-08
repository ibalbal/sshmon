package netd

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"sshmon/mesh/proto"
)

const (
	DaemonVersion    = "0.7.9"
	identityFile     = "identity.json"
	sessionFile      = "session.json"
	knownPeersFile   = "known_peers.json"
	netPrefsFile     = "net_prefs.json"
	connPrefsFile    = "conn_prefs.json"
	revocationsFile  = "revocations.json"
	controlTokenFile = "control.token"

	revocationsSchemaVersion   = 1
	maxPersistedRevokedEntries = 4096
)

type persistedRevocationEntry struct {
	RevokedAt int64 `json:"revokedAt"`           // Unix seconds when recorded
	ExpiresAt int64 `json:"expiresAt,omitempty"` // Unix seconds after which tickets cannot verify (0 = unknown)
}

type persistedRevocations struct {
	Version int                                 `json:"version"`
	Grants  map[string]persistedRevocationEntry `json:"grants"`
	Shares  map[string]persistedRevocationEntry `json:"shares"`
}

type persistedIdentity struct {
	NodeID     string               `json:"nodeId"`
	PrivateKey string               `json:"privateKey"` // base64 raw 64-byte Ed25519 private key
	PublicKey  string               `json:"publicKey"`  // base64 raw 32-byte Ed25519 public key
	SelfPolicy proto.NodeSelfPolicy `json:"selfPolicy"`
}

type persistedSession struct {
	LoggedIn        bool            `json:"loggedIn"`
	ServerURL       string          `json:"serverUrl"`
	AccessToken     string          `json:"accessToken,omitempty"`
	RefreshToken    string          `json:"refreshToken,omitempty"`
	ExpiresAt       int64           `json:"expiresAt,omitempty"`
	ServerPublicKey string          `json:"serverPublicKey,omitempty"`
	DeviceName      string          `json:"deviceName,omitempty"`
	User            *proto.UserInfo `json:"user,omitempty"`
}

// ExpandPath expands a leading "~/" (or "~\" on Windows) to the current user's home directory.
func ExpandPath(p string) string {
	p = strings.TrimSpace(p)
	if p == "~" || strings.HasPrefix(p, "~/") || (runtime.GOOS == "windows" && strings.HasPrefix(p, `~\`)) {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if p == "~" {
				return home
			}
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

// EnsureSecureDir creates dir (and parents) with 0700 permissions, rejects symlinks, and enforces 0700 on dir.
func EnsureSecureDir(dir string) error {
	if dir == "" {
		return errors.New("empty directory path")
	}
	if st, err := os.Lstat(dir); err == nil {
		if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
			return fmt.Errorf("security error: %s is a symlink or not a directory", dir)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("lstat %s: %w", dir, err)
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return fmt.Errorf("mkdir %s: %w", dir, err)
	}
	if st, err := os.Lstat(dir); err != nil {
		return fmt.Errorf("lstat %s: %w", dir, err)
	} else if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
		return fmt.Errorf("security error: %s is not a real directory", dir)
	}
	return secureDirPermissions(dir)
}

// WriteSecureFile atomically writes data to path with 0600 permissions.
func WriteSecureFile(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := EnsureSecureDir(dir); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp in %s: %w", dir, err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := secureTempFilePermissions(tmp); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp: %w", err)
	}
	if err := replaceFileAtomic(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// DecodeEd25519PublicKey decodes a 32-byte raw Ed25519 public key from standard or URL-safe base64.
func DecodeEd25519PublicKey(s string) (ed25519.PublicKey, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, errors.New("empty public key")
	}
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		if raw, err := enc.DecodeString(s); err == nil && len(raw) == ed25519.PublicKeySize {
			out := make([]byte, ed25519.PublicKeySize)
			copy(out, raw)
			return ed25519.PublicKey(out), nil
		}
	}
	return nil, errors.New("invalid base64 ed25519 public key")
}

// DecodeEd25519PrivateKey decodes a 64-byte raw (or 32-byte seed) Ed25519 private key from base64.
func DecodeEd25519PrivateKey(s string) (ed25519.PrivateKey, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, errors.New("empty private key")
	}
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		raw, err := enc.DecodeString(s)
		if err != nil {
			continue
		}
		if len(raw) == ed25519.PrivateKeySize {
			out := make([]byte, ed25519.PrivateKeySize)
			copy(out, raw)
			return ed25519.PrivateKey(out), nil
		}
		if len(raw) == ed25519.SeedSize {
			return ed25519.NewKeyFromSeed(raw), nil
		}
	}
	return nil, errors.New("invalid base64 ed25519 private key")
}

func initialNodeID(machineID string) string {
	if derived := proto.DeterministicNodeIDFromMachineID(machineID); derived != "" {
		return derived
	}
	return uuid.NewString()
}

func loadOrCreateIdentity(stateDir string) (*persistedIdentity, ed25519.PublicKey, ed25519.PrivateKey, error) {
	return loadOrCreateIdentityWithMachineID(stateDir, "")
}

func loadOrCreateIdentityWithMachineID(stateDir, machineID string) (*persistedIdentity, ed25519.PublicKey, ed25519.PrivateKey, error) {
	if err := EnsureSecureDir(stateDir); err != nil {
		return nil, nil, nil, err
	}
	path := filepath.Join(stateDir, identityFile)
	if raw, err := os.ReadFile(path); err == nil {
		_ = secureFilePermissions(path)
		var id persistedIdentity
		if err := json.Unmarshal(raw, &id); err != nil {
			return nil, nil, nil, fmt.Errorf("parse %s: %w", path, err)
		}
		priv, err := DecodeEd25519PrivateKey(id.PrivateKey)
		if err != nil {
			return nil, nil, nil, fmt.Errorf("invalid identity private key: %w", err)
		}
		pub := priv.Public().(ed25519.PublicKey)
		id.PublicKey = base64.StdEncoding.EncodeToString(pub)
		if id.NodeID == "" {
			id.NodeID = initialNodeID(machineID)
		}
		if id.SelfPolicy.SubnetPolicy.Mode == "" {
			id.SelfPolicy.SubnetPolicy.Mode = proto.SubnetNone
		}
		if id.SelfPolicy.HostSSHPort <= 0 || id.SelfPolicy.HostSSHPort > 65535 {
			id.SelfPolicy.HostSSHPort = proto.DefaultHostSSHPort
		}
		return &id, pub, priv, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, nil, nil, fmt.Errorf("read %s: %w", path, err)
	}

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("generate ed25519 key: %w", err)
	}
	id := &persistedIdentity{
		NodeID:     initialNodeID(machineID),
		PrivateKey: base64.StdEncoding.EncodeToString(priv),
		PublicKey:  base64.StdEncoding.EncodeToString(pub),
		SelfPolicy: proto.NodeSelfPolicy{
			AllowHostMetrics: true,
			AllowHostPTY:     false,
			AllowHostSSH:     false,
			HostSSHPort:      proto.DefaultHostSSHPort,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		},
	}
	if err := saveIdentity(stateDir, id); err != nil {
		return nil, nil, nil, err
	}
	return id, pub, priv, nil
}

func saveIdentity(stateDir string, id *persistedIdentity) error {
	raw, err := json.MarshalIndent(id, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, identityFile), raw)
}

func loadSession(stateDir string) (*persistedSession, error) {
	path := filepath.Join(stateDir, sessionFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return &persistedSession{}, nil
		}
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	_ = secureFilePermissions(path)
	var sess persistedSession
	if err := json.Unmarshal(raw, &sess); err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	return &sess, nil
}

func saveSession(stateDir string, sess *persistedSession) error {
	raw, err := json.MarshalIndent(sess, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, sessionFile), raw)
}

func loadKnownPeerKeys(stateDir string) map[string]string {
	out := make(map[string]string)
	path := filepath.Join(stateDir, knownPeersFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	_ = secureFilePermissions(path)
	_ = json.Unmarshal(raw, &out)
	if out == nil {
		out = make(map[string]string)
	}
	return out
}

func saveKnownPeerKeys(stateDir string, pinned map[string]string) error {
	if pinned == nil {
		pinned = map[string]string{}
	}
	raw, err := json.MarshalIndent(pinned, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, knownPeersFile), raw)
}

func defaultNetPreferences() proto.NetPreferences {
	return proto.NetPreferences{
		EnablePortMap:    true,
		EnablePublicSTUN: true,
		DirectOnly:       false,
		BypassTUN:        true,
	}
}

func loadNetPreferences(stateDir string) proto.NetPreferences {
	prefs := defaultNetPreferences()
	path := filepath.Join(stateDir, netPrefsFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		return prefs
	}
	_ = os.Chmod(path, 0600)
	// Unmarshal directly onto defaults so older net_prefs.json files without newly added bool fields
	// (like bypassTun) seamlessly inherit the default value instead of zeroing to false.
	if err := json.Unmarshal(raw, &prefs); err != nil {
		return defaultNetPreferences()
	}
	return prefs
}

func saveNetPreferences(stateDir string, prefs proto.NetPreferences) error {
	raw, err := json.MarshalIndent(prefs, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, netPrefsFile), raw)
}

type persistedConnPreferences struct {
	PerHost map[string]proto.BypassOverride `json:"perHost,omitempty"`
}

func normalizePerHostBypass(in map[string]proto.BypassOverride, strict bool) (map[string]proto.BypassOverride, error) {
	out := make(map[string]proto.BypassOverride)
	for rawKey, val := range in {
		id := strings.TrimSpace(rawKey)
		if id == "" {
			if strict {
				return nil, errors.New("perHost serverId must not be empty")
			}
			continue
		}
		if !val.Valid() {
			if strict {
				return nil, fmt.Errorf("invalid bypassOverride %q for server %q", val, id)
			}
			continue
		}
		if eff := val.Effective(); eff != proto.BypassInherit {
			out[id] = eff
		}
	}
	return out, nil
}

func loadPerHostBypass(stateDir string) map[string]proto.BypassOverride {
	if strings.TrimSpace(stateDir) == "" {
		return make(map[string]proto.BypassOverride)
	}
	path := filepath.Join(stateDir, connPrefsFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		return make(map[string]proto.BypassOverride)
	}
	_ = secureFilePermissions(path)
	var stored persistedConnPreferences
	if err := json.Unmarshal(raw, &stored); err != nil {
		return make(map[string]proto.BypassOverride)
	}
	out, _ := normalizePerHostBypass(stored.PerHost, false)
	return out
}

func savePerHostBypass(stateDir string, perHost map[string]proto.BypassOverride) error {
	if strings.TrimSpace(stateDir) == "" {
		return nil
	}
	clean, _ := normalizePerHostBypass(perHost, false)
	raw, err := json.MarshalIndent(persistedConnPreferences{PerHost: clean}, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, connPrefsFile), raw)
}

func mergeRevocationEntryLocked(m map[string]persistedRevocationEntry, id string, nowUnix, expiresAt int64) bool {
	return mergeRevocationEntryWithTimestampLocked(m, id, nowUnix, nowUnix, expiresAt, true)
}

func mergeRevocationEntryWithTimestampLocked(
	m map[string]persistedRevocationEntry,
	id string,
	revokedAt, nowUnix, expiresAt int64,
	pruneLegacyIfExpired bool,
) bool {
	id = strings.TrimSpace(id)
	if id == "" {
		return false
	}
	if expiresAt > 0 && nowUnix > expiresAt {
		if pruneLegacyIfExpired {
			if existing, ok := m[id]; ok && existing.ExpiresAt == 0 {
				delete(m, id)
				return true
			}
		}
		return false
	}
	existing, ok := m[id]
	if !ok {
		m[id] = persistedRevocationEntry{
			RevokedAt: revokedAt,
			ExpiresAt: expiresAt,
		}
		return true
	}
	changed := false
	if expiresAt > 0 && (existing.ExpiresAt == 0 || expiresAt > existing.ExpiresAt) {
		existing.ExpiresAt = expiresAt
		changed = true
	}
	if revokedAt > 0 && (existing.RevokedAt == 0 || revokedAt < existing.RevokedAt) {
		existing.RevokedAt = revokedAt
		changed = true
	}
	if changed {
		m[id] = existing
	}
	return changed
}

func pruneRevocationMapLocked(m map[string]persistedRevocationEntry, nowUnix int64, maxEntries int) bool {
	if len(m) == 0 {
		return false
	}
	changed := false
	for id, entry := range m {
		if strings.TrimSpace(id) == "" || (entry.ExpiresAt > 0 && nowUnix > entry.ExpiresAt) {
			delete(m, id)
			changed = true
		}
	}
	if maxEntries > 0 && len(m) > maxEntries {
		type item struct {
			id        string
			revokedAt int64
			expiresAt int64
		}
		items := make([]item, 0, len(m))
		for id, entry := range m {
			items = append(items, item{
				id:        id,
				revokedAt: entry.RevokedAt,
				expiresAt: entry.ExpiresAt,
			})
		}
		sort.Slice(items, func(i, j int) bool {
			iUnknown := items[i].expiresAt <= 0
			jUnknown := items[j].expiresAt <= 0
			if iUnknown != jUnknown {
				// Always evict unknown-expiry (ExpiresAt == 0) entries before active finite entries,
				// even when an unknown entry carries a forward-skewed RevokedAt timestamp.
				return iUnknown
			}
			if !iUnknown && items[i].expiresAt != items[j].expiresAt {
				// Among active finite entries (only reached if active finite count > maxEntries),
				// drop earliest-expiring entries first to minimize any remaining replay window.
				return items[i].expiresAt < items[j].expiresAt
			}
			if items[i].revokedAt != items[j].revokedAt {
				return items[i].revokedAt < items[j].revokedAt
			}
			return items[i].id < items[j].id
		})
		drop := len(m) - maxEntries
		for i := 0; i < drop; i++ {
			delete(m, items[i].id)
		}
		changed = true
	}
	return changed
}

func snapshotRevocationsLocked(grants, shares map[string]persistedRevocationEntry) persistedRevocations {
	snap := persistedRevocations{
		Version: revocationsSchemaVersion,
		Grants:  make(map[string]persistedRevocationEntry, len(grants)),
		Shares:  make(map[string]persistedRevocationEntry, len(shares)),
	}
	for k, v := range grants {
		snap.Grants[k] = v
	}
	for k, v := range shares {
		snap.Shares[k] = v
	}
	return snap
}

func loadRevocations(stateDir string, now time.Time) (map[string]persistedRevocationEntry, map[string]persistedRevocationEntry) {
	grants := make(map[string]persistedRevocationEntry)
	shares := make(map[string]persistedRevocationEntry)
	if strings.TrimSpace(stateDir) == "" {
		return grants, shares
	}
	path := filepath.Join(stateDir, revocationsFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		return grants, shares
	}
	_ = secureFilePermissions(path)
	var stored persistedRevocations
	if err := json.Unmarshal(raw, &stored); err != nil {
		log.Printf("netd: warning: failed to parse %s: %v (starting with empty revocation store)", path, err)
		return grants, shares
	}
	if stored.Version != 0 && stored.Version != revocationsSchemaVersion {
		log.Printf("netd: warning: unsupported %s schema version %d (expected %d); loading best-effort", path, stored.Version, revocationsSchemaVersion)
	}
	nowUnix := now.Unix()
	pruned := loadRevocationMapDeterministic(stored.Grants, grants, nowUnix)
	if loadRevocationMapDeterministic(stored.Shares, shares, nowUnix) {
		pruned = true
	}
	if pruneRevocationMapLocked(grants, nowUnix, maxPersistedRevokedEntries) {
		pruned = true
	}
	if pruneRevocationMapLocked(shares, nowUnix, maxPersistedRevokedEntries) {
		pruned = true
	}
	if pruned {
		if serr := saveRevocations(stateDir, persistedRevocations{
			Version: revocationsSchemaVersion,
			Grants:  grants,
			Shares:  shares,
		}); serr != nil {
			log.Printf("netd: warning: failed to rewrite pruned %s: %v", path, serr)
		}
	}
	return grants, shares
}

func loadRevocationMapDeterministic(src, dst map[string]persistedRevocationEntry, nowUnix int64) bool {
	if len(src) == 0 {
		return false
	}
	keys := make([]string, 0, len(src))
	for id := range src {
		keys = append(keys, id)
	}
	sort.Strings(keys)
	pruned := false
	for _, id := range keys {
		entry := src[id]
		clean := strings.TrimSpace(id)
		if clean == "" {
			pruned = true
			continue
		}
		if clean != id {
			pruned = true
		}
		if entry.ExpiresAt > 0 && nowUnix > entry.ExpiresAt {
			pruned = true
			continue
		}
		if _, dup := dst[clean]; dup {
			pruned = true
		}
		mergeRevocationEntryWithTimestampLocked(dst, clean, entry.RevokedAt, nowUnix, entry.ExpiresAt, false)
	}
	return pruned
}

func saveRevocations(stateDir string, snap persistedRevocations) error {
	if strings.TrimSpace(stateDir) == "" {
		return nil
	}
	snap.Version = revocationsSchemaVersion
	if snap.Grants == nil {
		snap.Grants = map[string]persistedRevocationEntry{}
	}
	if snap.Shares == nil {
		snap.Shares = map[string]persistedRevocationEntry{}
	}
	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, revocationsFile), raw)
}
