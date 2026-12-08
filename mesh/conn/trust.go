package conn

import (
	"cmp"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/sshcore"
)

const (
	scopedHostPrefix = "airtty-scope-"
	airttyMetaPrefix = "# airtty-meta "
	hashedHostLabel  = "(hashed)"
)

// TrustStoreOption configures NewFileTrustStore.
type TrustStoreOption func(*trustStoreConfig)

type trustStoreConfig struct {
	userPathSet        bool
	userPath           string
	legacyJSONPath     string
	legacyAliasTargets []Target
	clock              func() time.Time
}

func WithUserKnownHostsPath(path string) TrustStoreOption {
	return func(c *trustStoreConfig) { c.userPathSet = true; c.userPath = sshcore.ExpandPath(path) }
}
func WithLegacyJSONPath(path string) TrustStoreOption {
	return func(c *trustStoreConfig) { c.legacyJSONPath = sshcore.ExpandPath(path) }
}
func WithLegacyAliasTargets(targets []Target) TrustStoreOption {
	return func(c *trustStoreConfig) { c.legacyAliasTargets = append([]Target(nil), targets...) }
}
func WithClock(fn func() time.Time) TrustStoreOption {
	return func(c *trustStoreConfig) { c.clock = fn }
}

// TrustCheckDetail carries classification and prior pin metadata from CheckDetailed.
type TrustCheckDetail struct {
	Result              TrustResult
	PreviousAlgorithm   string
	PreviousFingerprint string
	Source              TrustSource
}

type trustMeta struct {
	addedAt time.Time
	scope   string
}

// FileTrustStore implements TrustStore backed by an app-owned OpenSSH known_hosts
// file and an optional read-only user known_hosts file (~/.ssh/known_hosts).
type FileTrustStore struct {
	mu         sync.Mutex
	appPath    string
	userPath   string
	clock      func() time.Time
	memRaw     []byte
	legacyPins map[string]legacyFingerprintPin
	migration  MigrationReport
}

var _ TrustStore = (*FileTrustStore)(nil)

// NewFileTrustStore creates a FileTrustStore for appPath (empty = in-memory only)
// and runs any configured one-time legacy migrations.
func NewFileTrustStore(appPath string, opts ...TrustStoreOption) (*FileTrustStore, error) {
	var cfg trustStoreConfig
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}
	userPath := cfg.userPath
	if !cfg.userPathSet && runtime.GOOS != "ios" {
		userPath = sshcore.ExpandPath("~/.ssh/known_hosts")
	}
	expandedApp := sshcore.ExpandPath(appPath)
	if expandedApp != "" && userPath != "" && filepath.Clean(expandedApp) == filepath.Clean(userPath) {
		userPath = ""
	}
	if cfg.clock == nil {
		cfg.clock = time.Now
	}
	s := &FileTrustStore{appPath: expandedApp, userPath: userPath, clock: cfg.clock, legacyPins: make(map[string]legacyFingerprintPin)}
	if err := s.loadLegacyPinsLocked(); err != nil {
		return nil, err
	}
	if cfg.legacyJSONPath != "" {
		n, migrated, err := s.migrateLegacyJSON(cfg.legacyJSONPath)
		if err != nil {
			return nil, err
		}
		s.migration.JSONEntriesImported, s.migration.JSONMigrated = n, migrated
	}
	if len(cfg.legacyAliasTargets) > 0 {
		n, err := s.MigrateLegacySSHMonAliases(cfg.legacyAliasTargets)
		if err != nil {
			return nil, err
		}
		s.migration.AliasesRewritten = n
	}
	return s, nil
}

func (s *FileTrustStore) Path() string {
	if s == nil {
		return ""
	}
	return s.appPath
}

func (s *FileTrustStore) MigrationReport() MigrationReport {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.migration
}

func (s *FileTrustStore) nowUTC() time.Time { return s.clock().UTC().Truncate(time.Second) }

type knownHostAddr string

func (a knownHostAddr) Network() string { return "tcp" }
func (a knownHostAddr) String() string  { return string(a) }

type nonCertKey struct{ ssh.PublicKey } // bypasses *ssh.Certificate branch to hit knownhosts @revoked map

func (s *FileTrustStore) Check(host string, port int, key ssh.PublicKey) (TrustResult, error) {
	d, err := s.CheckDetailed(host, port, key)
	return d.Result, err
}

func (s *FileTrustStore) CheckDetailed(host string, port int, key ssh.PublicKey) (TrustCheckDetail, error) {
	if s == nil {
		return TrustCheckDetail{}, fmt.Errorf("%w: trust store not configured", sshcore.ErrHostTrustRejected)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.checkDetailedLocked(host, port, key, true)
}

func (s *FileTrustStore) checkDetailedLocked(host string, port int, key ssh.PublicKey, promoteLegacy bool) (TrustCheckDetail, error) {
	if key == nil {
		return TrustCheckDetail{}, fmt.Errorf("%w: missing server public key", sshcore.ErrHostTrustRejected)
	}
	appVerify, appExists, err := loadKnownHostsFile(s.appPath)
	if err != nil {
		return TrustCheckDetail{}, err
	}
	userVerify, userExists, err := loadKnownHostsFile(s.userPath)
	if err != nil {
		return TrustCheckDetail{}, err
	}
	if checkRevoked(key, appVerify, userVerify) {
		return TrustCheckDetail{Result: TrustRevoked}, nil
	}
	if cert, isCert := key.(*ssh.Certificate); isCert {
		return checkCert(host, port, cert, appVerify, userVerify)
	}
	targets := knownHostMatchTargets(host, port)
	if s.appPath != "" && appExists {
		if d, err := checkFileForKey(s.appPath, appVerify, host, port, targets, key, TrustSourceApp); err != nil || d.Result != TrustUnknown {
			return d, err
		}
	} else if s.appPath == "" && len(s.memRaw) > 0 {
		if d, err := checkScopedBytes(s.memRaw, "<memory>", targets, key, TrustSourceApp); err != nil || d.Result != TrustUnknown {
			return d, err
		}
	}
	if d, matched, err := s.checkLegacyPinLocked(host, port, targets, key, promoteLegacy); err != nil || matched {
		return d, err
	}
	if userExists {
		return checkFileForKey(s.userPath, userVerify, host, port, targets, key, TrustSourceUser)
	}
	return TrustCheckDetail{Result: TrustUnknown}, nil
}

func loadKnownHostsFile(path string) (ssh.HostKeyCallback, bool, error) {
	if path == "" {
		return nil, false, nil
	}
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, fmt.Errorf("%w: read known_hosts %s: %w", sshcore.ErrHostTrustRejected, path, err)
	}
	if !info.Mode().IsRegular() {
		return nil, false, fmt.Errorf("%w: known_hosts must be a regular file: %s", sshcore.ErrHostTrustRejected, path)
	}
	cb, err := knownhosts.New(path)
	if err != nil {
		return nil, false, fmt.Errorf("%w: load known_hosts %s: %w", sshcore.ErrHostTrustRejected, path, err)
	}
	return cb, true, nil
}

func checkRevoked(key ssh.PublicKey, verifiers ...ssh.HostKeyCallback) bool {
	keys := []ssh.PublicKey{key}
	if cert, ok := key.(*ssh.Certificate); ok {
		for _, ck := range []ssh.PublicKey{cert.Key, cert.SignatureKey} {
			if ck != nil {
				keys = append(keys, ck)
			}
		}
	}
	const dummy = "revocation-check.invalid:22"
	for _, v := range verifiers {
		for _, k := range keys {
			var revoked *knownhosts.RevokedError
			if v != nil && errors.As(v(dummy, knownHostAddr(dummy), nonCertKey{k}), &revoked) {
				return true
			}
		}
	}
	return false
}

func checkCert(host string, port int, cert *ssh.Certificate, appVerify, userVerify ssh.HostKeyCallback) (TrustCheckDetail, error) {
	queryAddr, directScoped := knownHostQueryAddr(host, port)
	if directScoped {
		return TrustCheckDetail{}, fmt.Errorf("%w: certificate unsupported for scoped address %s", sshcore.ErrHostTrustRejected, host)
	}
	var lastErr error
	for _, p := range []struct {
		v   ssh.HostKeyCallback
		src TrustSource
	}{{appVerify, TrustSourceApp}, {userVerify, TrustSourceUser}} {
		if p.v == nil {
			continue
		}
		if lastErr = p.v(queryAddr, knownHostAddr(queryAddr), cert); lastErr == nil {
			return TrustCheckDetail{Result: TrustKnown, Source: p.src}, nil
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no host certificate authority configured")
	}
	return TrustCheckDetail{}, fmt.Errorf("%w: %w", sshcore.ErrHostTrustRejected, lastErr)
}

func checkFileForKey(path string, verify ssh.HostKeyCallback, host string, port int, targets []string, key ssh.PublicKey, source TrustSource) (TrustCheckDetail, error) {
	queryAddr, directScoped := knownHostQueryAddr(host, port)
	if directScoped {
		raw, err := os.ReadFile(path)
		if err != nil {
			return TrustCheckDetail{}, fmt.Errorf("%w: read known_hosts %s: %w", sshcore.ErrHostTrustRejected, path, err)
		}
		return checkScopedBytes(raw, path, targets, key, source)
	}
	d, err := runKnownHostsVerify(verify, queryAddr, key, source)
	if err != nil || d.Result != TrustUnknown {
		return d, err
	}
	if canonical, ep, ok := parseScopedHostPort(host); ok {
		bracketed := net.JoinHostPort(canonical, strconv.Itoa(ep))
		if _, _, serr := net.SplitHostPort(bracketed); bracketed != queryAddr && serr == nil {
			return runKnownHostsVerify(verify, bracketed, key, source)
		}
	}
	return TrustCheckDetail{Result: TrustUnknown}, nil
}

func runKnownHostsVerify(verify ssh.HostKeyCallback, queryAddr string, key ssh.PublicKey, source TrustSource) (TrustCheckDetail, error) {
	err := verify(queryAddr, knownHostAddr(queryAddr), key)
	if err == nil {
		return TrustCheckDetail{Result: TrustKnown, Source: source}, nil
	}
	var keyErr *knownhosts.KeyError
	if !errors.As(err, &keyErr) {
		return TrustCheckDetail{}, fmt.Errorf("%w: %w", sshcore.ErrHostTrustRejected, err)
	}
	if len(keyErr.Want) == 0 {
		return TrustCheckDetail{Result: TrustUnknown}, nil
	}
	want := slices.Clone(keyErr.Want)
	slices.SortFunc(want, func(a, b knownhosts.KnownKey) int {
		return cmp.Or(cmp.Compare(a.Line, b.Line), cmp.Compare(a.Key.Type(), b.Key.Type()))
	})
	return TrustCheckDetail{Result: TrustChanged, PreviousAlgorithm: want[0].Key.Type(), PreviousFingerprint: ssh.FingerprintSHA256(want[0].Key), Source: source}, nil
}

func (s *FileTrustStore) Accept(host string, port int, key ssh.PublicKey, replace bool) error {
	return s.AcceptWithScope(host, port, key, replace, "")
}

func (s *FileTrustStore) AcceptWithScope(host string, port int, key ssh.PublicKey, replace bool, scope string) error {
	if s == nil {
		return fmt.Errorf("%w: trust store not configured", sshcore.ErrHostTrustRejected)
	}
	h := strings.TrimSpace(host)
	if h == hashedHostLabel {
		return ErrTrustHashed
	}
	if h == "" || strings.ContainsAny(h, " \t\r\n\x00,") {
		return fmt.Errorf("%w: invalid host %q", sshcore.ErrHostTrustRejected, h)
	}
	p := normalizePort(port)
	s.mu.Lock()
	defer s.mu.Unlock()

	detail, err := s.checkDetailedLocked(h, p, key, true)
	if err != nil {
		return err
	}
	switch detail.Result {
	case TrustRevoked:
		return ErrHostKeyRevoked
	case TrustKnown:
		return nil
	case TrustChanged:
		if !replace {
			return ErrTrustHostChanged
		}
	}
	if err := s.upsertAppPinLocked(h, p, key, replace, scope, s.nowUTC()); err != nil {
		return fmt.Errorf("%w: persist known_hosts %s: %w", sshcore.ErrHostTrustRejected, s.appPath, err)
	}
	if replace && s.removeLegacyPinsLocked(knownHostMatchTargets(h, p)) > 0 {
		if err := s.saveLegacyPinsLocked(); err != nil {
			return fmt.Errorf("%w: persist legacy pins: %w", sshcore.ErrHostTrustRejected, err)
		}
	}
	return nil
}

func (s *FileTrustStore) upsertAppPinLocked(host string, port int, key ssh.PublicKey, replace bool, scope string, addedAt time.Time) error {
	token := formatKnownHostToken(host, port)
	raw, _, err := s.readAppRawLocked()
	if err != nil {
		return err
	}
	var pinTargets []string
	metaTargets := []string{token}
	if replace {
		pinTargets = knownHostMatchTargets(host, port)
		metaTargets = pinTargets
	}
	kept, _, err := removePlainKnownHostPins(raw, pinTargets, metaTargets)
	if err != nil {
		return err
	}
	kept = append(kept, formatMetaLine(token, addedAt, sanitizeScope(scope)), token+" "+formatAuthorizedKey(key))
	if s.appPath == "" {
		s.memRaw = joinKnownHostLines(kept)
		return nil
	}
	return writeKnownHosts(s.appPath, kept)
}

func (s *FileTrustStore) Reset(host string, port int) error {
	_, err := s.ResetWithCount(host, port)
	return err
}

func (s *FileTrustStore) ResetWithCount(host string, port int) (int, error) {
	if s == nil {
		return 0, fmt.Errorf("%w: trust store not configured", sshcore.ErrHostTrustRejected)
	}
	h := strings.TrimSpace(host)
	if h == "" {
		return 0, nil
	}
	if h == hashedHostLabel {
		return 0, ErrTrustHashed
	}
	targets := knownHostMatchTargets(h, normalizePort(port))
	s.mu.Lock()
	defer s.mu.Unlock()

	removed := 0
	raw, exists, err := s.readAppRawLocked()
	if err != nil {
		return 0, err
	}
	if exists {
		kept, n, scanErr := removePlainKnownHostPins(raw, targets, targets)
		if scanErr != nil {
			return 0, scanErr
		}
		if n > 0 {
			if s.appPath == "" {
				s.memRaw = joinKnownHostLines(kept)
			} else if err := writeKnownHosts(s.appPath, kept); err != nil {
				return 0, err
			}
			removed += n
		}
	}
	if n := s.removeLegacyPinsLocked(targets); n > 0 {
		if err := s.saveLegacyPinsLocked(); err != nil {
			return removed, err
		}
		removed += n
	}
	if removed > 0 {
		return removed, nil
	}
	appHashed, _ := bytesHasTokenMatch(raw, targets)
	userHashed, userPlain, err := fileHasTokenMatch(s.userPath, targets)
	if err != nil {
		return 0, err
	}
	if appHashed || userHashed {
		return 0, ErrTrustHashed
	}
	if userPlain {
		return 0, ErrTrustReadOnly
	}
	return 0, nil
}

func (s *FileTrustStore) readAppRawLocked() ([]byte, bool, error) {
	if s.appPath == "" {
		return s.memRaw, len(s.memRaw) > 0, nil
	}
	raw, err := os.ReadFile(s.appPath)
	if errors.Is(err, os.ErrNotExist) {
		return nil, false, nil
	}
	return raw, err == nil, err
}

func (s *FileTrustStore) List() ([]TrustEntry, error) {
	if s == nil {
		return []TrustEntry{}, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]TrustEntry, 0)
	var entries []TrustEntry
	var err error
	if s.appPath != "" {
		entries, err = listKnownHostsFile(s.appPath, TrustSourceApp)
	} else if len(s.memRaw) > 0 {
		entries, err = listKnownHostsBytes(s.memRaw, "<memory>", s.nowUTC(), TrustSourceApp)
	}
	if err != nil {
		return nil, err
	}
	out = append(out, entries...)
	if s.userPath != "" {
		if entries, err = listKnownHostsFile(s.userPath, TrustSourceUser); err != nil {
			return nil, err
		}
		out = append(out, entries...)
	}
	slices.SortFunc(out, func(a, b TrustEntry) int {
		return cmp.Or(cmp.Compare(a.Source, b.Source), cmp.Compare(a.Host, b.Host), cmp.Compare(a.Port, b.Port), cmp.Compare(a.Algorithm, b.Algorithm), cmp.Compare(a.FingerprintSHA256, b.FingerprintSHA256))
	})
	return out, nil
}
