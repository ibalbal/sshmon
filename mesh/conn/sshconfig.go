package conn

import (
	"bytes"
	"context"
	"encoding/pem"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

const (
	defaultSSHBinary              = "/usr/bin/ssh"
	defaultSSHConfigTimeout       = 2 * time.Second
	defaultSSHConfigOutputLimit   = 256 * 1024
	defaultSSHConfigCacheTTL      = 30 * time.Second
	defaultSSHConfigCacheCapacity = 256
	defaultSSHConfigWaitDelay     = 500 * time.Millisecond
	maxInspectedKeyFileBytes      = 16 * 1024
)

// SSHConfigOption configures an OpenSSHConfigResolver.
type SSHConfigOption func(*OpenSSHConfigResolver)

// Functional options overriding OpenSSHConfigResolver defaults. Non-positive
// cache TTL or capacity disables caching; empty binary or non-positive timeout/limit are ignored.
func WithSSHBinary(path string) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) {
		if s := strings.TrimSpace(path); s != "" {
			r.binary = s
		}
	}
}

// WithSSHConfigFile uses an explicit config in place of the default user and system configs.
func WithSSHConfigFile(path string) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) { r.configFile = path }
}

func WithSSHConfigTimeout(d time.Duration) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) {
		if d > 0 {
			r.timeout = d
		}
	}
}
func WithSSHConfigOutputLimit(limit int64) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) {
		if limit > 0 {
			r.outputLimit = limit
		}
	}
}
func WithSSHConfigCacheTTL(ttl time.Duration) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) { r.cacheTTL = max(ttl, 0) }
}
func WithSSHConfigCacheCapacity(maxEntries int) SSHConfigOption {
	return func(r *OpenSSHConfigResolver) { r.cacheCap = max(maxEntries, 0) }
}

type sshConfigCacheEntry struct {
	value   SSHConfigResult
	expires time.Time
	seq     uint64
}

// OpenSSHConfigResolver resolves effective ssh_config directives by running
// `ssh -G` with a bounded timeout, bounded stdout capture, and bounded TTL cache.
type OpenSSHConfigResolver struct {
	binary      string
	configFile  string
	timeout     time.Duration
	outputLimit int64
	cacheTTL    time.Duration
	cacheCap    int
	offline     bool

	now func() time.Time
	run func(ctx context.Context, binary string, args []string) (string, error)

	mu      sync.Mutex
	entries map[string]sshConfigCacheEntry
	nextSeq uint64
}

var _ SSHConfigResolver = (*OpenSSHConfigResolver)(nil)

// NewOpenSSHConfigResolver constructs an OpenSSHConfigResolver with defaults:
// `/usr/bin/ssh` (fallback `exec.LookPath("ssh")`), 2s timeout, 256 KiB output
// limit, 30s cache TTL, and 256-entry cache capacity.
func NewOpenSSHConfigResolver(opts ...SSHConfigOption) *OpenSSHConfigResolver {
	r := &OpenSSHConfigResolver{
		timeout:     defaultSSHConfigTimeout,
		outputLimit: defaultSSHConfigOutputLimit,
		cacheTTL:    defaultSSHConfigCacheTTL,
		cacheCap:    defaultSSHConfigCacheCapacity,
		now:         time.Now,
	}
	r.run = r.execSSH
	for _, opt := range opts {
		if opt != nil {
			opt(r)
		}
	}
	if r.binary == "" {
		r.binary = resolveDefaultSSHBinary()
	}
	return r
}

func resolveDefaultSSHBinary() string {
	if info, err := os.Stat(defaultSSHBinary); err == nil && !info.IsDir() {
		return defaultSSHBinary
	}
	if found, err := exec.LookPath("ssh"); err == nil && found != "" {
		return found
	}
	return defaultSSHBinary
}

// Executable is the same ssh binary used for configuration and managed sessions.
func (r *OpenSSHConfigResolver) Executable() string { return r.binary }

// Resolve runs `ssh -G` for host (and optional username) or returns a valid cached entry.
func (r *OpenSSHConfigResolver) Resolve(ctx context.Context, host, username string) (SSHConfigResult, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	h, err := validateSSHConfigArg(host, "host", false)
	if err != nil {
		return SSHConfigResult{}, err
	}
	u, err := validateSSHConfigArg(username, "username", true)
	if err != nil {
		return SSHConfigResult{}, err
	}
	if err := ctx.Err(); err != nil {
		return SSHConfigResult{}, err
	}

	key := u + "\x00" + h
	if hit, ok := r.cacheGet(key, r.now()); ok {
		return hit, nil
	}

	args := make([]string, 0, 11)
	args = append(args, "-G")
	if r.configFile != "" {
		args = append(args, "-F", r.configFile)
	}
	if r.offline {
		args = append(args, "-o", "CanonicalizeHostname=no", "-o", "CanonicalizePermittedCNAMEs=none")
	}
	if u != "" {
		args = append(args, "-l", u)
	}
	args = append(args, "--", h)

	runCtx, cancel := context.WithTimeout(ctx, r.timeout)
	defer cancel()

	out, err := r.run(runCtx, r.binary, args)
	if err != nil {
		return SSHConfigResult{}, err
	}
	parsed := ParseSSHConfigOutput(out)
	r.cachePut(key, parsed, r.now())
	return cloneSSHConfigResult(parsed), nil
}

func (r *OpenSSHConfigResolver) execSSH(ctx context.Context, binary string, args []string) (string, error) {
	cmd := exec.CommandContext(ctx, binary, args...)
	cmd.Stdin = nil
	cmd.Stderr = io.Discard
	cmd.WaitDelay = defaultSSHConfigWaitDelay

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return "", fmt.Errorf("ssh -G stdout pipe: %w", err)
	}
	if err := cmd.Start(); err != nil {
		return "", fmt.Errorf("ssh -G start: %w", err)
	}

	data, readErr := io.ReadAll(io.LimitReader(stdout, r.outputLimit))
	if int64(len(data)) == r.outputLimit {
		// Drain excess bytes so the child cannot stall on a full pipe before Wait returns.
		_, _ = io.Copy(io.Discard, stdout)
	}
	waitErr := cmd.Wait()

	if ctxErr := ctx.Err(); ctxErr != nil {
		return "", fmt.Errorf("ssh -G: %w", ctxErr)
	}
	if waitErr != nil {
		return "", fmt.Errorf("ssh -G: %w", waitErr)
	}
	if readErr != nil {
		return "", fmt.Errorf("ssh -G read stdout: %w", readErr)
	}
	return string(data), nil
}

func (r *OpenSSHConfigResolver) cacheGet(key string, now time.Time) (SSHConfigResult, bool) {
	if r.cacheTTL <= 0 || r.cacheCap <= 0 {
		return SSHConfigResult{}, false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	hit, ok := r.entries[key]
	if !ok {
		return SSHConfigResult{}, false
	}
	if !hit.expires.After(now) {
		delete(r.entries, key)
		return SSHConfigResult{}, false
	}
	return cloneSSHConfigResult(hit.value), true
}

func (r *OpenSSHConfigResolver) cachePut(key string, val SSHConfigResult, now time.Time) {
	if r.cacheTTL <= 0 || r.cacheCap <= 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.entries == nil {
		r.entries = make(map[string]sshConfigCacheEntry)
	}
	if _, exists := r.entries[key]; !exists && len(r.entries) >= r.cacheCap {
		for k, e := range r.entries {
			if !e.expires.After(now) {
				delete(r.entries, k)
			}
		}
		if len(r.entries) >= r.cacheCap {
			var oldestKey string
			var oldestEntry sshConfigCacheEntry
			first := true
			for k, e := range r.entries {
				if first || e.expires.Before(oldestEntry.expires) ||
					(e.expires.Equal(oldestEntry.expires) && e.seq < oldestEntry.seq) {
					oldestKey, oldestEntry, first = k, e, false
				}
			}
			if !first {
				delete(r.entries, oldestKey)
			}
		}
	}
	r.nextSeq++
	r.entries[key] = sshConfigCacheEntry{value: cloneSSHConfigResult(val), expires: now.Add(r.cacheTTL), seq: r.nextSeq}
}

func validateSSHConfigArg(raw, label string, allowEmpty bool) (string, error) {
	if strings.ContainsAny(raw, "\r\n\x00") {
		return "", fmt.Errorf("%w: ssh config %s contains control characters", ErrInvalidTarget, label)
	}
	v := strings.TrimSpace(raw)
	if (!allowEmpty && v == "") || strings.HasPrefix(v, "-") {
		return "", fmt.Errorf("%w: invalid ssh config %s %q", ErrInvalidTarget, label, v)
	}
	return v, nil
}

func cloneSSHConfigResult(in SSHConfigResult) SSHConfigResult {
	out := in
	if in.IdentityFiles != nil {
		out.IdentityFiles = append([]string(nil), in.IdentityFiles...)
	}
	return out
}

// ParseSSHConfigOutput parses case-insensitive `key value` lines produced by `ssh -G`.
// Single-value directives follow OpenSSH first-match-wins semantics.
// IdentityFile entries are deduplicated in order, ignoring empty values and "none".
// IdentityAgent preserves "none" so callers can honor disabled agent usage.
func ParseSSHConfigOutput(output string) SSHConfigResult {
	var res SSHConfigResult
	var seenGSSAPI bool
	seenIdentities := make(map[string]struct{})
	setOnce := func(dst *string, val string) {
		if *dst == "" {
			*dst = val
		}
	}

	for _, rawLine := range strings.Split(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		sep := strings.IndexAny(line, " \t")
		if sep <= 0 {
			continue
		}
		key := strings.ToLower(line[:sep])
		val := strings.TrimSpace(line[sep+1:])
		if val == "" {
			continue
		}
		switch key {
		case "hostname":
			setOnce(&res.Hostname, val)
		case "port":
			if res.Port == 0 {
				if p, err := strconv.Atoi(val); err == nil && p > 0 && p <= 65535 {
					res.Port = p
				}
			}
		case "user":
			setOnce(&res.User, val)
		case "proxycommand":
			setOnce(&res.ProxyCommand, val)
		case "proxyjump":
			setOnce(&res.ProxyJump, val)
		case "identityfile":
			if !strings.EqualFold(val, "none") {
				if _, dup := seenIdentities[val]; !dup {
					seenIdentities[val] = struct{}{}
					res.IdentityFiles = append(res.IdentityFiles, val)
				}
			}
		case "identityagent":
			setOnce(&res.IdentityAgent, val)
		case "securitykeyprovider":
			setOnce(&res.SecurityKeyProvider, val)
		case "pkcs11provider":
			setOnce(&res.PKCS11Provider, val)
		case "gssapiauthentication":
			if !seenGSSAPI {
				seenGSSAPI = true
				res.GSSAPIAuthentication = strings.EqualFold(val, "yes") || strings.EqualFold(val, "true")
			}
		}
	}
	return res
}

func requiresOpenSSHFIDO2(ctx context.Context, t Target, sshCfg SSHConfigResult, mergedSSHConfigIdentities bool) bool {
	if len(t.ExternalKeys) > 0 {
		return false
	}
	type keySlot struct {
		inline, path string
		implicit     bool
	}
	slots := []keySlot{
		{inline: t.PrivateKeyPEM, path: t.PrivateKeyPath},
		{inline: t.CertificatePEM, path: t.CertificatePath},
	}
	implicitIdentities := mergedSSHConfigIdentities && isDefaultOpenSSHIdentityList(sshCfg.IdentityFiles)
	for _, raw := range t.IdentityFiles {
		slots = append(slots, keySlot{path: raw, implicit: implicitIdentities})
	}
	var keys []ssh.PublicKey
	for _, slot := range slots {
		key, suspected := inspectSecurityKey(slot.inline, slot.path, slot.implicit)
		if key != nil {
			keys = append(keys, key)
		} else if suspected {
			return true
		}
	}
	return len(keys) > 0 && !sshcore.AgentContainsKeys(ctx, t.IdentityAgent, keys)
}

func inspectSecurityKey(inline, identityFile string, implicit bool) (ssh.PublicKey, bool) {
	path := expandedKeyPath(identityFile)
	texts := []string{inline, readSmallKeyFile(path)}
	if path != "" && !strings.HasSuffix(strings.ToLower(path), ".pub") {
		texts = append(texts, readSmallKeyFile(path+".pub"))
	}
	// `ssh -G` lists default sk identities even when their files don't exist.
	suspected := isSKKeyPath(path) && (!implicit || expandedFileExists(path))
	for _, text := range texts {
		if text != "" && containsSKKeyMarker(text) {
			if key, ok := sshcore.ParseFIDO2PublicKey([]byte(text)); ok {
				return key, true
			}
			suspected = true
		}
	}
	return nil, suspected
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

func readSmallKeyFile(path string) string {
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
