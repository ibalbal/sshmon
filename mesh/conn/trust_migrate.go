package conn

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// MigrationReport summarizes one-time legacy trust migrations executed at startup.
type MigrationReport struct {
	JSONEntriesImported int
	JSONMigrated        bool
	AliasesRewritten    int
}

type legacyJSONEntry struct {
	ScopeKey    string    `json:"scopeKey"`
	Target      string    `json:"target"`
	KeyType     string    `json:"keyType"`
	Fingerprint string    `json:"fingerprint"`
	TrustedAt   time.Time `json:"trustedAt"`
}

type legacyFingerprintPin struct {
	MatchKey    string    `json:"matchKey"`
	ScopeKey    string    `json:"scopeKey"`
	Scope       string    `json:"scope,omitempty"`
	KeyType     string    `json:"keyType"`
	Fingerprint string    `json:"fingerprint"`
	TrustedAt   time.Time `json:"trustedAt,omitempty"`
}

// MigrateLegacyJSON imports a legacy iOS known_hosts.json pin file once,
// persists fingerprint-only pins to appPath+".legacy-pins.json" (auto-promoted
// on first matching handshake), and renames legacyJSONPath to ".migrated".
func (s *FileTrustStore) MigrateLegacyJSON(legacyJSONPath string) (int, error) {
	if s == nil {
		return 0, fmt.Errorf("%w: trust store not configured", sshcore.ErrHostTrustRejected)
	}
	n, _, err := s.migrateLegacyJSON(sshcore.ExpandPath(legacyJSONPath))
	return n, err
}

func (s *FileTrustStore) migrateLegacyJSON(path string) (int, bool, error) {
	if path == "" {
		return 0, false, nil
	}
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, fmt.Errorf("read legacy known_hosts json %s: %w", path, err)
	}
	var entries []legacyJSONEntry
	if len(bytes.TrimSpace(raw)) > 0 {
		if err := json.Unmarshal(raw, &entries); err != nil {
			return 0, false, fmt.Errorf("parse legacy known_hosts json %s: %w", path, err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	imported := 0
	for _, e := range entries {
		sk, kt, fp := strings.TrimSpace(e.ScopeKey), strings.TrimSpace(e.KeyType), strings.TrimSpace(e.Fingerprint)
		if sk == "" || kt == "" || fp == "" {
			continue
		}
		mk, sc, ok := translateLegacyScopeKey(sk, strings.TrimSpace(e.Target))
		if !ok {
			continue
		}
		if prev, exists := s.legacyPins[mk]; exists && !e.TrustedAt.IsZero() && !prev.TrustedAt.IsZero() && e.TrustedAt.Before(prev.TrustedAt) {
			continue
		} else if !exists {
			imported++
		}
		s.legacyPins[mk] = legacyFingerprintPin{MatchKey: mk, ScopeKey: sk, Scope: sc, KeyType: kt, Fingerprint: fp, TrustedAt: e.TrustedAt.UTC()}
	}
	if len(s.legacyPins) > 0 {
		if err := s.saveLegacyPinsLocked(); err != nil {
			return 0, false, fmt.Errorf("persist migrated legacy pins: %w", err)
		}
	}
	if err := os.Rename(path, path+".migrated"); err != nil {
		return imported, false, fmt.Errorf("rename legacy known_hosts json %s: %w", path, err)
	}
	return imported, true, nil
}

func translateLegacyScopeKey(scopeKey, targetHint string) (string, string, bool) {
	if rest, ok := strings.CutPrefix(scopeKey, "direct:"); ok {
		if h, p, valid := splitHostPortDefault(rest, 22); valid {
			return strings.ToLower(formatKnownHostToken(h, p)), "", true
		}
	} else if rest, ok := strings.CutPrefix(scopeKey, "mesh-host-ssh:"); ok {
		if rest = strings.TrimSpace(rest); rest == "" {
			return "", "", false
		}
		if peerID, hp, hasColon := strings.Cut(rest, ":"); hasColon {
			h, p, valid := splitHostPortDefault(hp, 22)
			if strings.TrimSpace(peerID) == "" || !valid {
				return "", "", false
			}
			if cleanIP, priv := parseScopedPrivateIP(h); priv {
				sc := "jump: " + sshcore.HostSSHKnownHostAlias(peerID)
				return strings.ToLower(scopedTrustName(sc, cleanIP, p)), sc, true
			}
			return strings.ToLower(formatKnownHostToken(h, p)), "", true
		}
		return strings.ToLower(sshcore.HostSSHKnownHostAlias(rest)), "hostSSH: " + strings.ToLower(rest), true
	} else if rest, ok := strings.CutPrefix(scopeKey, "peer:"); ok {
		if peerID, hp, hasColon := strings.Cut(rest, ":"); hasColon && strings.TrimSpace(peerID) != "" {
			if h, p, valid := splitHostPortDefault(hp, 22); valid {
				th, tp, sc := TrustName(Target{Host: h, Port: p, PeerNodeID: peerID, PeerService: proto.PeerServiceSubnet})
				return strings.ToLower(formatKnownHostToken(th, tp)), sc, true
			}
		}
	} else if rest, ok := strings.CutPrefix(scopeKey, "jump:"); ok {
		if via, hp, valid := splitLegacyJumpScope(rest, targetHint); valid {
			if h, p, ok2 := splitHostPortDefault(hp, 22); ok2 {
				if cleanIP, priv := parseScopedPrivateIP(h); priv {
					sc := "jump: " + normalizeLegacyJumpVia(via)
					return strings.ToLower(scopedTrustName(sc, cleanIP, p)), sc, true
				}
				return strings.ToLower(formatKnownHostToken(h, p)), "", true
			}
		}
	}
	return "", "", false
}

func splitLegacyJumpScope(rest, targetHint string) (string, string, bool) {
	if targetHint != "" {
		if _, _, err := net.SplitHostPort(targetHint); err == nil {
			suffix := ":" + strings.ToLower(targetHint)
			if strings.HasSuffix(strings.ToLower(rest), suffix) && len(rest) > len(suffix) {
				return strings.TrimSpace(rest[:len(rest)-len(suffix)]), targetHint, true
			}
		}
	}
	lastColon := strings.LastIndexByte(rest, ':')
	if lastColon <= 0 || lastColon+1 >= len(rest) {
		return "", "", false
	}
	if p, err := strconv.Atoi(rest[lastColon+1:]); err != nil || p <= 0 || p > 65535 {
		return "", "", false
	}
	before := rest[:lastColon]
	if strings.HasSuffix(before, "]") {
		if open := strings.LastIndexByte(before, '['); open > 1 && before[open-1] == ':' {
			return strings.TrimSpace(before[:open-1]), rest[open:], true
		}
		return "", "", false
	}
	if prev := strings.LastIndexByte(before, ':'); prev > 0 {
		return strings.TrimSpace(before[:prev]), rest[prev+1:], true
	}
	return "", "", false
}

func normalizeLegacyJumpVia(via string) string {
	var hops []string
	for _, seg := range strings.Split(via, "->") {
		if seg = strings.ToLower(strings.TrimSpace(seg)); seg != "" {
			hops = append(hops, seg)
		}
	}
	return strings.Join(hops, " -> ")
}

func splitHostPortDefault(raw string, defPort int) (string, int, bool) {
	s := strings.TrimSpace(raw)
	if h, ps, err := net.SplitHostPort(s); err == nil {
		p, perr := strconv.Atoi(ps)
		return strings.TrimSpace(h), p, strings.TrimSpace(h) != "" && perr == nil && p > 0 && p <= 65535
	}
	clean := trimHostBrackets(s)
	return clean, normalizePort(defPort), clean != ""
}

func (s *FileTrustStore) legacyPinsPath() string {
	if s.appPath == "" {
		return ""
	}
	return s.appPath + ".legacy-pins.json"
}

func (s *FileTrustStore) loadLegacyPinsLocked() error {
	p := s.legacyPinsPath()
	if p == "" {
		return nil
	}
	raw, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) || (err == nil && len(bytes.TrimSpace(raw)) == 0) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read legacy pins %s: %w", p, err)
	}
	var list []legacyFingerprintPin
	if err := json.Unmarshal(raw, &list); err != nil {
		return fmt.Errorf("parse legacy pins %s: %w", p, err)
	}
	for _, item := range list {
		if item.MatchKey != "" && item.KeyType != "" && item.Fingerprint != "" {
			s.legacyPins[strings.ToLower(item.MatchKey)] = item
		}
	}
	return nil
}

func (s *FileTrustStore) saveLegacyPinsLocked() error {
	p := s.legacyPinsPath()
	if p == "" {
		return nil
	}
	if len(s.legacyPins) == 0 {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	list := make([]legacyFingerprintPin, 0, len(s.legacyPins))
	for _, v := range s.legacyPins {
		list = append(list, v)
	}
	slices.SortFunc(list, func(a, b legacyFingerprintPin) int { return cmp.Compare(a.MatchKey, b.MatchKey) })
	data, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(p, ".airtty-legacy-pins-*", append(data, '\n'))
}

func (s *FileTrustStore) checkLegacyPinLocked(host string, port int, targets []string, key ssh.PublicKey, promote bool) (TrustCheckDetail, bool, error) {
	var matched []string
	var pin legacyFingerprintPin
	for _, t := range targets {
		k := strings.ToLower(t)
		if p, ok := s.legacyPins[k]; ok {
			if len(matched) == 0 {
				pin = p
			}
			matched = append(matched, k)
		}
	}
	if len(matched) == 0 {
		return TrustCheckDetail{}, false, nil
	}
	if key.Type() != pin.KeyType || ssh.FingerprintSHA256(key) != pin.Fingerprint {
		return TrustCheckDetail{Result: TrustChanged, PreviousAlgorithm: pin.KeyType, PreviousFingerprint: pin.Fingerprint, Source: TrustSourceApp}, true, nil
	}
	if promote {
		addedAt := pin.TrustedAt.UTC().Truncate(time.Second)
		if addedAt.IsZero() {
			addedAt = s.nowUTC()
		}
		if err := s.upsertAppPinLocked(host, port, key, false, pin.Scope, addedAt); err != nil {
			return TrustCheckDetail{}, true, fmt.Errorf("%w: promote legacy pin: %w", sshcore.ErrHostTrustRejected, err)
		}
		for _, k := range matched {
			delete(s.legacyPins, k)
		}
		if err := s.saveLegacyPinsLocked(); err != nil {
			return TrustCheckDetail{}, true, fmt.Errorf("%w: persist legacy pins: %w", sshcore.ErrHostTrustRejected, err)
		}
	}
	return TrustCheckDetail{Result: TrustKnown, Source: TrustSourceApp}, true, nil
}

func (s *FileTrustStore) removeLegacyPinsLocked(targets []string) int {
	removed := 0
	for _, t := range targets {
		k := strings.ToLower(t)
		if _, ok := s.legacyPins[k]; ok {
			delete(s.legacyPins, k)
			removed++
		}
	}
	return removed
}

// LegacySSHMonAlias mirrors SSHConnectionConfiguration.hostKeyAlias in Swift.
func LegacySSHMonAlias(t Target) string {
	var parts []string
	if t.PeerNodeID != "" {
		prefix := "peer:"
		if t.PeerService == proto.PeerServiceHostSSH {
			prefix = "mesh-host-ssh:"
		}
		parts = append(parts, prefix+t.PeerNodeID)
	}
	if len(t.JumpChain) > 0 {
		ids := make([]string, len(t.JumpChain))
		for i, hop := range t.JumpChain {
			ids[i] = hop.ID
		}
		parts = append(parts, "jumps:"+strings.Join(ids, "->"))
	} else if strings.HasPrefix(t.ServerID, "jump:") {
		parts = append(parts, "jump")
	}
	if len(parts) == 0 {
		return ""
	}
	parts = append(parts, t.ServerID, t.Host, strconv.Itoa(normalizePort(t.Port)))
	return fmt.Sprintf("sshmon-%x", sha256.Sum256([]byte(strings.Join(parts, "\x00"))))
}

// MigrateLegacySSHMonAliases losslessly rewrites matching sshmon-<64hex> tokens
// in appPath to TrustName(t), preserving keys, comments, and policy lines.
func (s *FileTrustStore) MigrateLegacySSHMonAliases(targets []Target) (int, error) {
	if s == nil || s.appPath == "" || len(targets) == 0 {
		return 0, nil
	}
	type replacement struct{ token, scope string }
	reps := make(map[string]replacement, len(targets)*2)
	for _, t := range targets {
		alias := LegacySSHMonAlias(t)
		th, tp, sc := TrustName(t)
		if alias == "" || th == "" {
			continue
		}
		rep, low := replacement{formatKnownHostToken(th, tp), sanitizeScope(sc)}, strings.ToLower(alias)
		reps[low], reps[fmt.Sprintf("[%s]:%d", low, normalizePort(t.Port))] = rep, rep
	}
	if len(reps) == 0 {
		return 0, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	raw, err := os.ReadFile(s.appPath)
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	oldMeta := make(map[string]trustMeta)
	var lines []string
	sc := newLineScanner(raw)
	for sc.Scan() {
		line := sc.Text()
		if tok, m, ok := parseMetaLine(strings.TrimSpace(line)); ok {
			oldMeta[strings.ToLower(tok)] = m
		}
		lines = append(lines, line)
	}
	if err := sc.Err(); err != nil {
		return 0, err
	}

	rewritten, dropMeta, newMeta, now := 0, map[string]bool{}, map[string]string{}, s.nowUTC()
	var body []string
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		hostsField, _, ok := splitKeyLine(trimmed)
		if !ok {
			body = append(body, line)
			continue
		}
		seen, outToks, changed := map[string]bool{}, []string{}, false
		var pending []string
		for _, tok := range strings.Split(hostsField, ",") {
			if strings.HasPrefix(tok, "|1|") || strings.HasPrefix(tok, "!") {
				outToks = append(outToks, tok)
				continue
			}
			low := strings.ToLower(tok)
			if rep, match := reps[low]; match && !strings.EqualFold(tok, rep.token) {
				changed, rewritten, dropMeta[low] = true, rewritten+1, true
				newLow := strings.ToLower(rep.token)
				if !seen[newLow] {
					seen[newLow] = true
					outToks = append(outToks, rep.token)
				}
				if rep.scope != "" && newMeta[newLow] == "" {
					ts := now
					if m := oldMeta[low]; !m.addedAt.IsZero() {
						ts = m.addedAt
					}
					newMeta[newLow] = formatMetaLine(rep.token, ts, rep.scope)
					dropMeta[newLow] = true
					pending = append(pending, newMeta[newLow])
				}
			} else if !seen[low] {
				seen[low] = true
				outToks = append(outToks, tok)
			}
		}
		if changed {
			body = append(body, append(pending, strings.Join(outToks, ",")+trimmed[len(hostsField):])...)
		} else {
			body = append(body, line)
		}
	}
	if rewritten == 0 {
		return 0, nil
	}
	final := make([]string, 0, len(body))
	emitted := map[string]bool{}
	for _, line := range body {
		if tok, _, ok := parseMetaLine(strings.TrimSpace(line)); ok {
			if low := strings.ToLower(tok); dropMeta[low] {
				if line != newMeta[low] || emitted[low] {
					continue
				}
				emitted[low] = true
			}
		}
		final = append(final, line)
	}
	return rewritten, writeKnownHosts(s.appPath, final)
}
