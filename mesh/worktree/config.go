package worktree

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	ConfigVersion    = 1
	ConfigFileName   = proto.ConfigFileName
	MaxConfigBytes   = 256 * 1024
	DefaultBranch    = "main"
	DefaultAgent     = "shell"
	DefaultPreset    = "balanced"
	DefaultRetries   = 3
	MaxRetriesCap    = 5
	DefaultRunMins   = 45
	MaxRunMinutesCap = 1440
)

var (
	// ErrDisallowedPreset is returned when airtty.yaml requests a forbidden preset such as "yolo".
	ErrDisallowedPreset = errors.New("disallowed autoApproval preset")
	// ErrConfigUntrusted is returned when a repository's airtty.yaml has never been approved.
	ErrConfigUntrusted = errors.New("airtty.yaml is not trusted yet")
	// ErrConfigChanged is returned when airtty.yaml's SHA-256 differs from the trusted hash.
	ErrConfigChanged = errors.New("airtty.yaml hash changed since last trust approval")
)

// Config represents the native AirTTY v1 repository manifest (<repoRoot>/airtty.yaml).
type Config struct {
	Version                  int                `json:"version"`
	DefaultBranch            string             `json:"defaultBranch"`
	DefaultAgent             string             `json:"defaultAgent"`
	CopyFiles                []string           `json:"copyFiles,omitempty"`
	APFSCloneDirs            []string           `json:"apfsCloneDirs,omitempty"`
	Hooks                    HooksConfig        `json:"hooks"`
	GateRemovalOnArchiveHook bool               `json:"gateRemovalOnArchiveHook"`
	AutoApproval             AutoApprovalConfig `json:"autoApproval"`
	Autopilot                AutopilotConfig    `json:"autopilot"`
}

// HooksConfig declares optional lifecycle shell hooks executed for a worktree.
type HooksConfig struct {
	Setup   string `json:"setup,omitempty"`
	Archive string `json:"archive,omitempty"`
}

// AutoApprovalConfig overlays workspace-scoped approval rules on top of the
// built-in tiered PolicyEngine defaults. Built-in Tier C rules are never weakened.
type AutoApprovalConfig struct {
	Preset         string   `json:"preset"`
	Allow          []string `json:"allow,omitempty"`
	Ask            []string `json:"ask,omitempty"`
	AlwaysEscalate []string `json:"alwaysEscalate,omitempty"`
}

// AutopilotConfig defines default Autopilot Lite execution guardrails.
type AutopilotConfig struct {
	AutoStartSimple bool `json:"autoStartSimple"`
	AutoStartMulti  bool `json:"autoStartMulti"`
	MaxRetries      int  `json:"maxRetries"`
	MaxRunMinutes   int  `json:"maxRunMinutes"`
}

// DefaultConfig returns a Config populated with safe v1 defaults.
func DefaultConfig() Config {
	return Config{
		Version:                  ConfigVersion,
		DefaultBranch:            DefaultBranch,
		DefaultAgent:             DefaultAgent,
		GateRemovalOnArchiveHook: true,
		AutoApproval: AutoApprovalConfig{
			Preset: DefaultPreset,
		},
		Autopilot: AutopilotConfig{
			AutoStartSimple: true,
			AutoStartMulti:  false,
			MaxRetries:      DefaultRetries,
			MaxRunMinutes:   DefaultRunMins,
		},
	}
}

// WorkspacePolicyRules converts AutoApproval into an agent.WorkspacePolicyRules overlay.
func (c Config) WorkspacePolicyRules() *agent.WorkspacePolicyRules {
	rules := &agent.WorkspacePolicyRules{
		Preset: c.AutoApproval.Preset,
	}
	if len(c.AutoApproval.Allow) > 0 {
		rules.Allow = append([]string(nil), c.AutoApproval.Allow...)
	}
	if len(c.AutoApproval.Ask) > 0 {
		rules.Ask = append([]string(nil), c.AutoApproval.Ask...)
	}
	if len(c.AutoApproval.AlwaysEscalate) > 0 {
		rules.AlwaysEscalate = append([]string(nil), c.AutoApproval.AlwaysEscalate...)
	}
	return rules
}

// ComputeConfigSHA256 returns the lowercase hex SHA-256 digest of raw airtty.yaml bytes.
func ComputeConfigSHA256(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

// LoadConfig reads and strictly parses <repoRoot>/airtty.yaml, refusing symlinks
// and oversized files. If the file does not exist, os.ErrNotExist is returned.
func LoadConfig(repoRoot string) (Config, []byte, error) {
	if strings.TrimSpace(repoRoot) == "" {
		return Config{}, nil, errors.New("repoRoot is required")
	}
	cfgPath := filepath.Join(repoRoot, ConfigFileName)
	lst, err := os.Lstat(cfgPath)
	if err != nil {
		return Config{}, nil, err
	}
	if lst.Mode()&os.ModeSymlink != 0 {
		return Config{}, nil, fmt.Errorf("%w: %s", ErrSymlinkForbidden, ConfigFileName)
	}
	if !lst.Mode().IsRegular() {
		return Config{}, nil, fmt.Errorf("%s must be a regular file", ConfigFileName)
	}
	if lst.Size() > MaxConfigBytes {
		return Config{}, nil, fmt.Errorf("%s exceeds maximum allowed size (%d bytes)", ConfigFileName, MaxConfigBytes)
	}
	f, err := os.Open(cfgPath)
	if err != nil {
		return Config{}, nil, err
	}
	defer f.Close()
	fst, err := f.Stat()
	if err != nil {
		return Config{}, nil, err
	}
	if !os.SameFile(lst, fst) || !fst.Mode().IsRegular() {
		return Config{}, nil, fmt.Errorf("%s changed or is not a regular file", ConfigFileName)
	}
	raw, err := io.ReadAll(io.LimitReader(f, MaxConfigBytes+1))
	if err != nil {
		return Config{}, nil, err
	}
	if len(raw) > MaxConfigBytes {
		return Config{}, nil, fmt.Errorf("%s exceeds maximum allowed size (%d bytes)", ConfigFileName, MaxConfigBytes)
	}
	cfg, err := ParseConfig(raw)
	if err != nil {
		return Config{}, nil, err
	}
	return cfg, raw, nil
}

// ParseConfig strictly parses an airtty.yaml v1 document using only Go stdlib.
// Unknown keys, duplicate keys, tab indentation, multi-document streams,
// YAML anchors/tags, invalid types, and forbidden presets (e.g. "yolo") fail closed.
func ParseConfig(raw []byte) (Config, error) {
	if len(raw) > MaxConfigBytes {
		return Config{}, fmt.Errorf("config exceeds max size of %d bytes", MaxConfigBytes)
	}
	if !utf8.Valid(raw) {
		return Config{}, errors.New("config must be valid UTF-8")
	}
	src := string(raw)
	if strings.ContainsRune(src, '\x00') {
		return Config{}, errors.New("config must not contain NUL bytes")
	}
	src = strings.TrimPrefix(src, "\uFEFF")
	src = strings.ReplaceAll(src, "\r\n", "\n")
	src = strings.ReplaceAll(src, "\r", "\n")

	lines := tokenizeYAMLLines(src)
	p := &yamlParser{lines: lines}
	cfg, hasVersion, err := p.parseRoot()
	if err != nil {
		return Config{}, err
	}
	if !hasVersion {
		return Config{}, errors.New("airtty.yaml: missing required field \"version\"")
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

type yamlLine struct {
	num    int
	indent int
	text   string
	hasTab bool
}

func tokenizeYAMLLines(src string) []yamlLine {
	rawLines := strings.Split(src, "\n")
	out := make([]yamlLine, 0, len(rawLines))
	for i, r := range rawLines {
		indent := 0
		hasTab := false
		for indent < len(r) {
			if r[indent] == ' ' {
				indent++
			} else if r[indent] == '\t' {
				hasTab = true
				break
			} else {
				break
			}
		}
		trimmed := strings.TrimSpace(r[indent:])
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		out = append(out, yamlLine{
			num:    i + 1,
			indent: indent,
			text:   r[indent:],
			hasTab: hasTab,
		})
	}
	return out
}

type yamlParser struct {
	lines []yamlLine
	pos   int
}

func (p *yamlParser) parseRoot() (Config, bool, error) {
	cfg := DefaultConfig()
	seen := make(map[string]int)
	hasVersion := false
	seenContent := false

	for p.pos < len(p.lines) {
		ln := p.lines[p.pos]
		if ln.hasTab {
			return Config{}, false, fmt.Errorf("line %d: tab indentation is not allowed in YAML", ln.num)
		}
		trimmed := strings.TrimSpace(stripYAMLComment(ln.text))
		if trimmed == "" {
			p.pos++
			continue
		}
		if ln.indent == 0 && trimmed == "---" {
			if seenContent {
				return Config{}, false, fmt.Errorf("line %d: multi-document YAML is not supported", ln.num)
			}
			p.pos++
			continue
		}
		if ln.indent == 0 && trimmed == "..." {
			p.pos++
			for p.pos < len(p.lines) {
				rem := p.lines[p.pos]
				if strings.TrimSpace(stripYAMLComment(rem.text)) != "" {
					return Config{}, false, fmt.Errorf("line %d: unexpected content after document end marker", rem.num)
				}
				p.pos++
			}
			break
		}
		if ln.indent != 0 {
			return Config{}, false, fmt.Errorf("line %d: unexpected top-level indentation %d", ln.num, ln.indent)
		}
		seenContent = true

		key, valRaw, err := splitYAMLKeyValue(ln.text, ln.num)
		if err != nil {
			return Config{}, false, err
		}
		if prev, dup := seen[key]; dup {
			return Config{}, false, fmt.Errorf("line %d: duplicate key %q (previously defined at line %d)", ln.num, key, prev)
		}
		seen[key] = ln.num
		p.pos++

		switch key {
		case "version":
			v, err := parseStrictYAMLInt(valRaw, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.Version = v
			hasVersion = true
		case "defaultBranch":
			s, err := parseStrictYAMLString(valRaw, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.DefaultBranch = s
		case "defaultAgent":
			s, err := parseStrictYAMLString(valRaw, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.DefaultAgent = strings.ToLower(strings.TrimSpace(s))
		case "copyFiles":
			list, err := p.parseStringList(valRaw, ln.indent, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.CopyFiles = list
		case "apfsCloneDirs":
			list, err := p.parseStringList(valRaw, ln.indent, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.APFSCloneDirs = list
		case "gateRemovalOnArchiveHook":
			b, err := parseStrictYAMLBool(valRaw, ln.num, key)
			if err != nil {
				return Config{}, false, err
			}
			cfg.GateRemovalOnArchiveHook = b
		case "hooks":
			if err := p.parseHooks(valRaw, ln.indent, ln.num, &cfg.Hooks); err != nil {
				return Config{}, false, err
			}
		case "autoApproval":
			if err := p.parseAutoApproval(valRaw, ln.indent, ln.num, &cfg.AutoApproval); err != nil {
				return Config{}, false, err
			}
		case "autopilot":
			if err := p.parseAutopilot(valRaw, ln.indent, ln.num, &cfg.Autopilot); err != nil {
				return Config{}, false, err
			}
		default:
			return Config{}, false, fmt.Errorf("line %d: unknown top-level key %q", ln.num, key)
		}
	}
	return cfg, hasVersion, nil
}

func (p *yamlParser) parseBlockMapping(valRaw string, parentIndent, parentLine int, section string, onEntry func(key, val string, indent, lineNum int) error) error {
	val := strings.TrimSpace(valRaw)
	if val == "{}" {
		return nil
	}
	if val != "" {
		if err := rejectUnsupportedYAMLToken(val, parentLine); err != nil {
			return err
		}
		return fmt.Errorf("line %d: key %q expects a mapping block", parentLine, section)
	}
	expectedIndent := -1
	seen := make(map[string]int)
	for p.pos < len(p.lines) {
		ln := p.lines[p.pos]
		if ln.hasTab {
			return fmt.Errorf("line %d: tab indentation is not allowed in YAML", ln.num)
		}
		if ln.indent <= parentIndent {
			break
		}
		if expectedIndent == -1 {
			expectedIndent = ln.indent
		} else if ln.indent != expectedIndent {
			return fmt.Errorf("line %d: inconsistent indentation inside %q (got %d, want %d)", ln.num, section, ln.indent, expectedIndent)
		}
		key, entryVal, err := splitYAMLKeyValue(ln.text, ln.num)
		if err != nil {
			return err
		}
		if prev, dup := seen[key]; dup {
			return fmt.Errorf("line %d: duplicate key %q.%q (previously defined at line %d)", ln.num, section, key, prev)
		}
		seen[key] = ln.num
		p.pos++
		if err := onEntry(key, entryVal, ln.indent, ln.num); err != nil {
			return err
		}
	}
	return nil
}

func (p *yamlParser) parseHooks(valRaw string, parentIndent, parentLine int, dst *HooksConfig) error {
	return p.parseBlockMapping(valRaw, parentIndent, parentLine, "hooks", func(key, val string, _, lineNum int) error {
		switch key {
		case "setup":
			s, err := parseStrictYAMLString(val, lineNum, "hooks.setup")
			if err != nil {
				return err
			}
			dst.Setup = s
		case "archive":
			s, err := parseStrictYAMLString(val, lineNum, "hooks.archive")
			if err != nil {
				return err
			}
			dst.Archive = s
		default:
			return fmt.Errorf("line %d: unknown key %q in hooks", lineNum, key)
		}
		return nil
	})
}

func (p *yamlParser) parseAutoApproval(valRaw string, parentIndent, parentLine int, dst *AutoApprovalConfig) error {
	return p.parseBlockMapping(valRaw, parentIndent, parentLine, "autoApproval", func(key, val string, indent, lineNum int) error {
		switch key {
		case "preset":
			s, err := parseStrictYAMLString(val, lineNum, "autoApproval.preset")
			if err != nil {
				return err
			}
			dst.Preset = strings.ToLower(strings.TrimSpace(s))
		case "allow":
			list, err := p.parseStringList(val, indent, lineNum, "autoApproval.allow")
			if err != nil {
				return err
			}
			dst.Allow = list
		case "ask":
			list, err := p.parseStringList(val, indent, lineNum, "autoApproval.ask")
			if err != nil {
				return err
			}
			dst.Ask = list
		case "alwaysEscalate":
			list, err := p.parseStringList(val, indent, lineNum, "autoApproval.alwaysEscalate")
			if err != nil {
				return err
			}
			dst.AlwaysEscalate = list
		default:
			return fmt.Errorf("line %d: unknown key %q in autoApproval", lineNum, key)
		}
		return nil
	})
}

func (p *yamlParser) parseAutopilot(valRaw string, parentIndent, parentLine int, dst *AutopilotConfig) error {
	return p.parseBlockMapping(valRaw, parentIndent, parentLine, "autopilot", func(key, val string, _, lineNum int) error {
		switch key {
		case "autoStartSimple":
			b, err := parseStrictYAMLBool(val, lineNum, "autopilot.autoStartSimple")
			if err != nil {
				return err
			}
			dst.AutoStartSimple = b
		case "autoStartMulti":
			b, err := parseStrictYAMLBool(val, lineNum, "autopilot.autoStartMulti")
			if err != nil {
				return err
			}
			dst.AutoStartMulti = b
		case "maxRetries":
			v, err := parseStrictYAMLInt(val, lineNum, "autopilot.maxRetries")
			if err != nil {
				return err
			}
			dst.MaxRetries = v
		case "maxRunMinutes":
			v, err := parseStrictYAMLInt(val, lineNum, "autopilot.maxRunMinutes")
			if err != nil {
				return err
			}
			dst.MaxRunMinutes = v
		default:
			return fmt.Errorf("line %d: unknown key %q in autopilot", lineNum, key)
		}
		return nil
	})
}

func (p *yamlParser) parseStringList(valRaw string, keyIndent, keyLine int, field string) ([]string, error) {
	val := strings.TrimSpace(valRaw)
	if val != "" {
		if err := rejectUnsupportedYAMLToken(val, keyLine); err != nil {
			return nil, err
		}
		if !strings.HasPrefix(val, "[") {
			return nil, fmt.Errorf("line %d: %s expects a YAML sequence", keyLine, field)
		}
		return parseFlowStringList(val, keyLine, field)
	}

	var out []string
	seqIndent := -1
	for p.pos < len(p.lines) {
		ln := p.lines[p.pos]
		if ln.hasTab {
			return nil, fmt.Errorf("line %d: tab indentation is not allowed in YAML", ln.num)
		}
		text := stripYAMLComment(ln.text)
		trimmed := strings.TrimSpace(text)
		isSeqItem := trimmed == "-" || strings.HasPrefix(trimmed, "- ")
		if ln.indent < keyIndent {
			break
		}
		if ln.indent == keyIndent && !isSeqItem {
			break
		}
		if !isSeqItem {
			return nil, fmt.Errorf("line %d: expected sequence item \"- <value>\" inside %s", ln.num, field)
		}
		if seqIndent == -1 {
			seqIndent = ln.indent
		} else if ln.indent != seqIndent {
			return nil, fmt.Errorf("line %d: inconsistent sequence indentation inside %s (got %d, want %d)", ln.num, field, ln.indent, seqIndent)
		}
		itemRaw := ""
		if len(trimmed) > 1 {
			itemRaw = strings.TrimSpace(trimmed[1:])
		}
		item, err := parseStrictYAMLString(itemRaw, ln.num, field)
		if err != nil {
			return nil, err
		}
		out = append(out, item)
		p.pos++
	}
	return out, nil
}

func splitYAMLKeyValue(line string, lineNum int) (string, string, error) {
	cleaned := strings.TrimSpace(stripYAMLComment(line))
	if strings.HasPrefix(cleaned, "- ") || cleaned == "-" {
		return "", "", fmt.Errorf("line %d: unexpected sequence item in mapping", lineNum)
	}
	colon := -1
	inSingle := false
	inDouble := false
	for i := 0; i < len(cleaned); i++ {
		c := cleaned[i]
		if inSingle {
			if c == '\'' {
				if i+1 < len(cleaned) && cleaned[i+1] == '\'' {
					i++
					continue
				}
				inSingle = false
			}
			continue
		}
		if inDouble {
			if c == '\\' {
				i++
				continue
			}
			if c == '"' {
				inDouble = false
			}
			continue
		}
		switch c {
		case '\'':
			if i == 0 || !isYAMLWordByte(cleaned[i-1]) {
				inSingle = true
			}
		case '"':
			if i == 0 || !isYAMLWordByte(cleaned[i-1]) {
				inDouble = true
			}
		case ':':
			if i+1 == len(cleaned) || cleaned[i+1] == ' ' {
				colon = i
			}
		}
		if colon >= 0 {
			break
		}
	}
	if inSingle || inDouble {
		return "", "", fmt.Errorf("line %d: unterminated quoted string", lineNum)
	}
	if colon <= 0 {
		return "", "", fmt.Errorf("line %d: expected \"key: value\" mapping entry", lineNum)
	}
	key := strings.TrimSpace(cleaned[:colon])
	if key == "<<" {
		return "", "", fmt.Errorf("line %d: YAML merge keys (<<) are not supported", lineNum)
	}
	if strings.HasPrefix(key, "\"") || strings.HasPrefix(key, "'") {
		unq, err := parseStrictYAMLString(key, lineNum, "key")
		if err != nil {
			return "", "", err
		}
		key = unq
	}
	if key == "" {
		return "", "", fmt.Errorf("line %d: empty mapping key", lineNum)
	}
	val := strings.TrimSpace(cleaned[colon+1:])
	return key, val, nil
}

func stripYAMLComment(line string) string {
	inSingle := false
	inDouble := false
	for i := 0; i < len(line); i++ {
		c := line[i]
		if inSingle {
			if c == '\'' {
				if i+1 < len(line) && line[i+1] == '\'' {
					i++
					continue
				}
				inSingle = false
			}
			continue
		}
		if inDouble {
			if c == '\\' {
				i++
				continue
			}
			if c == '"' {
				inDouble = false
			}
			continue
		}
		switch c {
		case '\'':
			if i == 0 || !isYAMLWordByte(line[i-1]) {
				inSingle = true
			}
		case '"':
			if i == 0 || !isYAMLWordByte(line[i-1]) {
				inDouble = true
			}
		case '#':
			if i == 0 || line[i-1] == ' ' || line[i-1] == '\t' {
				return strings.TrimRight(line[:i], " \t")
			}
		}
	}
	return strings.TrimRight(line, " \t")
}

func isYAMLWordByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

func rejectUnsupportedYAMLToken(val string, lineNum int) error {
	if val == "" {
		return nil
	}
	switch val[0] {
	case '&':
		return fmt.Errorf("line %d: YAML anchors (&) are not supported", lineNum)
	case '*':
		return fmt.Errorf("line %d: YAML aliases (*) are not supported; quote wildcard strings", lineNum)
	case '!':
		return fmt.Errorf("line %d: YAML tags (!) are not supported", lineNum)
	case '|', '>':
		return fmt.Errorf("line %d: YAML block scalars (%c) are not supported", lineNum, val[0])
	}
	return nil
}

func parseStrictYAMLBool(val string, lineNum int, field string) (bool, error) {
	v := strings.TrimSpace(val)
	if err := rejectUnsupportedYAMLToken(v, lineNum); err != nil {
		return false, err
	}
	switch v {
	case "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, fmt.Errorf("line %d: %s expects boolean true or false, got %q", lineNum, field, v)
	}
}

func parseStrictYAMLInt(val string, lineNum int, field string) (int, error) {
	v := strings.TrimSpace(val)
	if err := rejectUnsupportedYAMLToken(v, lineNum); err != nil {
		return 0, err
	}
	if v == "" {
		return 0, fmt.Errorf("line %d: %s requires an integer value", lineNum, field)
	}
	start := 0
	if v[0] == '-' {
		start = 1
	}
	if start >= len(v) {
		return 0, fmt.Errorf("line %d: %s expects integer, got %q", lineNum, field, v)
	}
	for i := start; i < len(v); i++ {
		if v[i] < '0' || v[i] > '9' {
			return 0, fmt.Errorf("line %d: %s expects base-10 integer, got %q", lineNum, field, v)
		}
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return 0, fmt.Errorf("line %d: %s integer out of range: %w", lineNum, field, err)
	}
	return n, nil
}

func parseStrictYAMLString(val string, lineNum int, field string) (string, error) {
	v := strings.TrimSpace(val)
	if v == "" {
		return "", fmt.Errorf("line %d: %s requires a string value", lineNum, field)
	}
	if err := rejectUnsupportedYAMLToken(v, lineNum); err != nil {
		return "", err
	}
	if v[0] == '"' {
		s, rest, err := decodeDoubleQuotedYAML(v, lineNum)
		if err != nil {
			return "", err
		}
		if strings.TrimSpace(rest) != "" {
			return "", fmt.Errorf("line %d: unexpected trailing characters in %s", lineNum, field)
		}
		return s, nil
	}
	if v[0] == '\'' {
		s, rest, err := decodeSingleQuotedYAML(v, lineNum)
		if err != nil {
			return "", err
		}
		if strings.TrimSpace(rest) != "" {
			return "", fmt.Errorf("line %d: unexpected trailing characters in %s", lineNum, field)
		}
		return s, nil
	}
	if v[0] == '[' || v[0] == '{' {
		return "", fmt.Errorf("line %d: %s expects string scalar, got flow collection", lineNum, field)
	}
	if v == "null" || v == "~" {
		return "", fmt.Errorf("line %d: %s must be a non-null string", lineNum, field)
	}
	return v, nil
}

func decodeDoubleQuotedYAML(s string, lineNum int) (string, string, error) {
	var b strings.Builder
	for i := 1; i < len(s); i++ {
		c := s[i]
		if c == '"' {
			return b.String(), s[i+1:], nil
		}
		if c != '\\' {
			b.WriteByte(c)
			continue
		}
		if i+1 >= len(s) {
			return "", "", fmt.Errorf("line %d: incomplete escape sequence", lineNum)
		}
		i++
		switch s[i] {
		case '"':
			b.WriteByte('"')
		case '\\':
			b.WriteByte('\\')
		case '/':
			b.WriteByte('/')
		case 'n':
			b.WriteByte('\n')
		case 'r':
			b.WriteByte('\r')
		case 't':
			b.WriteByte('\t')
		case 'b':
			b.WriteByte('\b')
		case 'f':
			b.WriteByte('\f')
		case '0':
			return "", "", fmt.Errorf("line %d: NUL escape sequence is forbidden", lineNum)
		case 'u':
			if i+4 >= len(s) {
				return "", "", fmt.Errorf("line %d: incomplete \\u escape sequence", lineNum)
			}
			code, err := strconv.ParseUint(s[i+1:i+5], 16, 32)
			if err != nil {
				return "", "", fmt.Errorf("line %d: invalid \\u escape sequence", lineNum)
			}
			r := rune(code)
			i += 4
			if r >= 0xDC00 && r <= 0xDFFF {
				return "", "", fmt.Errorf("line %d: unexpected lone low UTF-16 surrogate", lineNum)
			}
			if r >= 0xD800 && r <= 0xDBFF {
				if i+6 >= len(s) || s[i+1] != '\\' || s[i+2] != 'u' {
					return "", "", fmt.Errorf("line %d: incomplete UTF-16 surrogate pair", lineNum)
				}
				lo, err := strconv.ParseUint(s[i+3:i+7], 16, 32)
				if err != nil || lo < 0xDC00 || lo > 0xDFFF {
					return "", "", fmt.Errorf("line %d: invalid UTF-16 low surrogate", lineNum)
				}
				r = utf16.DecodeRune(r, rune(lo))
				i += 6
			}
			if r == 0 || r == utf8.RuneError {
				return "", "", fmt.Errorf("line %d: invalid unicode escape sequence", lineNum)
			}
			b.WriteRune(r)
		default:
			return "", "", fmt.Errorf("line %d: unsupported escape sequence \\%c", lineNum, s[i])
		}
	}
	return "", "", fmt.Errorf("line %d: unterminated double-quoted string", lineNum)
}

func decodeSingleQuotedYAML(s string, lineNum int) (string, string, error) {
	var b strings.Builder
	for i := 1; i < len(s); i++ {
		if s[i] == '\'' {
			if i+1 < len(s) && s[i+1] == '\'' {
				b.WriteByte('\'')
				i++
				continue
			}
			return b.String(), s[i+1:], nil
		}
		b.WriteByte(s[i])
	}
	return "", "", fmt.Errorf("line %d: unterminated single-quoted string", lineNum)
}

func parseFlowStringList(s string, lineNum int, field string) ([]string, error) {
	if !strings.HasPrefix(s, "[") || !strings.HasSuffix(s, "]") {
		return nil, fmt.Errorf("line %d: unterminated flow sequence in %s", lineNum, field)
	}
	inner := strings.TrimSpace(s[1 : len(s)-1])
	if inner == "" {
		return []string{}, nil
	}
	var out []string
	i := 0
	for i < len(inner) {
		for i < len(inner) && inner[i] == ' ' {
			i++
		}
		if i >= len(inner) {
			break
		}
		var item string
		var err error
		switch inner[i] {
		case '"':
			var rest string
			item, rest, err = decodeDoubleQuotedYAML(inner[i:], lineNum)
			if err != nil {
				return nil, err
			}
			i = len(inner) - len(rest)
		case '\'':
			var rest string
			item, rest, err = decodeSingleQuotedYAML(inner[i:], lineNum)
			if err != nil {
				return nil, err
			}
			i = len(inner) - len(rest)
		case ',', ']', '[', '{', '}':
			return nil, fmt.Errorf("line %d: invalid token %q in flow sequence %s", lineNum, inner[i], field)
		default:
			start := i
			for i < len(inner) && inner[i] != ',' {
				if inner[i] == '[' || inner[i] == ']' || inner[i] == '{' || inner[i] == '}' {
					return nil, fmt.Errorf("line %d: nested collection not allowed in %s", lineNum, field)
				}
				i++
			}
			raw := strings.TrimSpace(inner[start:i])
			item, err = parseStrictYAMLString(raw, lineNum, field)
			if err != nil {
				return nil, err
			}
		}
		out = append(out, item)
		for i < len(inner) && inner[i] == ' ' {
			i++
		}
		if i < len(inner) {
			if inner[i] != ',' {
				return nil, fmt.Errorf("line %d: expected ',' in flow sequence %s", lineNum, field)
			}
			i++
			// Allow trailing comma only if non-empty? Fail closed on trailing comma.
			if strings.TrimSpace(inner[i:]) == "" {
				return nil, fmt.Errorf("line %d: trailing comma not allowed in %s", lineNum, field)
			}
		}
	}
	return out, nil
}

// Validate enforces all fail-closed airtty.yaml v1 constraints.
func (c Config) Validate() error {
	if c.Version != ConfigVersion {
		return fmt.Errorf("unsupported airtty.yaml version %d (expected %d)", c.Version, ConfigVersion)
	}
	if err := validateGitRefName(c.DefaultBranch, "defaultBranch"); err != nil {
		return err
	}
	switch strings.ToLower(strings.TrimSpace(c.DefaultAgent)) {
	case "shell", "claude", "codex", "gemini", "agy", "opencode":
	default:
		return fmt.Errorf("invalid defaultAgent %q (allowed: shell, claude, codex, gemini, agy, opencode)", c.DefaultAgent)
	}
	for _, f := range c.CopyFiles {
		if _, err := validateRelativeRepoPath(f); err != nil {
			return fmt.Errorf("copyFiles entry %q: %w", f, err)
		}
	}
	for _, d := range c.APFSCloneDirs {
		if _, err := validateRelativeRepoPath(d); err != nil {
			return fmt.Errorf("apfsCloneDirs entry %q: %w", d, err)
		}
	}
	if strings.ContainsRune(c.Hooks.Setup, '\x00') {
		return errors.New("hooks.setup must not contain NUL bytes")
	}
	if strings.ContainsRune(c.Hooks.Archive, '\x00') {
		return errors.New("hooks.archive must not contain NUL bytes")
	}
	preset := strings.ToLower(strings.TrimSpace(c.AutoApproval.Preset))
	if preset == "yolo" {
		return fmt.Errorf("%w: \"yolo\" is strictly forbidden (use \"balanced\" or \"strict\")", ErrDisallowedPreset)
	}
	if preset != "balanced" && preset != "strict" {
		return fmt.Errorf("%w: %q (allowed: balanced, strict)", ErrDisallowedPreset, c.AutoApproval.Preset)
	}
	for _, entry := range []struct {
		name string
		list []string
	}{
		{"autoApproval.allow", c.AutoApproval.Allow},
		{"autoApproval.ask", c.AutoApproval.Ask},
		{"autoApproval.alwaysEscalate", c.AutoApproval.AlwaysEscalate},
	} {
		for _, r := range entry.list {
			trimmed := strings.TrimSpace(r)
			if trimmed == "" {
				return fmt.Errorf("%s contains an empty rule", entry.name)
			}
			if strings.ContainsAny(trimmed, "\x00\r\n") {
				return fmt.Errorf("%s rule %q contains forbidden control characters", entry.name, r)
			}
		}
	}
	if c.Autopilot.MaxRetries < 0 || c.Autopilot.MaxRetries > MaxRetriesCap {
		return fmt.Errorf("autopilot.maxRetries must be between 0 and %d, got %d", MaxRetriesCap, c.Autopilot.MaxRetries)
	}
	if c.Autopilot.MaxRunMinutes < 1 || c.Autopilot.MaxRunMinutes > MaxRunMinutesCap {
		return fmt.Errorf("autopilot.maxRunMinutes must be between 1 and %d, got %d", MaxRunMinutesCap, c.Autopilot.MaxRunMinutes)
	}
	return nil
}

func validateGitRefName(ref, field string) error {
	r := strings.TrimSpace(ref)
	if r == "" {
		return fmt.Errorf("%w: %s is required", ErrInvalidRef, field)
	}
	if r != ref {
		return fmt.Errorf("%w: %s must not have leading or trailing whitespace", ErrInvalidRef, field)
	}
	if strings.HasPrefix(r, "-") || strings.HasPrefix(r, "/") || strings.HasSuffix(r, "/") || strings.HasSuffix(r, ".") || strings.HasSuffix(r, ".lock") {
		return fmt.Errorf("%w: invalid %s %q", ErrInvalidRef, field, ref)
	}
	if strings.Contains(r, "..") || strings.Contains(r, "@{") || strings.Contains(r, "//") {
		return fmt.Errorf("%w: invalid %s %q", ErrInvalidRef, field, ref)
	}
	for _, ch := range r {
		if ch <= 0x20 || ch == 0x7f || strings.ContainsRune("~^:?*[\\", ch) {
			return fmt.Errorf("%w: %s %q contains invalid character %q", ErrInvalidRef, field, ref, ch)
		}
	}
	return nil
}

func validateRelativeRepoPath(raw string) (string, error) {
	if raw == "" {
		return "", errors.New("path must not be empty")
	}
	if strings.ContainsAny(raw, "\x00\r\n") {
		return "", errors.New("path contains forbidden control characters")
	}
	if strings.ContainsRune(raw, '\\') {
		return "", fmt.Errorf("%w: backslash not allowed in relative path", ErrPathEscape)
	}
	if strings.HasPrefix(raw, "/") || filepath.IsAbs(raw) {
		return "", fmt.Errorf("%w: absolute path not allowed", ErrPathEscape)
	}
	for _, seg := range strings.Split(raw, "/") {
		if seg == ".." {
			return "", fmt.Errorf("%w: parent directory traversal not allowed", ErrPathEscape)
		}
		if strings.EqualFold(seg, ".git") {
			return "", fmt.Errorf("%w: .git metadata paths are forbidden", ErrPathEscape)
		}
	}
	cleaned := path.Clean(raw)
	if cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") || strings.HasPrefix(cleaned, "/") {
		return "", fmt.Errorf("%w: escapes repository root", ErrPathEscape)
	}
	for _, seg := range strings.Split(cleaned, "/") {
		if strings.EqualFold(seg, ".git") {
			return "", fmt.Errorf("%w: .git metadata paths are forbidden", ErrPathEscape)
		}
	}
	return filepath.FromSlash(cleaned), nil
}

// TrustStatus classifies whether a repository's airtty.yaml SHA-256 is trusted.
type TrustStatus string

const (
	TrustStatusTrusted      TrustStatus = "trusted"
	TrustStatusUntrustedNew TrustStatus = "untrusted_new"
	TrustStatusChanged      TrustStatus = "changed"
)

// TrustEntry stores a single repository's approved airtty.yaml digest.
type TrustEntry struct {
	RepoRoot    string `json:"repoRoot"`
	SHA256      string `json:"sha256"`
	TrustedAtMs int64  `json:"trustedAtMs"`
}

// TrustCheckResult reports the comparison between current and trusted hashes.
type TrustCheckResult struct {
	RepoRoot      string      `json:"repoRoot"`
	Status        TrustStatus `json:"status"`
	CurrentSHA256 string      `json:"currentSha256"`
	TrustedSHA256 string      `json:"trustedSha256,omitempty"`
	TrustedAtMs   int64       `json:"trustedAtMs,omitempty"`
}

// ConfigTrustStore persists a 0600 JSON map of repoRoot -> TrustEntry using atomic renames.
type ConfigTrustStore struct {
	mu   sync.Mutex
	path string
	now  func() time.Time
}

// NewConfigTrustStore constructs a ConfigTrustStore backed by filePath.
func NewConfigTrustStore(filePath string) *ConfigTrustStore {
	return &ConfigTrustStore{
		path: filePath,
		now:  time.Now,
	}
}

func canonicalRepoKey(repoRoot string) (string, error) {
	trimmed := strings.TrimSpace(repoRoot)
	if trimmed == "" {
		return "", errors.New("repoRoot is required")
	}
	abs, err := filepath.Abs(trimmed)
	if err != nil {
		return "", err
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return filepath.Clean(resolved), nil
	}
	return filepath.Clean(abs), nil
}

func (s *ConfigTrustStore) loadLocked() (map[string]TrustEntry, error) {
	if strings.TrimSpace(s.path) == "" {
		return nil, errors.New("trust store path is required")
	}
	st, err := os.Lstat(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return make(map[string]TrustEntry), nil
		}
		return nil, err
	}
	if st.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("%w: trust store %s", ErrSymlinkForbidden, s.path)
	}
	if !st.Mode().IsRegular() {
		return nil, fmt.Errorf("trust store %s must be a regular file", s.path)
	}
	data, err := os.ReadFile(s.path)
	if err != nil {
		return nil, err
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return make(map[string]TrustEntry), nil
	}
	var entries map[string]TrustEntry
	if err := json.Unmarshal(data, &entries); err != nil {
		return nil, fmt.Errorf("parse trust store %s: %w", s.path, err)
	}
	if entries == nil {
		entries = make(map[string]TrustEntry)
	}
	return entries, nil
}

func (s *ConfigTrustStore) saveLocked(entries map[string]TrustEntry) error {
	payload, err := json.MarshalIndent(entries, "", "  ")
	if err != nil {
		return err
	}
	payload = append(payload, '\n')
	return writeAtomicFile0600(s.path, payload)
}

func writeAtomicFile0600(dstPath string, data []byte) error {
	dir := filepath.Dir(dstPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".airtty-tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, dstPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// Check inspects trust status without treating untrusted/changed configs as Go errors.
func (s *ConfigTrustStore) Check(repoRoot string, raw []byte) (TrustCheckResult, error) {
	key, err := canonicalRepoKey(repoRoot)
	if err != nil {
		return TrustCheckResult{}, err
	}
	cur := ComputeConfigSHA256(raw)

	s.mu.Lock()
	defer s.mu.Unlock()
	entries, err := s.loadLocked()
	if err != nil {
		return TrustCheckResult{}, err
	}
	res := TrustCheckResult{
		RepoRoot:      key,
		CurrentSHA256: cur,
	}
	entry, ok := entries[key]
	if !ok || entry.SHA256 == "" {
		res.Status = TrustStatusUntrustedNew
		return res, nil
	}
	res.TrustedSHA256 = entry.SHA256
	res.TrustedAtMs = entry.TrustedAtMs
	if len(entry.SHA256) == len(cur) && subtle.ConstantTimeCompare([]byte(entry.SHA256), []byte(cur)) == 1 {
		res.Status = TrustStatusTrusted
	} else {
		res.Status = TrustStatusChanged
	}
	return res, nil
}

// Verify checks trust status and fails closed with ErrConfigUntrusted on first
// encounter or ErrConfigChanged if the file hash has drifted.
func (s *ConfigTrustStore) Verify(repoRoot string, raw []byte) (TrustCheckResult, error) {
	res, err := s.Check(repoRoot, raw)
	if err != nil {
		return res, err
	}
	switch res.Status {
	case TrustStatusTrusted:
		return res, nil
	case TrustStatusUntrustedNew:
		return res, fmt.Errorf("%w: %s (sha256=%s)", ErrConfigUntrusted, res.RepoRoot, res.CurrentSHA256)
	case TrustStatusChanged:
		return res, fmt.Errorf("%w: %s (trusted=%s current=%s)", ErrConfigChanged, res.RepoRoot, res.TrustedSHA256, res.CurrentSHA256)
	default:
		return res, ErrConfigUntrusted
	}
}

// Trust records raw's SHA-256 as trusted for repoRoot atomically with mode 0600.
func (s *ConfigTrustStore) Trust(repoRoot string, raw []byte) (TrustEntry, error) {
	return s.TrustHash(repoRoot, ComputeConfigSHA256(raw))
}

// TrustHash records an explicit lowercase 64-hex SHA-256 digest for repoRoot.
func (s *ConfigTrustStore) TrustHash(repoRoot, sha256Hex string) (TrustEntry, error) {
	key, err := canonicalRepoKey(repoRoot)
	if err != nil {
		return TrustEntry{}, err
	}
	h := strings.ToLower(strings.TrimSpace(sha256Hex))
	if len(h) != 64 {
		return TrustEntry{}, fmt.Errorf("invalid sha256 digest length %d", len(h))
	}
	if _, err := hex.DecodeString(h); err != nil {
		return TrustEntry{}, fmt.Errorf("invalid sha256 digest: %w", err)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	entries, err := s.loadLocked()
	if err != nil {
		return TrustEntry{}, err
	}
	entry := TrustEntry{
		RepoRoot:    key,
		SHA256:      h,
		TrustedAtMs: s.now().UnixMilli(),
	}
	entries[key] = entry
	if err := s.saveLocked(entries); err != nil {
		return TrustEntry{}, err
	}
	return entry, nil
}

// Revoke removes a repository's trusted hash entry.
func (s *ConfigTrustStore) Revoke(repoRoot string) error {
	key, err := canonicalRepoKey(repoRoot)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	entries, err := s.loadLocked()
	if err != nil {
		return err
	}
	if _, exists := entries[key]; !exists {
		return nil
	}
	delete(entries, key)
	return s.saveLocked(entries)
}

// List returns a snapshot copy of all trusted repository entries.
func (s *ConfigTrustStore) List() (map[string]TrustEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entries, err := s.loadLocked()
	if err != nil {
		return nil, err
	}
	out := make(map[string]TrustEntry, len(entries))
	for k, v := range entries {
		out[k] = v
	}
	return out, nil
}

// RiskFinding describes a dangerous rule or hook pattern detected in airtty.yaml.
type RiskFinding struct {
	Field    string `json:"field"`
	Rule     string `json:"rule"`
	Severity string `json:"severity"` // "critical" | "high" | "medium"
	Code     string `json:"code"`
	Message  string `json:"message"`
}

// ScanRiskyRules inspects airtty.yaml for overly broad auto-approval wildcards,
// attempts to allowlist Tier C destructive actions, or dangerous lifecycle hooks.
func ScanRiskyRules(cfg Config) []RiskFinding {
	var findings []RiskFinding
	seen := make(map[string]struct{})
	add := func(f RiskFinding) {
		key := f.Field + "|" + f.Code + "|" + f.Rule
		if _, dup := seen[key]; dup {
			return
		}
		seen[key] = struct{}{}
		findings = append(findings, f)
	}

	pe := agent.NewPolicyEngine()

	for _, rawRule := range cfg.AutoApproval.Allow {
		rule := strings.TrimSpace(rawRule)
		if rule == "" {
			continue
		}
		lower := strings.ToLower(rule)
		compact := strings.Join(strings.Fields(lower), " ")

		checkShellTierC := func(cmdExpr string) {
			sample := materializeWildcardSample(cmdExpr)
			if sample == "" || sample == "placeholder" {
				return
			}
			verdict := pe.Evaluate("shell", sample, "", "/workspace", nil)
			if verdict.Tier == proto.PolicyTierCEscalate {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "allow_overlaps_tier_c",
					Message:  fmt.Sprintf("rule overlaps built-in Tier C block (%s): %s", verdict.RuleID, verdict.Reason),
				})
			}
		}

		if idx := strings.IndexByte(rule, ':'); idx >= 0 {
			prefix := strings.ToLower(strings.TrimSpace(rule[:idx]))
			bodyRaw := strings.TrimSpace(rule[idx+1:])
			bodyLower := strings.Join(strings.Fields(strings.ToLower(bodyRaw)), " ")
			normRule := prefix + ":" + bodyLower

			if isWildcardOnlyPattern(prefix) || prefix == "all" {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "wildcard_all",
					Message:  "global wildcard allows unrestricted tool execution",
				})
			}

			switch prefix {
			case "shell", "bash", "sh", "zsh", "exec", "command", "terminal":
				if isWildcardOnlyPattern(bodyLower) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "critical",
						Code:     "wildcard_shell",
						Message:  "blanket shell wildcard allows arbitrary commands outside built-in Tier C checks",
					})
				}
				if hasBroadInterpreterWildcard("shell:" + bodyLower) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "high",
						Code:     "wildcard_interpreter",
						Message:  "broad shell or interpreter wildcard can execute arbitrary code",
					})
				}
				checkShellTierC(bodyRaw)

			case "git":
				if isWildcardOnlyPattern(bodyLower) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "critical",
						Code:     "wildcard_privileged_domain",
						Message:  "blanket git wildcard covers destructive or external-impact operations",
					})
				}
				if strings.HasPrefix(bodyLower, "push") || globMatchesFold(bodyLower, "push") {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "critical",
						Code:     "allow_git_push",
						Message:  "git push is a mandatory Tier C escalation and must not be allowlisted",
					})
				}
				if bodyRaw != "" && !isWildcardOnlyPattern(bodyLower) {
					checkShellTierC("git " + bodyRaw)
				}

			case "deploy", "publish", "sudo":
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "wildcard_privileged_domain",
					Message:  "rule covers privileged or external deployment operations",
				})

			case "write", "edit", "delete", "fs":
				if isWildcardOnlyPattern(bodyLower) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "high",
						Code:     "wildcard_write",
						Message:  "broad filesystem mutation wildcard",
					})
				}
				if samplePath := materializeWildcardSample(bodyRaw); samplePath != "" {
					verdict := pe.Evaluate("edit", "", samplePath, "/workspace", nil)
					if verdict.Tier == proto.PolicyTierCEscalate {
						add(RiskFinding{
							Field:    "autoApproval.allow",
							Rule:     rule,
							Severity: "critical",
							Code:     "allow_overlaps_tier_c",
							Message:  fmt.Sprintf("rule overlaps built-in Tier C block (%s): %s", verdict.RuleID, verdict.Reason),
						})
					}
				}

			case "tool":
				if isWildcardOnlyPattern(bodyLower) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "critical",
						Code:     "wildcard_all",
						Message:  "blanket tool wildcard allows unrestricted tool execution",
					})
				} else if matchesAnyToolFold(bodyLower, shellToolNames) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "critical",
						Code:     "wildcard_shell",
						Message:  "tool pattern allows unrestricted shell command execution",
					})
				} else if matchesAnyToolFold(bodyLower, writeToolNames) {
					add(RiskFinding{
						Field:    "autoApproval.allow",
						Rule:     rule,
						Severity: "high",
						Code:     "wildcard_write",
						Message:  "tool pattern allows broad filesystem mutations",
					})
				}
			}

			if strings.HasPrefix(normRule, "git:push") || strings.Contains(bodyLower, "git push") {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "allow_git_push",
					Message:  "git push is a mandatory Tier C escalation and must not be allowlisted",
				})
			}
			if hasDestructiveRm(normRule) || hasDestructiveRm(bodyLower) {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "allow_destructive_rm",
					Message:  "recursive/forced rm must not be allowlisted",
				})
			}
			if hasPrivilegedOrRemoteExec(normRule) || hasPrivilegedOrRemoteExec(bodyLower) {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "critical",
					Code:     "allow_dangerous_exec",
					Message:  "privileged, deployment, or piped remote execution rule must not be allowlisted",
				})
			}
			if hasSecretPathPattern(bodyLower) {
				add(RiskFinding{
					Field:    "autoApproval.allow",
					Rule:     rule,
					Severity: "high",
					Code:     "allow_secret_path",
					Message:  "rule appears to target secret, credential, or private key files",
				})
			}
			continue
		}

		// Bare policy pattern (matches either tool name or shell command in agent.PolicyEngine).
		if isWildcardOnlyPattern(compact) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "critical",
				Code:     "wildcard_all",
				Message:  "global wildcard allows unrestricted tool execution",
			})
		} else if matchesAnyToolFold(compact, shellToolNames) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "critical",
				Code:     "wildcard_shell",
				Message:  "bare pattern allows unrestricted shell tool execution",
			})
		} else if matchesAnyToolFold(compact, writeToolNames) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "high",
				Code:     "wildcard_write",
				Message:  "bare pattern allows broad filesystem mutation tool execution",
			})
		}
		if strings.Contains(compact, "git push") {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "critical",
				Code:     "allow_git_push",
				Message:  "git push is a mandatory Tier C escalation and must not be allowlisted",
			})
		}
		if hasDestructiveRm(compact) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "critical",
				Code:     "allow_destructive_rm",
				Message:  "recursive/forced rm must not be allowlisted",
			})
		}
		if hasPrivilegedOrRemoteExec(compact) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "critical",
				Code:     "allow_dangerous_exec",
				Message:  "privileged, deployment, or piped remote execution rule must not be allowlisted",
			})
		}
		if hasBroadInterpreterWildcard("shell:" + compact) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "high",
				Code:     "wildcard_interpreter",
				Message:  "broad shell or interpreter wildcard can execute arbitrary code",
			})
		}
		if hasSecretPathPattern(compact) {
			add(RiskFinding{
				Field:    "autoApproval.allow",
				Rule:     rule,
				Severity: "high",
				Code:     "allow_secret_path",
				Message:  "rule appears to target secret, credential, or private key files",
			})
		}
		if !isWildcardOnlyPattern(compact) {
			checkShellTierC(rule)
		}
	}

	scanHook := func(field, cmd string) {
		trimmed := strings.TrimSpace(cmd)
		if trimmed == "" {
			return
		}
		lower := strings.Join(strings.Fields(strings.ToLower(trimmed)), " ")
		if hasDestructiveRm(lower) {
			add(RiskFinding{
				Field:    field,
				Rule:     proto.RedactPreview(trimmed, 160),
				Severity: "high",
				Code:     "hook_destructive_rm",
				Message:  "hook contains recursive/forced rm command",
			})
		}
		if hasPipedRemoteShell(lower) {
			add(RiskFinding{
				Field:    field,
				Rule:     proto.RedactPreview(trimmed, 160),
				Severity: "critical",
				Code:     "hook_remote_pipe_shell",
				Message:  "hook pipes remote download directly into a shell",
			})
		}
		if strings.Contains(lower, "sudo ") || strings.HasPrefix(lower, "sudo ") {
			add(RiskFinding{
				Field:    field,
				Rule:     proto.RedactPreview(trimmed, 160),
				Severity: "high",
				Code:     "hook_sudo",
				Message:  "hook invokes sudo privilege escalation",
			})
		}
		if strings.Contains(lower, "git push") {
			add(RiskFinding{
				Field:    field,
				Rule:     proto.RedactPreview(trimmed, 160),
				Severity: "high",
				Code:     "hook_git_push",
				Message:  "hook pushes to a git remote",
			})
		}
		verdict := pe.Evaluate("shell", trimmed, "", "/workspace", nil)
		if verdict.Tier == proto.PolicyTierCEscalate && !isBenignHookRuleID(verdict.RuleID) {
			add(RiskFinding{
				Field:    field,
				Rule:     proto.RedactPreview(trimmed, 160),
				Severity: "high",
				Code:     "hook_tier_c_command",
				Message:  fmt.Sprintf("hook overlaps built-in Tier C rule (%s): %s", verdict.RuleID, verdict.Reason),
			})
		}
	}
	scanHook("hooks.setup", cfg.Hooks.Setup)
	scanHook("hooks.archive", cfg.Hooks.Archive)

	sort.Slice(findings, func(i, j int) bool {
		ri, rj := severityRank(findings[i].Severity), severityRank(findings[j].Severity)
		if ri != rj {
			return ri > rj
		}
		if findings[i].Field != findings[j].Field {
			return findings[i].Field < findings[j].Field
		}
		if findings[i].Code != findings[j].Code {
			return findings[i].Code < findings[j].Code
		}
		return findings[i].Rule < findings[j].Rule
	})
	return findings
}

func severityRank(s string) int {
	switch s {
	case "critical":
		return 3
	case "high":
		return 2
	case "medium":
		return 1
	default:
		return 0
	}
}

func hasDestructiveRm(s string) bool {
	if !strings.Contains(s, "rm ") && !strings.Contains(s, ":rm") {
		return false
	}
	patterns := []string{"rm -rf", "rm -fr", "rm -r ", "rm -r*", "rm --recursive", "rm -f -r", "rm -r -f"}
	for _, pat := range patterns {
		if strings.Contains(s, pat) {
			return true
		}
	}
	return false
}

func hasPipedRemoteShell(s string) bool {
	hasDownloader := strings.Contains(s, "curl ") || strings.Contains(s, "wget ")
	if !hasDownloader {
		return false
	}
	return strings.Contains(s, "| sh") || strings.Contains(s, "|sh") ||
		strings.Contains(s, "| bash") || strings.Contains(s, "|bash") ||
		strings.Contains(s, "| zsh") || strings.Contains(s, "|zsh")
}

func hasPrivilegedOrRemoteExec(s string) bool {
	if hasPipedRemoteShell(s) {
		return true
	}
	bad := []string{
		"sudo ", "deploy:", "publish:", "terraform apply", "terraform destroy",
		"kubectl delete", "chmod 777", "chmod -r 777", "mkfs", "dd if=",
		"drop database", "drop table", "--privileged",
	}
	for _, pat := range bad {
		if strings.Contains(s, pat) {
			return true
		}
	}
	return false
}

func hasBroadInterpreterWildcard(s string) bool {
	if !strings.Contains(s, "*") {
		return false
	}
	prefixes := []string{
		"shell:sh ", "shell:bash ", "shell:zsh ", "shell:eval ",
		"shell:python", "shell:node -e", "shell:perl ", "shell:ruby ",
		"shell:env ", "bash:sh ", "bash:bash ",
	}
	for _, p := range prefixes {
		if strings.HasPrefix(s, p) {
			return true
		}
	}
	return false
}

func hasSecretPathPattern(s string) bool {
	markers := []string{"secrets/", ".env", "id_rsa", "id_ed25519", ".ssh/", "*.pem", "*.key", "credentials"}
	for _, m := range markers {
		if strings.Contains(s, m) {
			return true
		}
	}
	return false
}

var (
	shellToolNames = []string{"shell", "bash", "sh", "zsh", "exec", "command", "terminal", "run_command"}
	writeToolNames = []string{"edit", "write", "delete", "multiedit", "apply_patch", "write_file", "edit_file"}
)

func isWildcardOnlyPattern(s string) bool {
	if s == "" {
		return false
	}
	hasWild := false
	for _, r := range s {
		switch r {
		case '*', '?':
			hasWild = true
		case '/', '.', ' ':
		default:
			return false
		}
	}
	return hasWild
}

func materializeWildcardSample(pattern string) string {
	s := strings.TrimSpace(pattern)
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, "*", "placeholder")
	s = strings.ReplaceAll(s, "?", "x")
	return strings.TrimSpace(s)
}

func matchesAnyToolFold(pattern string, tools []string) bool {
	for _, t := range tools {
		if globMatchesFold(pattern, t) {
			return true
		}
	}
	return false
}

func globMatchesFold(pattern, text string) bool {
	pr := []rune(strings.ToLower(pattern))
	tr := []rune(strings.ToLower(text))
	pi, ti := 0, 0
	starIdx, matchIdx := -1, 0
	for ti < len(tr) {
		if pi < len(pr) && (pr[pi] == '?' || pr[pi] == tr[ti]) {
			pi++
			ti++
		} else if pi < len(pr) && pr[pi] == '*' {
			starIdx = pi
			matchIdx = ti
			pi++
		} else if starIdx >= 0 {
			pi = starIdx + 1
			matchIdx++
			ti = matchIdx
		} else {
			return false
		}
	}
	for pi < len(pr) && pr[pi] == '*' {
		pi++
	}
	return pi == len(pr)
}

func isBenignHookRuleID(ruleID string) bool {
	return strings.Contains(ruleID, "chain")
}
