package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

type ptyHandle interface {
	Read(p []byte) (int, error)
	Write(p []byte) (int, error)
	Resize(cols, rows uint16) error
	RefreshSize(cols, rows uint16) error
	Wait() int
	Terminate()
	Close() error
}

const (
	defaultPTYRingCapacity      = 256 * 1024        // 256 KiB plain shell default
	defaultAgentPTYRingCapacity = 2 * 1024 * 1024   // 2 MiB agent session default
	minPTYRingCapacity          = 256 * 1024        // 256 KiB floor when client requests explicit size
	maxPTYRingCapacity          = 4 * 1024 * 1024   // 4 MiB ceiling per session
	maxTotalPTYRingBytes        = 128 * 1024 * 1024 // 128 MiB global ring memory budget
	maxGrantPTYRingBytes        = 32 * 1024 * 1024  // 32 MiB per-grant ring budget cap (prevents cross-account DoS)
	defaultPTYDetachedTTL       = 12 * time.Hour
	defaultPTYExitedTTL         = 5 * time.Minute
	maxManagedPTYSessions       = 64
	maxPTYOutboundChunk         = 32 * 1024
	maxPTYPendingControlFrames  = 32
	maxPTYEnvOverrides          = 128
	maxPTYEnvKeyBytes           = 128
	maxPTYEnvValueBytes         = 32 * 1024
	maxPTYCommandArgs           = 256
	maxPTYLabels                = 32
	maxPTYLabelKeyBytes         = 64
	maxPTYLabelValueBytes       = 256

	// PTYOverflowRecoverySequence cancels any partial VT escape/UTF-8 sequence (CAN 0x18),
	// disables DEC 2026 synchronized output, restores cursor visibility (DECTCEM), and resets
	// SGR attributes after a genuine detached or lagging-observer ring-buffer overflow.
	PTYOverflowRecoverySequence = "\x18\x1b[?2026l\x1b[?25h\x1b[0m"
)

// ptyLaunchSpec carries validated optional launch parameters for Unix and Windows PTYs.
type ptyLaunchSpec struct {
	Cwd     string
	Command string
	Args    []string
	Env     map[string]string
	Term    string
}

type ptyEnvKV struct {
	key string
	val string
}

var blockedPTYEnvKeys = map[string]struct{}{
	// Shell startup / parsing injection
	"BASH_ENV":       {},
	"ENV":            {},
	"IFS":            {},
	"CDPATH":         {},
	"GLOBIGNORE":     {},
	"PROMPT_COMMAND": {},
	"PS4":            {},
	"SHELLOPTS":      {},
	"BASHOPTS":       {},
	"ZDOTDIR":        {},
	"FPATH":          {},
	"SHELL":          {},
	"PATH":           {},
	// Dynamic linker / glibc loader injection
	"GCONV_PATH":       {},
	"GETCONF_DIR":      {},
	"GLIBC_TUNABLES":   {},
	"HOSTALIASES":      {},
	"LOCALDOMAIN":      {},
	"LOCPATH":          {},
	"MALLOC_TRACE":     {},
	"NIS_PATH":         {},
	"NLSPATH":          {},
	"RESOLV_HOST_CONF": {},
	"RES_OPTIONS":      {},
	// Interpreter / runtime / crypto / git command injection
	"PYTHONPATH":               {},
	"PYTHONSTARTUP":            {},
	"PYTHONHOME":               {},
	"NODE_OPTIONS":             {},
	"NODE_PATH":                {},
	"PERL5OPT":                 {},
	"PERL5LIB":                 {},
	"PERLLIB":                  {},
	"RUBYOPT":                  {},
	"RUBYLIB":                  {},
	"JAVA_TOOL_OPTIONS":        {},
	"_JAVA_OPTIONS":            {},
	"JDK_JAVA_OPTIONS":         {},
	"DOTNET_STARTUP_HOOKS":     {},
	"COR_ENABLE_PROFILING":     {},
	"COR_PROFILER":             {},
	"CORECLR_ENABLE_PROFILING": {},
	"CORECLR_PROFILER":         {},
	"OPENSSL_CONF":             {},
	"OPENSSL_ENGINES":          {},
	"GIT_SSH_COMMAND":          {},
	"GIT_EXEC_PATH":            {},
	"GIT_TEMPLATE_DIR":         {},
	"GIT_EXTERNAL_DIFF":        {},
	// Windows system / shell lookup hijacking
	"COMSPEC":      {},
	"PATHEXT":      {},
	"PSMODULEPATH": {},
	"SYSTEMROOT":   {},
	"WINDIR":       {},
}

var blockedPTYEnvPrefixes = []string{
	"LD_",
	"DYLD_",
	"BASH_FUNC_",
}

func isValidPTYEnvKey(key string) bool {
	if len(key) == 0 || len(key) > maxPTYEnvKeyBytes {
		return false
	}
	for i := 0; i < len(key); i++ {
		ch := key[i]
		isAlpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
		isDigit := ch >= '0' && ch <= '9'
		if i == 0 {
			if !isAlpha && ch != '_' {
				return false
			}
			continue
		}
		if !isAlpha && !isDigit && ch != '_' {
			return false
		}
	}
	return true
}

func isForbiddenPTYEnvKey(key string) bool {
	upper := strings.ToUpper(key)
	if _, blocked := blockedPTYEnvKeys[upper]; blocked {
		return true
	}
	for _, prefix := range blockedPTYEnvPrefixes {
		if strings.HasPrefix(upper, prefix) {
			return true
		}
	}
	return false
}

func isUTF8LocaleValue(val string) bool {
	upper := strings.ToUpper(strings.TrimSpace(val))
	return strings.Contains(upper, "UTF-8") || strings.Contains(upper, "UTF8")
}

// mergeUnixPTYEnv builds a Unix PTY process environment from base, preserving inherited proxy
// variables untouched unless explicitly present in overrides (N10) while keeping UTF-8 locale
// setup intact.
func mergeUnixPTYEnv(base []string, term string, overrides []ptyEnvKV, fallbackUTF8 func() string) []string {
	overrideIdx := make(map[string]string, len(overrides))
	effectiveTerm := sanitizeTerm(term)
	for _, kv := range overrides {
		if kv.key == "TERM" {
			effectiveTerm = sanitizeTerm(kv.val)
			continue
		}
		if kv.key == "LANG" && !isUTF8LocaleValue(kv.val) {
			continue
		}
		overrideIdx[kv.key] = kv.val
	}

	out := make([]string, 0, len(base)+len(overrides)+3)
	hasUTF8Lang := false
	hasColorTerm := false
	for _, kv := range base {
		k, val, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		if k == "TERM" || strings.HasPrefix(k, "LC_") {
			// Strip TERM and all LC_* (especially LC_ALL=C inherited from daemon supervisor,
			// which otherwise overrides LANG and forces 7-bit ASCII '?' output in ls/shells).
			continue
		}
		if _, overridden := overrideIdx[k]; overridden {
			continue
		}
		if k == "LANG" {
			if isUTF8LocaleValue(val) {
				hasUTF8Lang = true
				out = append(out, kv)
			}
			continue
		}
		if k == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv)
	}

	for _, kv := range overrides {
		if kv.key == "TERM" {
			continue
		}
		if kv.key == "LANG" {
			if isUTF8LocaleValue(kv.val) {
				hasUTF8Lang = true
				out = append(out, kv.key+"="+kv.val)
			}
			continue
		}
		if strings.HasPrefix(kv.key, "LC_") {
			if isUTF8LocaleValue(kv.val) {
				out = append(out, kv.key+"="+kv.val)
			}
			continue
		}
		if kv.key == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv.key+"="+kv.val)
	}

	if !hasUTF8Lang && fallbackUTF8 != nil {
		if verified := fallbackUTF8(); verified != "" {
			out = append(out, "LANG="+verified)
		}
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+effectiveTerm)
	return out
}

// mergeWindowsPTYEnv builds a Windows PTY process environment from base, deduplicating override
// keys case-insensitively so CreateProcessW never receives duplicate keys differing only in case,
// and leaving inherited proxy variables untouched unless explicitly in overrides (N10).
func mergeWindowsPTYEnv(base []string, term string, overrides []ptyEnvKV) []string {
	deduped := make([]ptyEnvKV, 0, len(overrides))
	posByUpper := make(map[string]int, len(overrides))
	effectiveTerm := sanitizeTerm(term)
	for _, kv := range overrides {
		upper := strings.ToUpper(kv.key)
		if upper == "TERM" {
			effectiveTerm = sanitizeTerm(kv.val)
			continue
		}
		if idx, exists := posByUpper[upper]; exists {
			deduped[idx] = kv
		} else {
			posByUpper[upper] = len(deduped)
			deduped = append(deduped, kv)
		}
	}

	out := make([]string, 0, len(base)+len(deduped)+2)
	hasColorTerm := false
	for _, kv := range base {
		k, _, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		upper := strings.ToUpper(k)
		if upper == "TERM" {
			continue
		}
		if _, overridden := posByUpper[upper]; overridden {
			continue
		}
		if upper == "COLORTERM" {
			hasColorTerm = true
		}
		out = append(out, kv)
	}
	for _, kv := range deduped {
		if strings.EqualFold(kv.key, "COLORTERM") {
			hasColorTerm = true
		}
		out = append(out, kv.key+"="+kv.val)
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+effectiveTerm)
	return out
}

// sanitizePTYEnvOverrides validates and sorts custom PTY environment overrides, rejecting
// malformed keys/values and dangerous loader/shell/runtime injection variables.
// Inherited user proxy variables (HTTP_PROXY/HTTPS_PROXY/NO_PROXY/ALL_PROXY) are never altered
// unless explicitly specified in overrides (per N10).
func sanitizePTYEnvOverrides(overrides map[string]string) ([]ptyEnvKV, error) {
	if len(overrides) == 0 {
		return nil, nil
	}
	if len(overrides) > maxPTYEnvOverrides {
		return nil, fmt.Errorf("too many pty env overrides (%d > %d)", len(overrides), maxPTYEnvOverrides)
	}
	keys := make([]string, 0, len(overrides))
	for k := range overrides {
		if strings.ContainsRune(k, '=') || strings.ContainsRune(k, 0) || !isValidPTYEnvKey(k) {
			return nil, fmt.Errorf("invalid pty env variable key %q", k)
		}
		if isForbiddenPTYEnvKey(k) {
			return nil, fmt.Errorf("forbidden pty env variable %q", k)
		}
		v := overrides[k]
		if strings.ContainsRune(v, 0) {
			return nil, fmt.Errorf("invalid NUL byte in pty env variable %q", k)
		}
		if len(v) > maxPTYEnvValueBytes {
			return nil, fmt.Errorf("pty env variable %q exceeds max length (%d)", k, maxPTYEnvValueBytes)
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]ptyEnvKV, 0, len(keys))
	for _, k := range keys {
		out = append(out, ptyEnvKV{key: k, val: overrides[k]})
	}
	return out, nil
}

func validatePTYCwd(raw string) (string, error) {
	cwd := strings.TrimSpace(raw)
	if cwd == "" {
		return "", nil
	}
	if strings.ContainsRune(cwd, 0) {
		return "", errors.New("invalid NUL byte in pty cwd")
	}
	if !filepath.IsAbs(cwd) {
		return "", fmt.Errorf("pty cwd %q must be an absolute path", cwd)
	}
	resolved, err := filepath.EvalSymlinks(cwd)
	if err != nil {
		return "", fmt.Errorf("invalid pty cwd %q: %w", cwd, err)
	}
	st, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("invalid pty cwd %q: %w", cwd, err)
	}
	if !st.IsDir() {
		return "", fmt.Errorf("pty cwd %q is not a directory", cwd)
	}
	return resolved, nil
}

func validatePTYCommand(rawCmd string, rawArgs []string) (string, []string, error) {
	cmd := strings.TrimSpace(rawCmd)
	if cmd == "" {
		if len(rawArgs) > 0 {
			return "", nil, errors.New("pty args require an explicit command")
		}
		return "", nil, nil
	}
	if strings.ContainsAny(cmd, "\x00\r\n") {
		return "", nil, errors.New("invalid control character in pty command")
	}
	if len(rawArgs) > maxPTYCommandArgs {
		return "", nil, fmt.Errorf("too many pty args (%d > %d)", len(rawArgs), maxPTYCommandArgs)
	}
	args := make([]string, len(rawArgs))
	for i, a := range rawArgs {
		if strings.ContainsRune(a, 0) {
			return "", nil, fmt.Errorf("invalid NUL byte in pty arg %d", i)
		}
		args[i] = a
	}
	return cmd, args, nil
}

func validatePTYLaunchSpec(spec ptyLaunchSpec) (ptyLaunchSpec, []ptyEnvKV, error) {
	cwd, err := validatePTYCwd(spec.Cwd)
	if err != nil {
		return ptyLaunchSpec{}, nil, err
	}
	cmd, args, err := validatePTYCommand(spec.Command, spec.Args)
	if err != nil {
		return ptyLaunchSpec{}, nil, err
	}
	envKVs, err := sanitizePTYEnvOverrides(spec.Env)
	if err != nil {
		return ptyLaunchSpec{}, nil, err
	}
	clean := ptyLaunchSpec{
		Cwd:     cwd,
		Command: cmd,
		Args:    args,
		Term:    sanitizeTerm(spec.Term),
	}
	if len(envKVs) > 0 {
		clean.Env = make(map[string]string, len(envKVs))
		for _, kv := range envKVs {
			clean.Env[kv.key] = kv.val
		}
	}
	return clean, envKVs, nil
}

func sanitizePTYLabels(raw map[string]string) map[string]string {
	if len(raw) == 0 {
		return nil
	}
	keys := make([]string, 0, len(raw))
	for k := range raw {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make(map[string]string, min(len(raw), maxPTYLabels))
	for _, k := range keys {
		if len(out) >= maxPTYLabels {
			break
		}
		ck := strings.TrimSpace(k)
		if ck == "" || len(ck) > maxPTYLabelKeyBytes || strings.ContainsRune(ck, 0) {
			continue
		}
		cv := strings.TrimSpace(raw[k])
		if len(cv) > maxPTYLabelValueBytes {
			cv = cv[:maxPTYLabelValueBytes]
		}
		if strings.ContainsRune(cv, 0) {
			continue
		}
		out[ck] = cv
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func cloneStringMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func sanitizePTYSessionID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
			return ""
		}
	}
	return s
}

func generatePTYSessionID() string {
	var b [12]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("mpty-%d", time.Now().UnixNano())
	}
	return "mpty-" + hex.EncodeToString(b[:])
}

func normalizePTYAttachMode(raw string) (string, error) {
	mode := strings.ToLower(strings.TrimSpace(raw))
	switch mode {
	case "", proto.PTYAttachAttach:
		return proto.PTYAttachAttach, nil
	case proto.PTYAttachCreate, proto.PTYAttachObserve, proto.PTYAttachTakeover:
		return mode, nil
	default:
		return "", fmt.Errorf("invalid attachMode %q", raw)
	}
}

func normalizePTYWriteMode(raw string) (string, error) {
	mode := strings.ToLower(strings.TrimSpace(raw))
	switch mode {
	case "", proto.PTYWriteModeExclusive:
		return proto.PTYWriteModeExclusive, nil
	case proto.PTYWriteModeShared:
		return proto.PTYWriteModeShared, nil
	default:
		return "", fmt.Errorf("invalid writeMode %q", raw)
	}
}

func resolvePTYRingCapacity(requested int, labels map[string]string, managerDefault int) int {
	if requested > 0 {
		if requested < minPTYRingCapacity {
			return minPTYRingCapacity
		}
		if requested > maxPTYRingCapacity {
			return maxPTYRingCapacity
		}
		return requested
	}
	if agentKind := strings.TrimSpace(labels["agentKind"]); agentKind != "" && !strings.EqualFold(agentKind, "none") {
		return defaultAgentPTYRingCapacity
	}
	if managerDefault > 0 {
		return managerDefault
	}
	return defaultPTYRingCapacity
}

func firstNonEmptyString(values ...string) string {
	for _, v := range values {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

// ptyCallerIdentity captures the verified peer identity behind a PEER_PTY or PEER_PTY_CTRL stream.
type ptyCallerIdentity struct {
	pub              ed25519.PublicKey
	userID           string // OwnerUserID for same-account peer, GranteeUserID for GrantTicket
	nodeID           string
	deviceName       string
	clientInstanceID string
	grantID          string
	shareID          string
	maxSessions      int   // GrantTicketPayload.MaxSessions (0 = unlimited)
	grantExpiresAt   int64 // GrantTicketPayload.ExpiresAt Unix seconds (0 = unset)
	isGuest          bool  // true when authenticated via cross-account GrantTicket
}

type ptyAttachment struct {
	gen              uint64
	pub              ed25519.PublicKey
	nodeID           string
	clientInstanceID string
	deviceName       string
	role             string // proto.PTYRoleController | proto.PTYRoleObserver
	cols             uint16
	rows             uint16
	lastActiveAt     time.Time

	cancel          context.CancelFunc
	stream          io.ReadWriteCloser
	streamCancelled bool // set under s.mu when terminateWithRevoke already issued CancelRead/CancelWrite
	cursor          uint64
	wakeCh          chan struct{}
	pendingPong     bool
	pendingCtrl     [][]byte
}

func (a *ptyAttachment) signalWake() {
	if a == nil || a.wakeCh == nil {
		return
	}
	select {
	case a.wakeCh <- struct{}{}:
	default:
	}
}

func (a *ptyAttachment) enqueueControlLocked(raw []byte) {
	if a == nil || len(raw) == 0 {
		return
	}
	if len(a.pendingCtrl) >= maxPTYPendingControlFrames {
		copy(a.pendingCtrl, a.pendingCtrl[1:])
		a.pendingCtrl[len(a.pendingCtrl)-1] = raw
	} else {
		a.pendingCtrl = append(a.pendingCtrl, raw)
	}
	a.signalWake()
}

type managedPTYSession struct {
	id          string
	ownerUserID string
	shareScope  string // proto.PTYShareScopeAccount | PTYShareScopeGrant | PTYShareScopePubKey
	ownerPub    ed25519.PublicKey
	grantID     string
	shareID     string
	cwd         string
	command     string
	args        []string
	labels      map[string]string
	createdAt   time.Time
	manager     *ptySessionManager

	pty ptyHandle

	// ringCap mirrors len(ring) and is only updated while holding BOTH manager.mu and s.mu.
	ringCap int

	mu            sync.Mutex
	ring          []byte
	ringStart     int
	ringLen       int
	totalBytes    uint64
	spaceCh       chan struct{}
	attachments   map[uint64]*ptyAttachment
	controllerID  uint64
	writeMode     string // proto.PTYWriteModeExclusive | proto.PTYWriteModeShared
	cols          uint16
	rows          uint16
	attachSeq     uint64
	exited        bool
	exitCode      int
	exitDelivered bool
	closed        bool
	detachedAt    time.Time
	detachTimer   *time.Timer
	exitedTimer   *time.Timer
	readLoopDone  chan struct{}
}

type ptySessionManager struct {
	mu                sync.Mutex
	sessions          map[string]*managedPTYSession
	pendingSessions   int
	pendingRingBytes  int64
	pendingByGrant    map[string]int
	pendingRingGrant  map[string]int64
	detachedTTL       time.Duration
	exitedTTL         time.Duration
	ringCap           int
	maxTotalRingBytes int64
	maxGrantRingBytes int64
	startFn           func(cols, rows uint16, spec ptyLaunchSpec) (ptyHandle, error)
}

func newPTYSessionManager() *ptySessionManager {
	return &ptySessionManager{
		sessions:          make(map[string]*managedPTYSession),
		detachedTTL:       defaultPTYDetachedTTL,
		exitedTTL:         defaultPTYExitedTTL,
		ringCap:           defaultPTYRingCapacity,
		maxTotalRingBytes: maxTotalPTYRingBytes,
		maxGrantRingBytes: maxGrantPTYRingBytes,
	}
}

func (m *ptySessionManager) SetDetachedTTLForTest(d time.Duration) {
	m.mu.Lock()
	if d > 0 {
		m.detachedTTL = d
	}
	m.mu.Unlock()
}

func (m *ptySessionManager) getDetachedTTL() time.Duration {
	m.mu.Lock()
	d := m.detachedTTL
	m.mu.Unlock()
	if d <= 0 {
		return defaultPTYDetachedTTL
	}
	return d
}

func (m *ptySessionManager) getExitedTTL() time.Duration {
	m.mu.Lock()
	d := m.exitedTTL
	m.mu.Unlock()
	if d <= 0 {
		return defaultPTYExitedTTL
	}
	return d
}

func (m *ptySessionManager) ActiveCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.sessions)
}

func (m *ptySessionManager) usedRingBytesLocked() int64 {
	total := m.pendingRingBytes
	for _, sess := range m.sessions {
		if sess.ringCap > 0 {
			total += int64(sess.ringCap)
			continue
		}
		sess.mu.Lock()
		total += int64(len(sess.ring))
		sess.mu.Unlock()
	}
	return total
}

func (m *ptySessionManager) TotalRingBytes() int64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.usedRingBytesLocked()
}

func (m *ptySessionManager) grantUsageLocked(grantID string) (count int, ringBytes int64) {
	if grantID == "" {
		return 0, 0
	}
	count = m.pendingByGrant[grantID]
	ringBytes = m.pendingRingGrant[grantID]
	for _, sess := range m.sessions {
		if sess.grantID != grantID {
			continue
		}
		sess.mu.Lock()
		closed := sess.closed
		rc := sess.ringCap
		if rc <= 0 {
			rc = len(sess.ring)
		}
		sess.mu.Unlock()
		if !closed {
			count++
			ringBytes += int64(rc)
		}
	}
	return count, ringBytes
}

func (s *managedPTYSession) authorizeCaller(caller ptyCallerIdentity) error {
	callerGrantID := strings.TrimSpace(caller.grantID)
	callerUserID := strings.TrimSpace(caller.userID)

	// Cross-account GrantTicket sessions stay strictly scoped to matching grantID + granteeUserID
	// (falling back to ownerPub only if ownerUserID was empty).
	if s.shareScope == proto.PTYShareScopeGrant || s.grantID != "" {
		if callerGrantID == "" || callerGrantID != s.grantID {
			return errors.New("pty session belongs to a different grant or peer identity")
		}
		if s.ownerUserID != "" {
			if callerUserID == "" || callerUserID != s.ownerUserID {
				return errors.New("pty session belongs to a different account")
			}
			return nil
		}
		if len(s.ownerPub) == 0 || subtle.ConstantTimeCompare(s.ownerPub, caller.pub) != 1 {
			return errors.New("pty session belongs to a different peer identity")
		}
		return nil
	}

	// Same-account approved non-guest devices may attach concurrently without failing ownerPub mismatch.
	if s.ownerUserID != "" {
		if caller.isGuest || callerGrantID != "" {
			return errors.New("pty session belongs to a different account")
		}
		if callerUserID == "" || callerUserID != s.ownerUserID {
			return errors.New("pty session belongs to a different account")
		}
		return nil
	}

	// Legacy pubkey-only sessions (e.g. local unit fixtures with empty ownerUserID): constant-time pubkey equality.
	if caller.isGuest || callerGrantID != "" {
		return errors.New("pty session belongs to a different peer identity")
	}
	if len(s.ownerPub) == 0 || subtle.ConstantTimeCompare(s.ownerPub, caller.pub) != 1 {
		return errors.New("pty session belongs to a different peer identity")
	}
	return nil
}

func (s *managedPTYSession) canCallerTerminateViaCtrl(caller ptyCallerIdentity) bool {
	if err := s.authorizeCaller(caller); err != nil {
		return false
	}
	callerUserID := strings.TrimSpace(caller.userID)
	// Same-account non-guest owner can always terminate their own session via PEER_PTY_CTRL.
	if s.shareScope == proto.PTYShareScopeAccount && !caller.isGuest && s.ownerUserID != "" && callerUserID == s.ownerUserID {
		return true
	}
	// Legacy pubkey-only session: authorizeCaller already proved exact ownerPub match.
	if s.shareScope == proto.PTYShareScopePubKey || (s.shareScope == "" && s.grantID == "" && s.ownerUserID == "") {
		return true
	}
	// GrantTicket session: allow creator pubkey, active controller, or any authorized grant device when uncontrolled.
	if len(s.ownerPub) > 0 && subtle.ConstantTimeCompare(s.ownerPub, caller.pub) == 1 {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.controllerID == 0 {
		return true
	}
	ctrl := s.attachments[s.controllerID]
	if ctrl == nil {
		return true
	}
	if caller.nodeID != "" && caller.clientInstanceID != "" &&
		ctrl.nodeID == caller.nodeID && ctrl.clientInstanceID == caller.clientInstanceID {
		return true
	}
	if len(ctrl.pub) > 0 && subtle.ConstantTimeCompare(ctrl.pub, caller.pub) == 1 {
		return true
	}
	return false
}

type ptyCreateOptions struct {
	cols              uint16
	rows              uint16
	spec              ptyLaunchSpec
	attachMode        string
	writeMode         string
	labels            map[string]string
	ringCapacityBytes int
	startDetachedTTL  bool
}

func (m *ptySessionManager) getOrCreate(
	sessionID string,
	callerPub ed25519.PublicKey,
	grantID, shareID string,
	cols, rows uint16,
	termEnv string,
) (*managedPTYSession, bool, error) {
	return m.getOrCreateWithOptions(sessionID, ptyCallerIdentity{
		pub:     callerPub,
		grantID: grantID,
		shareID: shareID,
		isGuest: grantID != "",
	}, ptyCreateOptions{
		cols: cols,
		rows: rows,
		spec: ptyLaunchSpec{Term: termEnv},
	})
}

func (m *ptySessionManager) getOrCreateWithOptions(
	sessionID string,
	caller ptyCallerIdentity,
	opts ptyCreateOptions,
) (*managedPTYSession, bool, error) {
	caller.userID = strings.TrimSpace(caller.userID)
	caller.grantID = strings.TrimSpace(caller.grantID)
	caller.shareID = strings.TrimSpace(caller.shareID)
	if caller.grantExpiresAt > 0 && time.Now().Unix() >= caller.grantExpiresAt {
		return nil, false, errors.New("grantTicket expired")
	}
	attachMode, err := normalizePTYAttachMode(opts.attachMode)
	if err != nil {
		return nil, false, err
	}
	writeMode, err := normalizePTYWriteMode(opts.writeMode)
	if err != nil {
		return nil, false, err
	}
	cols := opts.cols
	rows := opts.rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}

	m.mu.Lock()
	if existing, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		if err := existing.authorizeCaller(caller); err != nil {
			return nil, false, err
		}
		existing.mu.Lock()
		isClosed := existing.closed
		existing.mu.Unlock()
		if !isClosed {
			if attachMode == proto.PTYAttachCreate {
				return nil, false, fmt.Errorf("pty session %q already exists", sessionID)
			}
			return existing, true, nil
		}
		// Previously closed session; fall through to recreate under lock.
		m.mu.Lock()
		if cur, stillThere := m.sessions[sessionID]; stillThere && cur == existing {
			delete(m.sessions, sessionID)
		}
	}

	if attachMode == proto.PTYAttachObserve {
		m.mu.Unlock()
		return nil, false, fmt.Errorf("pty session %q does not exist", sessionID)
	}
	m.mu.Unlock()

	cleanSpec, _, err := validatePTYLaunchSpec(opts.spec)
	if err != nil {
		return nil, false, err
	}
	cleanLabels := sanitizePTYLabels(opts.labels)

	m.mu.Lock()
	if existing, ok := m.sessions[sessionID]; ok {
		existing.mu.Lock()
		isClosed := existing.closed
		existing.mu.Unlock()
		if !isClosed {
			m.mu.Unlock()
			if err := existing.authorizeCaller(caller); err != nil {
				return nil, false, err
			}
			if attachMode == proto.PTYAttachCreate {
				return nil, false, fmt.Errorf("pty session %q already exists", sessionID)
			}
			return existing, true, nil
		}
		delete(m.sessions, sessionID)
	}

	if len(m.sessions)+m.pendingSessions >= maxManagedPTYSessions {
		m.mu.Unlock()
		return nil, false, fmt.Errorf("max concurrent persistent PTY sessions (%d) reached", maxManagedPTYSessions)
	}
	ringCap := resolvePTYRingCapacity(opts.ringCapacityBytes, cleanLabels, m.ringCap)
	if caller.grantID != "" {
		grantCount, grantRing := m.grantUsageLocked(caller.grantID)
		if caller.maxSessions > 0 && grantCount >= caller.maxSessions {
			m.mu.Unlock()
			return nil, false, fmt.Errorf("grant maxSessions (%d) reached for persistent PTY sessions", caller.maxSessions)
		}
		grantBudget := m.maxGrantRingBytes
		if grantBudget <= 0 {
			grantBudget = maxGrantPTYRingBytes
		}
		if grantRing+int64(ringCap) > grantBudget {
			m.mu.Unlock()
			return nil, false, fmt.Errorf("grant PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", grantRing, ringCap, grantBudget)
		}
	}
	budget := m.maxTotalRingBytes
	if budget <= 0 {
		budget = maxTotalPTYRingBytes
	}
	used := m.usedRingBytesLocked()
	if used+int64(ringCap) > budget {
		m.mu.Unlock()
		return nil, false, fmt.Errorf("PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", used, ringCap, budget)
	}
	m.pendingSessions++
	m.pendingRingBytes += int64(ringCap)
	if caller.grantID != "" {
		if m.pendingByGrant == nil {
			m.pendingByGrant = make(map[string]int)
		}
		if m.pendingRingGrant == nil {
			m.pendingRingGrant = make(map[string]int64)
		}
		m.pendingByGrant[caller.grantID]++
		m.pendingRingGrant[caller.grantID] += int64(ringCap)
	}
	starter := m.startFn
	m.mu.Unlock()

	reserved := true
	releaseReservationLocked := func() {
		if !reserved {
			return
		}
		m.pendingSessions--
		m.pendingRingBytes -= int64(ringCap)
		if caller.grantID != "" {
			if n := m.pendingByGrant[caller.grantID] - 1; n <= 0 {
				delete(m.pendingByGrant, caller.grantID)
			} else {
				m.pendingByGrant[caller.grantID] = n
			}
			if rb := m.pendingRingGrant[caller.grantID] - int64(ringCap); rb <= 0 {
				delete(m.pendingRingGrant, caller.grantID)
			} else {
				m.pendingRingGrant[caller.grantID] = rb
			}
		}
		reserved = false
	}
	defer func() {
		if !reserved {
			return
		}
		m.mu.Lock()
		releaseReservationLocked()
		m.mu.Unlock()
	}()

	if starter == nil {
		starter = startPTYWithSpec
	}
	ptyH, err := starter(cols, rows, cleanSpec)
	if err != nil {
		return nil, false, fmt.Errorf("start pty: %w", err)
	}

	ownerCopy := make([]byte, len(caller.pub))
	copy(ownerCopy, caller.pub)

	shareScope := proto.PTYShareScopePubKey
	if caller.grantID != "" || caller.isGuest {
		shareScope = proto.PTYShareScopeGrant
	} else if caller.userID != "" {
		shareScope = proto.PTYShareScopeAccount
	}

	now := time.Now()
	sess := &managedPTYSession{
		id:           sessionID,
		ownerUserID:  caller.userID,
		shareScope:   shareScope,
		ownerPub:     ed25519.PublicKey(ownerCopy),
		grantID:      caller.grantID,
		shareID:      caller.shareID,
		cwd:          cleanSpec.Cwd,
		command:      cleanSpec.Command,
		args:         append([]string(nil), cleanSpec.Args...),
		labels:       cleanLabels,
		createdAt:    now,
		manager:      m,
		pty:          ptyH,
		ringCap:      ringCap,
		ring:         make([]byte, ringCap),
		attachments:  make(map[uint64]*ptyAttachment),
		writeMode:    writeMode,
		cols:         cols,
		rows:         rows,
		readLoopDone: make(chan struct{}),
	}

	m.mu.Lock()
	if raceExisting, ok := m.sessions[sessionID]; ok {
		releaseReservationLocked()
		m.mu.Unlock()
		ptyH.Terminate()
		_ = ptyH.Close()
		_ = ptyH.Wait()
		if err := raceExisting.authorizeCaller(caller); err != nil {
			return nil, false, err
		}
		if attachMode == proto.PTYAttachCreate {
			return nil, false, fmt.Errorf("pty session %q already exists", sessionID)
		}
		return raceExisting, true, nil
	}
	releaseReservationLocked()
	if opts.startDetachedTTL {
		ttl := m.detachedTTL
		if ttl <= 0 {
			ttl = defaultPTYDetachedTTL
		}
		sess.mu.Lock()
		sess.detachedAt = now
		sess.armDetachTimerLocked(0, ttl)
		sess.mu.Unlock()
	}
	m.sessions[sessionID] = sess
	m.mu.Unlock()

	go sess.readPTYLoop()
	return sess, false, nil
}

func (m *ptySessionManager) lookup(sessionID string) *managedPTYSession {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.sessions[sessionID]
}

func (m *ptySessionManager) listSessions(caller ptyCallerIdentity) []proto.ManagedPTYSessionInfo {
	m.mu.Lock()
	snapshot := make([]*managedPTYSession, 0, len(m.sessions))
	for _, sess := range m.sessions {
		snapshot = append(snapshot, sess)
	}
	m.mu.Unlock()

	out := make([]proto.ManagedPTYSessionInfo, 0, len(snapshot))
	for _, sess := range snapshot {
		if err := sess.authorizeCaller(caller); err != nil {
			continue
		}
		info, ok := sess.snapshotInfo()
		if ok {
			out = append(out, info)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAt != out[j].CreatedAt {
			return out[i].CreatedAt < out[j].CreatedAt
		}
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

func (m *ptySessionManager) handleCtrlRequest(caller ptyCallerIdentity, req proto.PTYCtrlRequest) proto.PTYCtrlResponse {
	resp, _ := m.handleCtrlRequestWithSession(caller, req)
	return resp
}

func (m *ptySessionManager) handleCtrlRequestWithSession(caller ptyCallerIdentity, req proto.PTYCtrlRequest) (proto.PTYCtrlResponse, *managedPTYSession) {
	if caller.grantExpiresAt > 0 && time.Now().Unix() >= caller.grantExpiresAt {
		return proto.PTYCtrlResponse{OK: false, Error: "grantTicket expired"}, nil
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	switch action {
	case proto.PTYCtrlListSessions:
		return proto.PTYCtrlResponse{
			OK:       true,
			Sessions: m.listSessions(caller),
		}, nil

	case proto.PTYCtrlInspectSession:
		sid := sanitizePTYSessionID(req.SessionID)
		if sid == "" {
			return proto.PTYCtrlResponse{OK: false, Error: "invalid or missing sessionId"}, nil
		}
		sess := m.lookup(sid)
		if sess == nil || sess.authorizeCaller(caller) != nil {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		info, ok := sess.snapshotInfo()
		if !ok {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		return proto.PTYCtrlResponse{OK: true, Session: &info}, sess

	case proto.PTYCtrlCreateSession:
		sid := strings.TrimSpace(req.SessionID)
		if sid == "" {
			sid = generatePTYSessionID()
		} else {
			sid = sanitizePTYSessionID(sid)
			if sid == "" {
				return proto.PTYCtrlResponse{OK: false, Error: "invalid sessionId"}, nil
			}
		}
		sess, _, err := m.getOrCreateWithOptions(sid, caller, ptyCreateOptions{
			cols: req.Cols,
			rows: req.Rows,
			spec: ptyLaunchSpec{
				Cwd:     req.Cwd,
				Command: req.Command,
				Args:    req.Args,
				Env:     req.Env,
				Term:    req.Term,
			},
			attachMode:        proto.PTYAttachCreate,
			writeMode:         req.WriteMode,
			labels:            req.Labels,
			ringCapacityBytes: req.RingCapacityBytes,
			startDetachedTTL:  true,
		})
		if err != nil {
			return proto.PTYCtrlResponse{OK: false, Error: err.Error()}, nil
		}
		info, _ := sess.snapshotInfo()
		return proto.PTYCtrlResponse{OK: true, Session: &info}, sess

	case proto.PTYCtrlTerminateSession:
		sid := sanitizePTYSessionID(req.SessionID)
		if sid == "" {
			return proto.PTYCtrlResponse{OK: false, Error: "invalid or missing sessionId"}, nil
		}
		sess := m.lookup(sid)
		if sess == nil || sess.authorizeCaller(caller) != nil {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		if !sess.canCallerTerminateViaCtrl(caller) {
			return proto.PTYCtrlResponse{OK: false, Error: "control denied: only owner or active controller can terminate session"}, nil
		}
		m.closeSessionClean(sid, sess)
		return proto.PTYCtrlResponse{OK: true}, nil

	default:
		return proto.PTYCtrlResponse{OK: false, Error: fmt.Sprintf("unsupported pty ctrl action %q", req.Action)}, nil
	}
}

func (m *ptySessionManager) remove(sessionID string, target *managedPTYSession) {
	m.mu.Lock()
	if cur, ok := m.sessions[sessionID]; ok && (target == nil || cur == target) {
		delete(m.sessions, sessionID)
	}
	m.mu.Unlock()
}

func (m *ptySessionManager) TerminateSession(sessionID string) {
	m.mu.Lock()
	sess := m.sessions[sessionID]
	delete(m.sessions, sessionID)
	m.mu.Unlock()
	if sess != nil {
		sess.terminate()
	}
}

func (m *ptySessionManager) terminateIfMatch(sessionID string, target *managedPTYSession) {
	if target == nil {
		return
	}
	m.mu.Lock()
	if cur, ok := m.sessions[sessionID]; ok && cur == target {
		delete(m.sessions, sessionID)
	}
	m.mu.Unlock()
	target.terminate()
}

func (m *ptySessionManager) closeSessionClean(sessionID string, target *managedPTYSession) {
	m.mu.Lock()
	sess := m.sessions[sessionID]
	if sess != nil && (target == nil || sess == target) {
		delete(m.sessions, sessionID)
	} else {
		sess = nil
	}
	m.mu.Unlock()
	if sess != nil {
		sess.terminateWithRevoke(false)
	}
}

func (m *ptySessionManager) RevokeByGrantOrShare(grantID, shareID string) int {
	var victims []*managedPTYSession
	m.mu.Lock()
	for id, sess := range m.sessions {
		if (grantID != "" && sess.grantID == grantID) || (shareID != "" && sess.shareID == shareID) {
			victims = append(victims, sess)
			delete(m.sessions, id)
		}
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
	return len(victims)
}

func (m *ptySessionManager) CloseAll() {
	m.mu.Lock()
	victims := make([]*managedPTYSession, 0, len(m.sessions))
	for id, sess := range m.sessions {
		victims = append(victims, sess)
		delete(m.sessions, id)
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
}

func (s *managedPTYSession) expandRing(requestedCap int) error {
	if s.manager == nil {
		return errors.New("session has no manager")
	}
	target := requestedCap
	if target > maxPTYRingCapacity {
		target = maxPTYRingCapacity
	}
	s.manager.mu.Lock()
	defer s.manager.mu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.manager.sessions[s.id] != s {
		return errors.New("pty session closed")
	}
	curCap := len(s.ring)
	if target <= curCap {
		return nil
	}
	delta := int64(target - curCap)
	if s.grantID != "" {
		grantBudget := s.manager.maxGrantRingBytes
		if grantBudget <= 0 {
			grantBudget = maxGrantPTYRingBytes
		}
		grantUsed := s.manager.pendingRingGrant[s.grantID] + int64(curCap)
		for _, other := range s.manager.sessions {
			if other == s || other.grantID != s.grantID {
				continue
			}
			if other.ringCap > 0 {
				grantUsed += int64(other.ringCap)
			} else {
				other.mu.Lock()
				grantUsed += int64(len(other.ring))
				other.mu.Unlock()
			}
		}
		if grantUsed+delta > grantBudget {
			return fmt.Errorf("grant PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", grantUsed, delta, grantBudget)
		}
	}
	budget := s.manager.maxTotalRingBytes
	if budget <= 0 {
		budget = maxTotalPTYRingBytes
	}
	used := s.manager.pendingRingBytes
	for _, other := range s.manager.sessions {
		if other == s {
			used += int64(curCap)
		} else if other.ringCap > 0 {
			used += int64(other.ringCap)
		} else {
			other.mu.Lock()
			used += int64(len(other.ring))
			other.mu.Unlock()
		}
	}
	if used+delta > budget {
		return fmt.Errorf("PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", used, delta, budget)
	}
	next := make([]byte, target)
	if s.ringLen > 0 && curCap > 0 {
		first := min(s.ringLen, curCap-s.ringStart)
		copy(next[:first], s.ring[s.ringStart:s.ringStart+first])
		if first < s.ringLen {
			copy(next[first:s.ringLen], s.ring[0:s.ringLen-first])
		}
	}
	s.ring = next
	s.ringStart = 0
	s.ringCap = target
	s.notifyReaderSpaceLocked()
	return nil
}

func (s *managedPTYSession) effectiveWriteModeLocked() string {
	if s.writeMode == proto.PTYWriteModeShared {
		return proto.PTYWriteModeShared
	}
	return proto.PTYWriteModeExclusive
}

func (s *managedPTYSession) controllerSummaryLocked() (id uint64, nodeID, deviceName string) {
	if s.controllerID == 0 {
		return 0, "", ""
	}
	if ctrl := s.attachments[s.controllerID]; ctrl != nil {
		return ctrl.gen, ctrl.nodeID, ctrl.deviceName
	}
	return 0, "", ""
}

func (s *managedPTYSession) attachmentInfosLocked() []proto.PTYAttachmentInfo {
	if len(s.attachments) == 0 {
		return nil
	}
	out := make([]proto.PTYAttachmentInfo, 0, len(s.attachments))
	for _, att := range s.attachments {
		var lastActive int64
		if !att.lastActiveAt.IsZero() {
			lastActive = att.lastActiveAt.UnixMilli()
		}
		out = append(out, proto.PTYAttachmentInfo{
			ID:               att.gen,
			NodeID:           att.nodeID,
			ClientInstanceID: att.clientInstanceID,
			DeviceName:       att.deviceName,
			Role:             att.role,
			Cols:             att.cols,
			Rows:             att.rows,
			LastActiveAt:     lastActive,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

func (s *managedPTYSession) enqueuePresenceUpdateLocked() {
	if len(s.attachments) == 0 {
		return
	}
	ctrlID, ctrlNodeID, ctrlDevice := s.controllerSummaryLocked()
	infos := s.attachmentInfosLocked()
	wm := s.effectiveWriteModeLocked()
	for _, att := range s.attachments {
		raw, err := json.Marshal(proto.PTYControlPayload{
			Action:               proto.PTYControlPresenceUpdate,
			WriteMode:            wm,
			ControllerID:         ctrlID,
			ControllerNodeID:     ctrlNodeID,
			ControllerDeviceName: ctrlDevice,
			YourAttachmentID:     att.gen,
			YourRole:             att.role,
			Cols:                 s.cols,
			Rows:                 s.rows,
			Attachments:          infos,
		})
		if err == nil {
			att.enqueueControlLocked(raw)
		}
	}
}

func (s *managedPTYSession) enqueueControlDeniedLocked(att *ptyAttachment, reason string) {
	if att == nil {
		return
	}
	ctrlID, ctrlNodeID, ctrlDevice := s.controllerSummaryLocked()
	raw, err := json.Marshal(proto.PTYControlPayload{
		Action:               proto.PTYControlDenied,
		WriteMode:            s.effectiveWriteModeLocked(),
		ControllerID:         ctrlID,
		ControllerNodeID:     ctrlNodeID,
		ControllerDeviceName: ctrlDevice,
		Reason:               reason,
		YourAttachmentID:     att.gen,
		YourRole:             att.role,
	})
	if err == nil {
		att.enqueueControlLocked(raw)
	}
}

func (s *managedPTYSession) snapshotInfo() (proto.ManagedPTYSessionInfo, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return proto.ManagedPTYSessionInfo{}, false
	}
	ctrlID, _, ctrlDevice := s.controllerSummaryLocked()
	infos := s.attachmentInfosLocked()
	var createdAt, detachedAt int64
	if !s.createdAt.IsZero() {
		createdAt = s.createdAt.UnixMilli()
	}
	if !s.detachedAt.IsZero() && len(s.attachments) == 0 {
		detachedAt = s.detachedAt.UnixMilli()
	}
	return proto.ManagedPTYSessionInfo{
		SessionID:            s.id,
		OwnerUserID:          s.ownerUserID,
		ShareScope:           s.shareScope,
		GrantID:              s.grantID,
		Cwd:                  s.cwd,
		Command:              s.command,
		Args:                 append([]string(nil), s.args...),
		Labels:               cloneStringMap(s.labels),
		Cols:                 s.cols,
		Rows:                 s.rows,
		RingCapacityBytes:    len(s.ring),
		BaseOffset:           s.baseOffsetLocked(),
		CurrentOffset:        s.totalBytes,
		WriteMode:            s.effectiveWriteModeLocked(),
		ControllerID:         ctrlID,
		ControllerDeviceName: ctrlDevice,
		AttachmentCount:      len(infos),
		Attachments:          infos,
		Exited:               s.exited,
		ExitCode:             s.exitCode,
		CreatedAt:            createdAt,
		DetachedAt:           detachedAt,
	}, true
}

func (s *managedPTYSession) broadcastLocked() {
	for _, att := range s.attachments {
		att.signalWake()
	}
}

func (s *managedPTYSession) notifyReaderSpaceLocked() {
	if s.spaceCh != nil {
		close(s.spaceCh)
		s.spaceCh = nil
	}
}

func (s *managedPTYSession) appendRingLocked(data []byte) {
	capLen := len(s.ring)
	if capLen == 0 || len(data) == 0 {
		return
	}
	s.totalBytes += uint64(len(data))
	if len(data) >= capLen {
		copy(s.ring, data[len(data)-capLen:])
		s.ringStart = 0
		s.ringLen = capLen
		return
	}
	if s.ringLen+len(data) > capLen {
		drop := s.ringLen + len(data) - capLen
		s.ringStart = (s.ringStart + drop) % capLen
		s.ringLen -= drop
	}
	writePos := (s.ringStart + s.ringLen) % capLen
	first := min(len(data), capLen-writePos)
	copy(s.ring[writePos:], data[:first])
	if first < len(data) {
		copy(s.ring[0:], data[first:])
	}
	s.ringLen += len(data)
}

func (s *managedPTYSession) baseOffsetLocked() uint64 {
	return s.totalBytes - uint64(s.ringLen)
}

// alignPTYReplayPrefix advances past a truncated leading UTF-8 rune or split
// CSI/OSC/DCS/line fragment after a genuine detached or lagging-observer ring-buffer
// overflow so replay begins on a clean character/escape boundary.
func alignPTYReplayPrefix(prefix []byte, totalAvail int) int {
	if len(prefix) == 0 || totalAvail <= 0 {
		return 0
	}
	// Already starts on a fresh ESC introducer (except ST `ESC \`, which ends a prior string).
	if prefix[0] == 0x1b {
		if len(prefix) >= 2 && prefix[1] == '\\' {
			if 2 <= totalAvail {
				return 2
			}
			return totalAvail
		}
		return 0
	}
	for i := 0; i < len(prefix); i++ {
		switch prefix[i] {
		case 0x07:
			// BEL terminates a truncated OSC sequence.
			if i+1 <= totalAvail {
				return i + 1
			}
		case 0x1b:
			if i+1 < len(prefix) && prefix[i+1] == '\\' {
				// ST (`ESC \`) terminates a truncated OSC/DCS/APC string.
				if i+2 <= totalAvail {
					return i + 2
				}
				return totalAvail
			}
			return i
		case '\n':
			if i+1 < totalAvail {
				return i + 1
			}
		}
	}
	// No escape or line boundary in the prefix window: advance past leading UTF-8 continuation bytes.
	skip := 0
	for skip < len(prefix) && skip < 4 && (prefix[skip]&0xC0) == 0x80 {
		skip++
	}
	return skip
}

func (s *managedPTYSession) alignReplayOffsetLocked(rawBase uint64) uint64 {
	if s.ringLen <= 0 || len(s.ring) == 0 {
		return s.totalBytes
	}
	var prefixBuf [512]byte
	winLen := min(s.ringLen, len(prefixBuf))
	capLen := len(s.ring)
	first := min(winLen, capLen-s.ringStart)
	copy(prefixBuf[:first], s.ring[s.ringStart:s.ringStart+first])
	if first < winLen {
		copy(prefixBuf[first:winLen], s.ring[0:winLen-first])
	}
	skip := alignPTYReplayPrefix(prefixBuf[:winLen], s.ringLen)
	if skip <= 0 {
		return rawBase
	}
	aligned := rawBase + uint64(skip)
	if aligned > s.totalBytes {
		return s.totalBytes
	}
	return aligned
}

// copyFromOffsetIntoLocked copies up to maxLen buffered bytes (or all available when maxLen <= 0)
// from max(offset, baseOffset) through totalBytes into dst (reusing dst's backing capacity up to
// 64KB to avoid per-keystroke echo heap allocs).
func (s *managedPTYSession) copyFromOffsetIntoLocked(offset uint64, maxLen int, dst []byte) ([]byte, []byte, uint64) {
	base := s.baseOffsetLocked()
	if offset < base {
		offset = base
	}
	if offset >= s.totalBytes {
		return nil, dst, s.totalBytes
	}
	avail := int(s.totalBytes - offset)
	if avail <= 0 {
		return nil, dst, s.totalBytes
	}
	if maxLen > 0 && avail > maxLen {
		avail = maxLen
	}
	var out []byte
	if avail <= cap(dst) {
		out = dst[:avail]
	} else if avail <= maxPTYFrameScratchCap {
		dst = make([]byte, avail)
		out = dst
	} else {
		out = make([]byte, avail)
	}
	capLen := len(s.ring)
	rel := int(offset - base)
	readPos := (s.ringStart + rel) % capLen
	first := min(avail, capLen-readPos)
	copy(out[:first], s.ring[readPos:readPos+first])
	if first < avail {
		copy(out[first:], s.ring[0:avail-first])
	}
	return out, dst, offset + uint64(avail)
}

// copyFromOffsetLocked copies all buffered bytes from max(offset, baseOffset) through totalBytes.
func (s *managedPTYSession) copyFromOffsetLocked(offset uint64) ([]byte, uint64) {
	out, _, next := s.copyFromOffsetIntoLocked(offset, 0, nil)
	return out, next
}

func (s *managedPTYSession) readPTYLoop() {
	defer close(s.readLoopDone)
	buf := make([]byte, 16*1024)
readLoop:
	for {
		n, err := s.pty.Read(buf)
		if n > 0 {
			remaining := buf[:n]
			for len(remaining) > 0 {
				s.mu.Lock()
				if s.closed {
					s.mu.Unlock()
					break readLoop
				}
				var ctrl *ptyAttachment
				if s.controllerID != 0 {
					ctrl = s.attachments[s.controllerID]
				}
				if ctrl != nil && len(s.ring) > 0 {
					var unread uint64
					if s.totalBytes > ctrl.cursor {
						unread = s.totalBytes - ctrl.cursor
					}
					if unread >= uint64(len(s.ring)) {
						// Apply POSIX PTY backpressure strictly for the active controller so live
						// controller output bytes and escape sequences are never silently overwritten,
						// while lagging/stalled observer legs never stall readPTYLoop or the child PTY.
						if s.spaceCh == nil {
							s.spaceCh = make(chan struct{})
						}
						waitCh := s.spaceCh
						s.mu.Unlock()
						<-waitCh
						continue
					}
					space := len(s.ring) - int(unread)
					chunk := remaining
					if len(chunk) > space {
						chunk = remaining[:space]
					}
					s.appendRingLocked(chunk)
					s.broadcastLocked()
					s.mu.Unlock()
					remaining = remaining[len(chunk):]
					continue
				}
				// Detached or observer-only: overwrite ring buffer freely so a detached shell or
				// stalled observer never stalls readPTYLoop.
				s.appendRingLocked(remaining)
				s.broadcastLocked()
				s.mu.Unlock()
				remaining = nil
			}
		}
		if err != nil {
			break
		}
	}

	code := s.pty.Wait()
	_ = s.pty.Close()

	ttl := defaultPTYExitedTTL
	if s.manager != nil {
		ttl = s.manager.getExitedTTL()
	}

	s.mu.Lock()
	s.exited = true
	s.exitCode = code
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if !s.closed {
		s.exitedTimer = time.AfterFunc(ttl, func() {
			if s.manager != nil {
				s.manager.remove(s.id, s)
			}
			s.terminate()
		})
	}
	s.broadcastLocked()
	s.mu.Unlock()
}

func (s *managedPTYSession) terminate() {
	s.terminateWithRevoke(true)
}

func (s *managedPTYSession) terminateWithRevoke(revoked bool) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if s.exitedTimer != nil {
		s.exitedTimer.Stop()
		s.exitedTimer = nil
	}
	victims := make([]*ptyAttachment, 0, len(s.attachments))
	for id, att := range s.attachments {
		if att != nil {
			att.streamCancelled = true
		}
		victims = append(victims, att)
		delete(s.attachments, id)
	}
	s.controllerID = 0
	exited := s.exited
	s.broadcastLocked()
	s.notifyReaderSpaceLocked()
	s.mu.Unlock()

	for _, att := range victims {
		if att == nil {
			continue
		}
		if att.cancel != nil {
			att.cancel()
		}
		if att.stream != nil {
			if bs, ok := att.stream.(*BufferedStream); ok {
				if !revoked || exited {
					bs.CancelRead(0)
					_ = bs.SetWriteDeadline(time.Unix(1, 0))
				} else {
					bs.CancelRead(quicErrRevoked)
					bs.CancelWrite(quicErrRevoked)
				}
			}
			_ = att.stream.Close()
		}
	}
	s.pty.Terminate()
	_ = s.pty.Close()
	_ = s.pty.Wait()
}

// closePTYAttachmentStreamClean unblocks both halves of a real QUIC *BufferedStream without
// resetting the send side via CancelWrite (preserving clean FIN after PTYFrameExit).
func closePTYAttachmentStreamClean(stream io.ReadWriteCloser, outDone <-chan struct{}, alreadyCancelled bool) {
	if stream == nil {
		return
	}
	if !alreadyCancelled {
		if bs, ok := stream.(*BufferedStream); ok {
			bs.CancelRead(0)
			if outDone == nil {
				_ = bs.SetWriteDeadline(time.Unix(1, 0))
			} else {
				select {
				case <-outDone:
				default:
					_ = bs.SetWriteDeadline(time.Unix(1, 0))
				}
			}
		}
	}
	_ = stream.Close()
}

func (s *managedPTYSession) armDetachTimerLocked(detachedGen uint64, ttl time.Duration) {
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if ttl <= 0 {
		ttl = defaultPTYDetachedTTL
	}
	s.detachTimer = time.AfterFunc(ttl, func() {
		mgr := s.manager
		if mgr == nil {
			return
		}
		mgr.mu.Lock()
		s.mu.Lock()
		stillDetached := mgr.sessions[s.id] == s &&
			len(s.attachments) == 0 &&
			s.attachSeq == detachedGen &&
			!s.closed
		if stillDetached {
			delete(mgr.sessions, s.id)
		}
		s.mu.Unlock()
		mgr.mu.Unlock()
		if stillDetached {
			s.terminate()
		}
	})
}

func (s *managedPTYSession) attach(
	ctx context.Context,
	bs io.ReadWriteCloser,
	req proto.StreamOpenRequest,
	linkType proto.LinkType,
	resumed bool,
) {
	s.attachWithCaller(ctx, bs, ptyCallerIdentity{
		clientInstanceID: strings.TrimSpace(req.ClientInstanceID),
		deviceName:       strings.TrimSpace(req.DeviceName),
	}, req, linkType, resumed)
}

func (s *managedPTYSession) attachWithCaller(
	ctx context.Context,
	bs io.ReadWriteCloser,
	caller ptyCallerIdentity,
	req proto.StreamOpenRequest,
	linkType proto.LinkType,
	resumed bool,
) {
	attachMode, modeErr := normalizePTYAttachMode(req.AttachMode)
	if modeErr != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    modeErr.Error(),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	attachCtx, cancelAttach := context.WithCancel(ctx)
	defer cancelAttach()

	nodeID := strings.TrimSpace(caller.nodeID)
	clientInstID := firstNonEmptyString(req.ClientInstanceID, caller.clientInstanceID)
	deviceName := firstNonEmptyString(req.DeviceName, caller.deviceName, nodeID)
	var pubCopy ed25519.PublicKey
	if len(caller.pub) > 0 {
		pubCopy = make(ed25519.PublicKey, len(caller.pub))
		copy(pubCopy, caller.pub)
	}

	now := time.Now()
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "pty session has been closed",
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	if s.attachments == nil {
		s.attachments = make(map[uint64]*ptyAttachment)
	}
	if s.writeMode == "" {
		s.writeMode = proto.PTYWriteModeExclusive
	}

	// Replace an existing leg only on hot-migration / reconnect:
	//  1. Matching (nodeID, clientInstanceID) when both are non-empty.
	//  2. Matching (pub, clientInstanceID) when clientInstanceID is set and nodeID is empty
	//     (e.g. GrantTicket peer absent from local directory cache).
	//  3. Legacy single-client reconnects without clientInstanceID where the exact same peer
	//     pubkey reattaches with ResumeOffset > 0 in default attach mode.
	var prevLeg *ptyAttachment
	if clientInstID != "" {
		for id, existing := range s.attachments {
			if existing.clientInstanceID != clientInstID {
				continue
			}
			samePeer := false
			bothHaveNode := nodeID != "" && existing.nodeID != ""
			bothHavePub := len(pubCopy) > 0 && len(existing.pub) > 0
			if bothHaveNode && bothHavePub {
				samePeer = existing.nodeID == nodeID && subtle.ConstantTimeCompare(existing.pub, pubCopy) == 1
			} else if bothHaveNode {
				samePeer = existing.nodeID == nodeID
			} else if bothHavePub {
				samePeer = subtle.ConstantTimeCompare(existing.pub, pubCopy) == 1
			}
			if samePeer {
				prevLeg = existing
				existing.streamCancelled = true
				delete(s.attachments, id)
				break
			}
		}
	} else if req.ResumeOffset > 0 && attachMode == proto.PTYAttachAttach && len(pubCopy) > 0 {
		var fallbackID uint64
		var fallback *ptyAttachment
		for id, existing := range s.attachments {
			if existing.clientInstanceID != "" || len(existing.pub) == 0 ||
				subtle.ConstantTimeCompare(existing.pub, pubCopy) != 1 {
				continue
			}
			if existing.gen == s.controllerID {
				prevLeg = existing
				existing.streamCancelled = true
				delete(s.attachments, id)
				break
			}
			if fallback == nil {
				fallbackID = id
				fallback = existing
			}
		}
		if prevLeg == nil && fallback != nil {
			prevLeg = fallback
			fallback.streamCancelled = true
			delete(s.attachments, fallbackID)
		}
	}

	s.attachSeq++
	gen := s.attachSeq

	role := proto.PTYRoleObserver
	demotedPrev := false
	switch attachMode {
	case proto.PTYAttachObserve:
		role = proto.PTYRoleObserver
		if prevLeg != nil && s.controllerID == prevLeg.gen {
			s.controllerID = 0
		}
	case proto.PTYAttachTakeover:
		role = proto.PTYRoleController
		if s.controllerID != 0 {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
				demotedPrev = true
			}
		}
		s.controllerID = gen
	default:
		if prevLeg != nil {
			if s.controllerID == prevLeg.gen {
				role = proto.PTYRoleController
				s.controllerID = gen
			} else {
				// Preserve observer role when replacing an observer's own leg so a
				// migrating/reconnecting observer is never auto-promoted if controllerID == 0.
				role = proto.PTYRoleObserver
			}
		} else if s.controllerID == 0 {
			role = proto.PTYRoleController
			s.controllerID = gen
		} else {
			role = proto.PTYRoleObserver
		}
	}

	rawBase := s.baseOffsetLocked()
	currentOffset := s.totalBytes
	alreadyExited := s.exited
	cursor := req.ResumeOffset
	respBaseOffset := rawBase
	if !resumed {
		cursor = 0
		if cursor < rawBase {
			cursor = s.alignReplayOffsetLocked(rawBase)
			respBaseOffset = cursor
		}
	} else if cursor < rawBase {
		// Genuine detached overflow: align the replay cursor forward to a clean UTF-8 / VT
		// boundary and advertise that exact offset in BaseOffset so client offsets stay exact.
		cursor = s.alignReplayOffsetLocked(rawBase)
		respBaseOffset = cursor
	} else if cursor > currentOffset {
		cursor = currentOffset
	}

	myAttach := &ptyAttachment{
		gen:              gen,
		pub:              pubCopy,
		nodeID:           nodeID,
		clientInstanceID: clientInstID,
		deviceName:       deviceName,
		role:             role,
		cols:             req.Cols,
		rows:             req.Rows,
		lastActiveAt:     now,
		cancel:           cancelAttach,
		stream:           bs,
		cursor:           cursor,
		wakeCh:           make(chan struct{}, 1),
	}
	s.attachments[gen] = myAttach
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	s.detachedAt = time.Time{}

	_, _, ctrlDevice := s.controllerSummaryLocked()
	writeMode := s.effectiveWriteModeLocked()
	ringCap := len(s.ring)
	if role == proto.PTYRoleController && req.Cols > 0 && req.Rows > 0 {
		s.cols = req.Cols
		s.rows = req.Rows
	}
	if len(s.attachments) > 1 || demotedPrev {
		s.enqueuePresenceUpdateLocked()
	}
	s.broadcastLocked()
	s.notifyReaderSpaceLocked()
	s.mu.Unlock()

	// Kick only the replaced hot-migration leg so concurrent devices stay attached.
	if prevLeg != nil {
		if prevLeg.cancel != nil {
			prevLeg.cancel()
		}
		closePTYAttachmentStreamClean(prevLeg.stream, nil, false)
	}

	if !resumed && role == proto.PTYRoleController && req.Cols > 0 && req.Rows > 0 {
		_ = s.pty.Resize(req.Cols, req.Rows)
	}

	resp := proto.StreamOpenResponse{
		OK:                   true,
		LinkType:             linkType,
		Resumed:              resumed,
		BaseOffset:           respBaseOffset,
		CurrentOffset:        currentOffset,
		AttachmentID:         gen,
		Role:                 role,
		WriteMode:            writeMode,
		ControllerDeviceName: ctrlDevice,
		RingCapacityBytes:    ringCap,
	}
	if err := WriteJSONLine(bs, resp); err != nil {
		s.detach(myAttach)
		_ = bs.Close()
		return
	}

	// On reattach/migration/takeover by the controller, force a SIGWINCH repaint to the PTY
	// foreground process group even when (cols, rows) did not change (kernels ignore no-op TIOCSWINSZ).
	// Observers NEVER resize or refresh the underlying PTY.
	if resumed && !alreadyExited && role == proto.PTYRoleController {
		_ = s.pty.RefreshSize(req.Cols, req.Rows)
	}

	fw := NewPTYFrameWriter(bs)

	// Inbound client frames -> PTY master / control arbitration.
	// All outbound writes are delegated to runAttachmentPump so a stalled outbound stream
	// never blocks inbound detach, close, or control arbitration frames.
	inDone := make(chan struct{})
	go func() {
		defer close(inDone)
		defer cancelAttach()
		scratch := make([]byte, 0, 4096)
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, scratch, err = ReadPTYFrameInto(bs, scratch)
			if err != nil {
				return
			}
			switch ft {
			case proto.PTYFrameData:
				if len(payload) == 0 {
					continue
				}
				s.mu.Lock()
				if s.attachments[myAttach.gen] != myAttach {
					s.mu.Unlock()
					return
				}
				allowed := myAttach.role == proto.PTYRoleController || s.effectiveWriteModeLocked() == proto.PTYWriteModeShared
				if allowed {
					myAttach.lastActiveAt = time.Now()
					s.mu.Unlock()
					_, _ = s.pty.Write(payload)
				} else {
					reason := "session write control is held by another attachment"
					if s.controllerID == 0 {
						reason = "attachment is in observer mode; send claim_control to write"
					}
					s.enqueueControlDeniedLocked(myAttach, reason)
					s.mu.Unlock()
				}

			case proto.PTYFrameResize:
				var rz proto.PTYResizePayload
				if json.Unmarshal(payload, &rz) == nil && rz.Cols > 0 && rz.Rows > 0 {
					s.mu.Lock()
					if s.attachments[myAttach.gen] != myAttach {
						s.mu.Unlock()
						return
					}
					myAttach.cols = rz.Cols
					myAttach.rows = rz.Rows
					canResize := myAttach.role == proto.PTYRoleController || s.effectiveWriteModeLocked() == proto.PTYWriteModeShared
					if canResize {
						s.cols = rz.Cols
						s.rows = rz.Rows
					}
					s.mu.Unlock()
					if canResize {
						if rz.Force {
							_ = s.pty.RefreshSize(rz.Cols, rz.Rows)
						} else {
							_ = s.pty.Resize(rz.Cols, rz.Rows)
						}
					}
				}

			case proto.PTYFrameControl:
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil {
					s.handleControlFrame(myAttach, ctrl)
				}

			case proto.PTYFramePing:
				s.mu.Lock()
				if s.attachments[myAttach.gen] == myAttach {
					myAttach.pendingPong = true
					myAttach.signalWake()
				}
				s.mu.Unlock()

			case proto.PTYFrameDetach:
				// Explicitly detach ONLY this attachment without terminating the PTY process.
				return

			case proto.PTYFrameClose:
				s.mu.Lock()
				if s.attachments[myAttach.gen] != myAttach {
					s.mu.Unlock()
					return
				}
				canClose := myAttach.role == proto.PTYRoleController
				if !canClose {
					reason := "only the active controller can close this session; claim control first or detach"
					s.enqueueControlDeniedLocked(myAttach, reason)
					s.mu.Unlock()
					continue
				}
				s.mu.Unlock()
				if s.manager != nil {
					s.manager.closeSessionClean(s.id, s)
				} else {
					s.terminateWithRevoke(false)
				}
				return
			}
		}
	}()

	// Dedicated per-attachment bounded outbound pump goroutine driven from the shared ring buffer.
	// Defer order is intentional (LIFO): close(outDone) executes before cancelAttach() so teardown
	// observes outDone already closed on normal PTYFrameExit and sends a clean FIN without setting
	// an expired write deadline.
	outDone := make(chan struct{})
	go func() {
		defer cancelAttach()
		defer close(outDone)
		s.runAttachmentPump(attachCtx, myAttach, fw, cursor)
	}()

	<-attachCtx.Done()
	s.detach(myAttach)
	s.mu.Lock()
	alreadyCancelled := myAttach.streamCancelled
	myAttach.streamCancelled = true
	s.mu.Unlock()
	closePTYAttachmentStreamClean(bs, outDone, alreadyCancelled)
	<-outDone
	<-inDone
}

func (s *managedPTYSession) handleControlFrame(att *ptyAttachment, ctrl proto.PTYControlPayload) {
	action := strings.ToLower(strings.TrimSpace(ctrl.Action))
	switch action {
	case proto.PTYControlClaimControl:
		var doResize, doRefresh bool
		var targetCols, targetRows uint16

		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if ctrl.Cols > 0 && ctrl.Rows > 0 {
			att.cols = ctrl.Cols
			att.rows = ctrl.Rows
		}
		if s.controllerID != att.gen {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
			}
			att.role = proto.PTYRoleController
			s.controllerID = att.gen
		}
		att.lastActiveAt = time.Now()
		if !s.exited && att.cols > 0 && att.rows > 0 {
			targetCols = att.cols
			targetRows = att.rows
			if s.cols != targetCols || s.rows != targetRows {
				s.cols = targetCols
				s.rows = targetRows
				doResize = true
			} else {
				doRefresh = true
			}
		}
		s.notifyReaderSpaceLocked()
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()

		if doResize {
			_ = s.pty.Resize(targetCols, targetRows)
		} else if doRefresh {
			_ = s.pty.RefreshSize(targetCols, targetRows)
		}

	case proto.PTYControlReleaseControl:
		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if s.controllerID == att.gen {
			att.role = proto.PTYRoleObserver
			s.controllerID = 0
			s.notifyReaderSpaceLocked()
			s.enqueuePresenceUpdateLocked()
		}
		s.mu.Unlock()

	case proto.PTYControlSetWriteMode:
		nextMode, err := normalizePTYWriteMode(ctrl.WriteMode)
		if err != nil {
			return
		}
		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if att.role != proto.PTYRoleController {
			s.enqueueControlDeniedLocked(att, "only the active controller can change writeMode")
			s.mu.Unlock()
			return
		}
		s.writeMode = nextMode
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
	}
}

func (s *managedPTYSession) runAttachmentPump(
	attachCtx context.Context,
	myAttach *ptyAttachment,
	fw *PTYFrameWriter,
	cursor uint64,
) {
	outScratch := make([]byte, 0, 16*1024)
	recoveryBytes := []byte(PTYOverflowRecoverySequence)
	for {
		s.mu.Lock()
		if s.attachments[myAttach.gen] != myAttach {
			s.mu.Unlock()
			return
		}
		if myAttach.pendingPong {
			myAttach.pendingPong = false
			s.mu.Unlock()
			if err := fw.WritePong(); err != nil {
				return
			}
			continue
		}
		if len(myAttach.pendingCtrl) > 0 {
			ctrlRaw := myAttach.pendingCtrl[0]
			copy(myAttach.pendingCtrl, myAttach.pendingCtrl[1:])
			myAttach.pendingCtrl[len(myAttach.pendingCtrl)-1] = nil
			myAttach.pendingCtrl = myAttach.pendingCtrl[:len(myAttach.pendingCtrl)-1]
			s.mu.Unlock()
			if err := fw.WriteFrame(proto.PTYFrameControl, ctrlRaw); err != nil {
				return
			}
			continue
		}

		rawBase := s.baseOffsetLocked()
		if cursor < rawBase {
			// Lagging observer fell behind ring base: align forward to a clean UTF-8/VT boundary,
			// announce the exact new BaseOffset via PTYFrameControl(overflow_reset), emit
			// PTYOverflowRecoverySequence, and resume streaming from aligned offset.
			aligned := s.alignReplayOffsetLocked(rawBase)
			curTotal := s.totalBytes
			role := myAttach.role
			var chunk []byte
			nextCursor := aligned
			if aligned < curTotal {
				chunk, outScratch, nextCursor = s.copyFromOffsetIntoLocked(aligned, maxPTYOutboundChunk, outScratch)
			}
			cursor = aligned
			myAttach.cursor = aligned
			if s.controllerID == myAttach.gen {
				s.notifyReaderSpaceLocked()
			}
			s.mu.Unlock()

			if err := fw.WriteControl(proto.PTYControlPayload{
				Action:           proto.PTYControlOverflowReset,
				BaseOffset:       aligned,
				CurrentOffset:    curTotal,
				RecoveryBytes:    len(recoveryBytes),
				YourAttachmentID: myAttach.gen,
				YourRole:         role,
			}); err != nil {
				return
			}
			if err := fw.WriteData(recoveryBytes); err != nil {
				return
			}
			if len(chunk) > 0 {
				if err := fw.WriteData(chunk); err != nil {
					return
				}
				s.mu.Lock()
				cursor = nextCursor
				if s.attachments[myAttach.gen] == myAttach {
					myAttach.cursor = cursor
					if s.controllerID == myAttach.gen {
						s.notifyReaderSpaceLocked()
					}
				}
				s.mu.Unlock()
			}
			continue
		}

		if cursor < s.totalBytes {
			var chunk []byte
			var nextCursor uint64
			chunk, outScratch, nextCursor = s.copyFromOffsetIntoLocked(cursor, maxPTYOutboundChunk, outScratch)
			s.mu.Unlock()
			if len(chunk) > 0 {
				if err := fw.WriteData(chunk); err != nil {
					return
				}
				s.mu.Lock()
				cursor = nextCursor
				if s.attachments[myAttach.gen] == myAttach {
					myAttach.cursor = cursor
					if s.controllerID == myAttach.gen {
						s.notifyReaderSpaceLocked()
					}
				}
				s.mu.Unlock()
			} else {
				cursor = nextCursor
			}
			continue
		}

		if s.exited {
			code := s.exitCode
			s.mu.Unlock()
			if err := fw.WriteExit(code); err == nil {
				s.mu.Lock()
				s.exitDelivered = true
				s.mu.Unlock()
			}
			return
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		wakeCh := myAttach.wakeCh
		s.mu.Unlock()

		select {
		case <-wakeCh:
		case <-attachCtx.Done():
			return
		}
	}
}

func (s *managedPTYSession) detach(att *ptyAttachment) {
	if att == nil {
		return
	}
	var ttl time.Duration
	if s.manager != nil {
		ttl = s.manager.getDetachedTTL()
	} else {
		ttl = defaultPTYDetachedTTL
	}

	cleanupExited := false
	s.mu.Lock()
	cur, ok := s.attachments[att.gen]
	if !ok || cur != att {
		s.mu.Unlock()
		return
	}
	delete(s.attachments, att.gen)
	if s.controllerID == att.gen {
		// Clear controllerID without auto-promoting observers so a mobile observer never
		// surprise-resizes a desktop session; observers promote only via explicit claim_control.
		s.controllerID = 0
	}
	s.notifyReaderSpaceLocked()

	if s.closed {
		s.mu.Unlock()
		return
	}
	if s.exited {
		if len(s.attachments) == 0 && s.exitDelivered {
			cleanupExited = true
		} else if len(s.attachments) > 0 {
			s.enqueuePresenceUpdateLocked()
		}
		s.mu.Unlock()
		if cleanupExited {
			if s.manager != nil {
				s.manager.remove(s.id, s)
			}
			s.terminateWithRevoke(false)
		}
		return
	}

	if len(s.attachments) > 0 {
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
		return
	}

	// Start 12h detachTimer ONLY when the LAST attachment leaves.
	s.detachedAt = time.Now()
	s.armDetachTimerLocked(s.attachSeq, ttl)
	s.mu.Unlock()
}

func (d *Daemon) resolvePTYCallerIdentity(
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
) ptyCallerIdentity {
	id := ptyCallerIdentity{
		pub:              callerPub,
		clientInstanceID: strings.TrimSpace(req.ClientInstanceID),
		deviceName:       strings.TrimSpace(req.DeviceName),
	}
	if ticketPayload != nil {
		id.isGuest = true
		id.grantID = strings.TrimSpace(ticketPayload.GrantID)
		id.shareID = strings.TrimSpace(ticketPayload.ShareCodeID)
		id.userID = strings.TrimSpace(ticketPayload.GranteeUserID)
		id.maxSessions = ticketPayload.MaxSessions
		id.grantExpiresAt = ticketPayload.ExpiresAt
		if peer, ok := d.findAnyKnownPeerByPubKey(callerPub); ok {
			id.nodeID = peer.ID
			id.deviceName = firstNonEmptyString(id.deviceName, peer.Name, peer.Hostname, peer.ID)
		}
		return id
	}
	if peer, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
		id.userID = strings.TrimSpace(peer.OwnerUserID)
		id.nodeID = peer.ID
		id.deviceName = firstNonEmptyString(id.deviceName, peer.Name, peer.Hostname, peer.ID)
	}
	return id
}

func (d *Daemon) servePersistentInboundPTY(
	ctx context.Context,
	bs *BufferedStream,
	cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	sessionID := sanitizePTYSessionID(req.SessionID)
	if sessionID == "" {
		d.serveInboundPTY(ctx, bs, cancelStream, req, linkType)
		return
	}

	cols := req.Cols
	rows := req.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	termEnv := sanitizeTerm(req.Term)
	caller := d.resolvePTYCallerIdentity(callerPub, req, ticketPayload)

	regID := d.registerHostPTYStream(cancelStream)
	sess, resumed, err := d.ptyManager.getOrCreateWithOptions(sessionID, caller, ptyCreateOptions{
		cols: cols,
		rows: rows,
		spec: ptyLaunchSpec{
			Cwd:     req.Cwd,
			Command: req.Command,
			Args:    req.Args,
			Env:     req.Env,
			Term:    termEnv,
		},
		attachMode:        req.AttachMode,
		labels:            req.Labels,
		ringCapacityBytes: req.RingCapacityBytes,
	})
	d.unregisterHostPTYStream(regID)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    err.Error(),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	// Close the TOCTOU window (including true -> false -> true AllowHostPTY toggles during startPTY).
	policyDisabled := d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY
	if ctx.Err() != nil || policyDisabled {
		if policyDisabled || !resumed {
			d.ptyManager.remove(sessionID, sess)
			sess.terminate()
		}
		errMsg := "host PTY shell disabled by target node self-policy"
		if !policyDisabled {
			errMsg = "stream cancelled"
		}
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    errMsg,
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	sess.attachWithCaller(ctx, bs, caller, req, linkType, resumed)
}

func (d *Daemon) serveInboundPTYCtrl(
	ctx context.Context,
	bs *BufferedStream,
	cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey,
	openReq proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	regID := d.registerHostPTYStream(cancelStream)
	defer d.unregisterHostPTYStream(regID)
	defer bs.Close()

	if ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "host PTY shell disabled by target node self-policy",
			LinkType: linkType,
		})
		return
	}
	if err := WriteJSONLine(bs, proto.StreamOpenResponse{
		OK:       true,
		LinkType: linkType,
	}); err != nil {
		return
	}

	caller := d.resolvePTYCallerIdentity(callerPub, openReq, ticketPayload)

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			bs.CancelRead(quicErrRevoked)
			bs.CancelWrite(quicErrRevoked)
			_ = bs.Close()
		case <-stopWatch:
		}
	}()

	for {
		now := time.Now()
		if ticketPayload != nil && ticketPayload.ExpiresAt > 0 && now.Unix() >= ticketPayload.ExpiresAt {
			_ = WriteJSONLine(bs, proto.PTYCtrlResponse{
				OK:    false,
				Error: "grantTicket expired",
			})
			return
		}
		deadline := now.Add(30 * time.Second)
		if ticketPayload != nil && ticketPayload.ExpiresAt > 0 {
			if expTime := time.Unix(ticketPayload.ExpiresAt, 0); expTime.Before(deadline) {
				deadline = expTime
			}
		}
		_ = bs.SetReadDeadline(deadline)
		var ctrlReq proto.PTYCtrlRequest
		if err := ReadJSONLine(bs.br, maxControlHeaderBytes, &ctrlReq); err != nil {
			return
		}
		_ = bs.SetReadDeadline(time.Time{})

		if ticketPayload != nil && ticketPayload.ExpiresAt > 0 && time.Now().Unix() >= ticketPayload.ExpiresAt {
			_ = WriteJSONLine(bs, proto.PTYCtrlResponse{
				OK:    false,
				Error: "grantTicket expired",
			})
			return
		}
		if ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
			_ = WriteJSONLine(bs, proto.PTYCtrlResponse{
				OK:    false,
				Error: "host PTY shell disabled by target node self-policy",
			})
			return
		}

		resp, createdSess := d.ptyManager.handleCtrlRequestWithSession(caller, ctrlReq)

		// Close TOCTOU window if AllowHostPTY was revoked mid create_session, terminating ONLY
		// the exact session instance just created.
		if resp.OK && strings.EqualFold(strings.TrimSpace(ctrlReq.Action), proto.PTYCtrlCreateSession) &&
			createdSess != nil && (ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY) {
			d.ptyManager.terminateIfMatch(createdSess.id, createdSess)
			_ = WriteJSONLine(bs, proto.PTYCtrlResponse{
				OK:    false,
				Error: "host PTY shell disabled by target node self-policy",
			})
			return
		}

		if err := WriteJSONLine(bs, resp); err != nil {
			return
		}
	}
}
