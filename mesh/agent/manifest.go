package agent

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"sshmon/mesh/proto"
)

// TransportMode identifies the native upstream integration channel used inside
// an isolated AgentAdapter.
type TransportMode string

const (
	TransportHTTPHook     TransportMode = "http_hook"
	TransportCommandShim  TransportMode = "command_shim"
	TransportHTTPSSE      TransportMode = "http_sse"
	TransportACPStdio     TransportMode = "acp_stdio"
	TransportAppServerRPC TransportMode = "app_server_rpc"
)

// Valid reports whether m is a recognized TransportMode.
func (m TransportMode) Valid() bool {
	switch m {
	case TransportHTTPHook,
		TransportCommandShim,
		TransportHTTPSSE,
		TransportACPStdio,
		TransportAppServerRPC:
		return true
	default:
		return false
	}
}

// TimeoutUnit defines the unit expected by an upstream CLI's hook/timeout config.
type TimeoutUnit string

const (
	TimeoutUnitSeconds      TimeoutUnit = "s"
	TimeoutUnitMilliseconds TimeoutUnit = "ms"
)

// Valid reports whether u is a supported TimeoutUnit.
func (u TimeoutUnit) Valid() bool {
	return u == TimeoutUnitSeconds || u == TimeoutUnitMilliseconds
}

// AdapterCapabilities summarizes what an adapter supports without leaking
// vendor-specific hook schemas upward.
type AdapterCapabilities struct {
	BlockingApproval       bool   `json:"blockingApproval"`
	ReadOnlyEvents         bool   `json:"readOnlyEvents"`
	SupportsWorkspaceScope bool   `json:"supportsWorkspaceScope,omitempty"`
	SupportsSessionResume  bool   `json:"supportsSessionResume,omitempty"`
	FailModeOnTimeout      string `json:"failModeOnTimeout,omitempty"` // fail_open | fail_closed
}

// ManifestRiskRule declares a default tool-to-risk mapping for an adapter.
// Hardcoded Tier C blocks in PolicyEngine always take precedence over manifest rules.
type ManifestRiskRule struct {
	RuleID      string           `json:"ruleId"`
	ToolPattern string           `json:"toolPattern"`
	ActionKind  string           `json:"actionKind,omitempty"`
	RiskLevel   proto.RiskLevel  `json:"riskLevel"`
	PolicyTier  proto.PolicyTier `json:"policyTier"`
}

// Validate checks a single manifest risk rule.
func (r ManifestRiskRule) Validate() error {
	if strings.TrimSpace(r.RuleID) == "" {
		return errors.New("ruleId is required")
	}
	if strings.TrimSpace(r.ToolPattern) == "" {
		return errors.New("toolPattern is required")
	}
	if !r.RiskLevel.Valid() {
		return fmt.Errorf("invalid riskLevel %q", r.RiskLevel)
	}
	if !r.PolicyTier.Valid() {
		return fmt.Errorf("invalid policyTier %q", r.PolicyTier)
	}
	return nil
}

// AdapterManifest is the declarative capability descriptor embedded by each
// isolated CLI adapter (encoded as JSON using Go stdlib encoding/json).
type AdapterManifest struct {
	ID                string              `json:"id"`
	AgentKind         proto.AgentKind     `json:"agentKind,omitempty"`
	DisplayName       string              `json:"displayName"`
	BinaryName        string              `json:"binaryName"`
	MinVersion        string              `json:"minVersion,omitempty"`
	ProbeArgs         []string            `json:"probeArgs,omitempty"`
	VersionRegex      string              `json:"versionRegex,omitempty"`
	TransportMode     TransportMode       `json:"transportMode"`
	TimeoutUnit       TimeoutUnit         `json:"timeoutUnit"`
	DefaultTimeoutSec int                 `json:"defaultTimeoutSec"`
	TimeoutCeilingSec int                 `json:"timeoutCeilingSec"`
	IsolationMethod   string              `json:"isolationMethod"`
	Capabilities      AdapterCapabilities `json:"capabilities"`
	DefaultRiskRules  []ManifestRiskRule  `json:"defaultRiskRules,omitempty"`
}

var (
	manifestIDRegex     = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,31}$`)
	defaultVersionRegex = regexp.MustCompile(`v?(\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)`)
)

// ParseManifestJSON strictly decodes and validates a JSON-encoded AdapterManifest.
func ParseManifestJSON(data []byte) (AdapterManifest, error) {
	var m AdapterManifest
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil {
		return AdapterManifest{}, fmt.Errorf("decode adapter manifest: %w", err)
	}
	if err := m.Validate(); err != nil {
		return AdapterManifest{}, err
	}
	return m, nil
}

// CanonicalAgentKind returns the manifest's canonical proto.AgentKind, inferring
// it from ID when AgentKind is omitted and falling back to AgentKindOther.
func (m AdapterManifest) CanonicalAgentKind() proto.AgentKind {
	if m.AgentKind != "" && m.AgentKind.Valid() {
		return m.AgentKind
	}
	candidate := proto.AgentKind(strings.ToLower(strings.TrimSpace(m.ID)))
	if candidate.Valid() && candidate != proto.AgentKindNone {
		return candidate
	}
	return proto.AgentKindOther
}

// Validate checks all required manifest fields, semver syntax, regex syntax,
// timeout bounds, and default risk rules.
func (m AdapterManifest) Validate() error {
	id := strings.TrimSpace(m.ID)
	if !manifestIDRegex.MatchString(id) {
		return fmt.Errorf("invalid manifest id %q: must match %s", m.ID, manifestIDRegex.String())
	}
	if m.AgentKind != "" && (!m.AgentKind.Valid() || m.AgentKind == proto.AgentKindNone) {
		return fmt.Errorf("invalid manifest agentKind %q", m.AgentKind)
	}
	if strings.TrimSpace(m.DisplayName) == "" {
		return errors.New("displayName is required")
	}
	if strings.TrimSpace(m.BinaryName) == "" {
		return errors.New("binaryName is required")
	}
	if strings.ContainsAny(m.BinaryName, "/\\\x00") {
		return fmt.Errorf("binaryName %q must be a bare executable name", m.BinaryName)
	}
	if strings.TrimSpace(m.MinVersion) != "" {
		if _, err := ParseSemver(m.MinVersion); err != nil {
			return fmt.Errorf("minVersion: %w", err)
		}
	}
	if strings.TrimSpace(m.VersionRegex) != "" {
		if _, err := regexp.Compile(m.VersionRegex); err != nil {
			return fmt.Errorf("versionRegex: %w", err)
		}
	}
	if !m.TransportMode.Valid() {
		return fmt.Errorf("invalid transportMode %q", m.TransportMode)
	}
	if !m.TimeoutUnit.Valid() {
		return fmt.Errorf("invalid timeoutUnit %q", m.TimeoutUnit)
	}
	if m.DefaultTimeoutSec <= 0 {
		return fmt.Errorf("defaultTimeoutSec must be positive, got %d", m.DefaultTimeoutSec)
	}
	if m.TimeoutCeilingSec < m.DefaultTimeoutSec {
		return fmt.Errorf("timeoutCeilingSec (%d) must be >= defaultTimeoutSec (%d)", m.TimeoutCeilingSec, m.DefaultTimeoutSec)
	}
	if strings.TrimSpace(m.IsolationMethod) == "" {
		return errors.New("isolationMethod is required")
	}
	if fm := m.Capabilities.FailModeOnTimeout; fm != "" && fm != "fail_open" && fm != "fail_closed" {
		return fmt.Errorf("invalid failModeOnTimeout %q", fm)
	}
	for i, rule := range m.DefaultRiskRules {
		if err := rule.Validate(); err != nil {
			return fmt.Errorf("defaultRiskRules[%d]: %w", i, err)
		}
	}
	return nil
}

// EffectiveTimeoutSec clamps requestedSec into [1, TimeoutCeilingSec], falling
// back to DefaultTimeoutSec when requestedSec <= 0.
func (m AdapterManifest) EffectiveTimeoutSec(requestedSec int) int {
	sec := requestedSec
	if sec <= 0 {
		sec = m.DefaultTimeoutSec
	}
	if sec <= 0 {
		sec = 1
	}
	if m.TimeoutCeilingSec > 0 && sec > m.TimeoutCeilingSec {
		sec = m.TimeoutCeilingSec
	}
	return sec
}

// FormatTimeout converts requestedSec (clamped to manifest bounds) into the
// manifest's declared TimeoutUnit (seconds or milliseconds).
func (m AdapterManifest) FormatTimeout(requestedSec int) int {
	sec := m.EffectiveTimeoutSec(requestedSec)
	if m.TimeoutUnit == TimeoutUnitMilliseconds {
		return sec * 1000
	}
	return sec
}

// ExtractVersion parses a version token from probe command output using
// VersionRegex (or a default semver regex when VersionRegex is empty).
func (m AdapterManifest) ExtractVersion(output string) (string, error) {
	re := defaultVersionRegex
	if strings.TrimSpace(m.VersionRegex) != "" {
		var err error
		re, err = regexp.Compile(m.VersionRegex)
		if err != nil {
			return "", fmt.Errorf("compile versionRegex: %w", err)
		}
	}
	matches := re.FindStringSubmatch(output)
	if len(matches) == 0 {
		return "", errors.New("version string not found in probe output")
	}
	if len(matches) >= 2 && strings.TrimSpace(matches[1]) != "" {
		return strings.TrimPrefix(strings.TrimSpace(matches[1]), "v"), nil
	}
	return strings.TrimPrefix(strings.TrimSpace(matches[0]), "v"), nil
}

// Semver holds a parsed semantic version (major.minor[.patch][-prerelease]).
type Semver struct {
	Major      int
	Minor      int
	Patch      int
	Prerelease string
}

// ParseSemver parses a version string with optional leading 'v', optional patch
// component (defaulting to 0), optional '-prerelease', and ignored '+build'.
func ParseSemver(raw string) (Semver, error) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "v")
	if s == "" {
		return Semver{}, errors.New("empty version")
	}
	if idx := strings.IndexByte(s, '+'); idx >= 0 {
		s = s[:idx]
	}
	var pre string
	if idx := strings.IndexByte(s, '-'); idx >= 0 {
		pre = s[idx+1:]
		s = s[:idx]
		if pre == "" {
			return Semver{}, fmt.Errorf("invalid semver %q: empty prerelease", raw)
		}
	}
	parts := strings.Split(s, ".")
	if len(parts) < 2 || len(parts) > 3 {
		return Semver{}, fmt.Errorf("invalid semver %q: expected major.minor[.patch]", raw)
	}
	nums := make([]int, 3)
	for i, p := range parts {
		if p == "" {
			return Semver{}, fmt.Errorf("invalid semver %q: empty numeric component", raw)
		}
		for _, r := range p {
			if r < '0' || r > '9' {
				return Semver{}, fmt.Errorf("invalid semver %q: non-numeric component %q", raw, p)
			}
		}
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return Semver{}, fmt.Errorf("invalid semver %q", raw)
		}
		nums[i] = n
	}
	return Semver{
		Major:      nums[0],
		Minor:      nums[1],
		Patch:      nums[2],
		Prerelease: pre,
	}, nil
}

// CompareSemver compares a and b according to SemVer 2.0.0 precedence.
// Returns -1 if a < b, 0 if a == b, and +1 if a > b.
func CompareSemver(a, b Semver) int {
	if a.Major != b.Major {
		return cmpInt(a.Major, b.Major)
	}
	if a.Minor != b.Minor {
		return cmpInt(a.Minor, b.Minor)
	}
	if a.Patch != b.Patch {
		return cmpInt(a.Patch, b.Patch)
	}
	if a.Prerelease == b.Prerelease {
		return 0
	}
	// A normal release has higher precedence than a prerelease.
	if a.Prerelease == "" {
		return 1
	}
	if b.Prerelease == "" {
		return -1
	}
	ap := strings.Split(a.Prerelease, ".")
	bp := strings.Split(b.Prerelease, ".")
	limit := len(ap)
	if len(bp) < limit {
		limit = len(bp)
	}
	for i := 0; i < limit; i++ {
		if ap[i] == bp[i] {
			continue
		}
		an, aNum := parseDigits(ap[i])
		bn, bNum := parseDigits(bp[i])
		switch {
		case aNum && bNum:
			return cmpInt(an, bn)
		case aNum && !bNum:
			return -1
		case !aNum && bNum:
			return 1
		default:
			if ap[i] < bp[i] {
				return -1
			}
			return 1
		}
	}
	return cmpInt(len(ap), len(bp))
}

// VersionAtLeast reports whether actual >= minimum using SemVer precedence.
// An empty minimum always returns (true, nil).
func VersionAtLeast(actual, minimum string) (bool, error) {
	if strings.TrimSpace(minimum) == "" {
		return true, nil
	}
	av, err := ParseSemver(actual)
	if err != nil {
		return false, fmt.Errorf("actual version: %w", err)
	}
	mv, err := ParseSemver(minimum)
	if err != nil {
		return false, fmt.Errorf("minimum version: %w", err)
	}
	return CompareSemver(av, mv) >= 0, nil
}

func cmpInt(a, b int) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

func parseDigits(s string) (int, bool) {
	if s == "" {
		return 0, false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return 0, false
		}
	}
	n, err := strconv.Atoi(s)
	if err != nil {
		return 0, false
	}
	return n, true
}
