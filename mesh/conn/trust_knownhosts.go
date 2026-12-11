package conn

import (
	"bufio"
	"bytes"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/sshcore"
)

func checkScopedBytes(raw []byte, label string, targets []string, key ssh.PublicKey, source TrustSource) (TrustCheckDetail, error) {
	byType := make(map[string]ssh.PublicKey)
	var first ssh.PublicKey
	sc := newLineScanner(raw)
	for sc.Scan() {
		hostsField, keyField, ok := splitKeyLine(strings.TrimSpace(sc.Text()))
		if !ok || !hostListMatches(hostsField, func(token string) bool {
			return tokenMatchesPlain(token, targets) || tokenMatchesHashed(token, targets)
		}) {
			continue
		}
		pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(keyField))
		if err != nil {
			return TrustCheckDetail{}, fmt.Errorf("%w: parse known_hosts %s: %w", sshcore.ErrHostTrustRejected, label, err)
		}
		if _, exists := byType[pub.Type()]; !exists {
			byType[pub.Type()] = pub
			if first == nil {
				first = pub
			}
		}
	}
	if err := sc.Err(); err != nil {
		return TrustCheckDetail{}, fmt.Errorf("%w: scan known_hosts %s: %w", sshcore.ErrHostTrustRejected, label, err)
	}
	if len(byType) == 0 {
		return TrustCheckDetail{Result: TrustUnknown}, nil
	}
	if existing, ok := byType[key.Type()]; ok && bytes.Equal(existing.Marshal(), key.Marshal()) {
		return TrustCheckDetail{Result: TrustKnown, Source: source}, nil
	}
	return TrustCheckDetail{Result: TrustChanged, PreviousAlgorithm: first.Type(), PreviousFingerprint: ssh.FingerprintSHA256(first), Source: source}, nil
}

func isScopedHost(h string) bool {
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(h)), scopedHostPrefix)
}

func parseScopedHostPort(token string) (string, int, bool) {
	tok := strings.TrimSpace(token)
	if strings.HasPrefix(tok, "[") {
		if inner, ps, err := net.SplitHostPort(tok); err == nil && isScopedHost(inner) {
			if c, ep, ok := parseScopedHostPort(inner); ok {
				return c, ep, true
			}
			if p, err := strconv.Atoi(ps); err == nil && p > 0 && p <= 65535 {
				return inner, p, true
			}
		}
		return tok, 22, false
	}
	if !isScopedHost(tok) {
		return tok, 22, false
	}
	if _, inner, ok := strings.Cut(tok[len(scopedHostPrefix):], "-"); ok && inner != "" {
		if _, ps, err := net.SplitHostPort(inner); err == nil {
			if p, err := strconv.Atoi(ps); err == nil && p > 0 && p <= 65535 {
				return tok, p, true
			}
		}
	}
	return tok, 22, false
}

func formatKnownHostToken(host string, port int) string {
	h := strings.TrimSpace(host)
	if canonical, _, ok := parseScopedHostPort(h); ok {
		return canonical
	}
	clean, p := trimHostBrackets(h), normalizePort(port)
	if p == 22 {
		return clean
	}
	return fmt.Sprintf("[%s]:%d", clean, p)
}

func formatAuthorizedKey(key ssh.PublicKey) string {
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(key)))
}

func parseKnownHostToken(token string) (string, int, bool) {
	tok := strings.TrimSpace(token)
	if strings.HasPrefix(tok, "|1|") {
		return hashedHostLabel, 22, true
	}
	if scoped, p, ok := parseScopedHostPort(tok); ok {
		return scoped, p, false
	}
	if h, ps, err := net.SplitHostPort(tok); err == nil {
		if p, err := strconv.Atoi(ps); err == nil && p > 0 && p <= 65535 {
			return h, p, false
		}
	}
	return trimHostBrackets(tok), 22, false
}

func knownHostQueryAddr(host string, port int) (string, bool) {
	h, p := strings.TrimSpace(host), normalizePort(port)
	if canonical, _, ok := parseScopedHostPort(h); ok {
		_, _, err := net.SplitHostPort(canonical)
		return canonical, err != nil
	}
	if id, ok := strings.CutPrefix(strings.ToLower(h), "mesh-host-ssh:"); ok {
		h, p = sshcore.HostSSHKnownHostAlias(id), 22
	}
	return net.JoinHostPort(trimHostBrackets(h), strconv.Itoa(p)), false
}

func knownHostMatchTargets(host string, port int) []string {
	seen, out := map[string]bool{}, []string{}
	add := func(s string) {
		if s = strings.TrimSpace(s); s != "" && !seen[strings.ToLower(s)] {
			seen[strings.ToLower(s)] = true
			out = append(out, s)
		}
	}
	h, p := strings.TrimSpace(host), normalizePort(port)
	if c, ep, ok := parseScopedHostPort(h); ok {
		add(c)
		add(fmt.Sprintf("[%s]:%d", c, ep))
		return out
	}
	clean := trimHostBrackets(h)
	add(knownhosts.Normalize(net.JoinHostPort(clean, strconv.Itoa(p))))
	add(fmt.Sprintf("[%s]:%d", clean, p))
	if p == 22 {
		add(clean)
		if strings.Contains(clean, ":") {
			add("[" + clean + "]")
		}
	}
	low := strings.ToLower(clean)
	if id, ok := strings.CutPrefix(low, "mesh-host-ssh:"); ok {
		alias := sshcore.HostSSHKnownHostAlias(id)
		add(alias)
		add("[" + alias + "]:22")
		add("mesh-host-ssh:" + id)
	} else if id, ok := strings.CutPrefix(low, "mesh-host-ssh-"); ok {
		add(low)
		add("[" + low + "]:22")
		add("mesh-host-ssh:" + id)
	}
	return out
}

func splitKeyLine(trimmed string) (string, string, bool) {
	if trimmed == "" || trimmed[0] == '#' || trimmed[0] == '@' {
		return "", "", false
	}
	if sep := strings.IndexAny(trimmed, " \t"); sep > 0 {
		return trimmed[:sep], strings.TrimSpace(trimmed[sep:]), true
	}
	return "", "", false
}

func hostListMatches(hostsField string, matches func(string) bool) bool {
	matched := false
	for _, tok := range strings.Split(hostsField, ",") {
		bare, neg := strings.CutPrefix(tok, "!")
		if bare != "" && matches(bare) {
			if neg {
				return false
			}
			matched = true
		}
	}
	return matched
}

// KnownHostsFiles returns the files OpenSSH may use for a canonical trust name.
// An App entry takes precedence even before the peer presents its key.
func (s *FileTrustStore) KnownHostsFiles(host string, port int) ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	files := []string{s.appPath}
	raw, _, err := s.readAppRawLocked()
	if err != nil {
		return nil, fmt.Errorf("%w: read known_hosts %s: %w", sshcore.ErrHostTrustRejected, s.appPath, err)
	}
	name := strings.ToLower(formatKnownHostToken(host, port))
	scanner := newLineScanner(raw)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if sep := strings.IndexAny(line, " \t"); sep >= 0 && (line[:sep] == "@cert-authority" || line[:sep] == "@revoked") {
			line = strings.TrimSpace(line[sep:])
		}
		hosts, _, ok := splitKeyLine(line)
		if ok && hostListMatches(hosts, func(token string) bool { return openSSHHostPatternMatches(token, name) }) {
			return files, nil
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("%w: scan known_hosts %s: %w", sshcore.ErrHostTrustRejected, s.appPath, err)
	}
	if s.userPath != "" {
		files = append(files, s.userPath)
	}
	return files, nil
}

var knownHostPatternLiterals = strings.NewReplacer("\\", "\\\\", "[", "\\[")

func openSSHHostPatternMatches(token, name string) bool {
	if strings.HasPrefix(token, "|1|") {
		return matchHashedKnownHost(token, name)
	}
	// OpenSSH recognizes * and ?, with brackets literal in [host]:port.
	match, _ := path.Match(knownHostPatternLiterals.Replace(strings.ToLower(token)), name)
	return match
}

func tokenMatchesPlain(tok string, targets []string) bool {
	return !strings.HasPrefix(tok, "|1|") && slices.ContainsFunc(targets, func(t string) bool { return strings.EqualFold(tok, t) })
}

func tokenMatchesHashed(tok string, targets []string) bool {
	return strings.HasPrefix(tok, "|1|") && slices.ContainsFunc(targets, func(t string) bool {
		return matchHashedKnownHost(tok, t) || matchHashedKnownHost(tok, strings.ToLower(t))
	})
}

func matchHashedKnownHost(hashedToken, hostname string) bool {
	parts := strings.Split(hashedToken, "|")
	if len(parts) != 4 || parts[0] != "" || parts[1] != "1" {
		return false
	}
	salt, err1 := base64.StdEncoding.DecodeString(parts[2])
	expected, err2 := base64.StdEncoding.DecodeString(parts[3])
	if err1 != nil || err2 != nil || len(salt) == 0 || len(expected) == 0 {
		return false
	}
	mac := hmac.New(sha1.New, salt)
	_, _ = mac.Write([]byte(hostname))
	return hmac.Equal(mac.Sum(nil), expected)
}

func removePlainKnownHostPins(raw []byte, pinTargets, metaTargets []string) ([]string, int, error) {
	var kept []string
	removed := 0
	sc := newLineScanner(raw)
	for sc.Scan() {
		line := sc.Text()
		trimmed := strings.TrimSpace(line)
		if len(metaTargets) > 0 {
			if tok, _, ok := parseMetaLine(trimmed); ok && tokenMatchesPlain(tok, metaTargets) {
				continue
			}
		}
		hostsField, _, ok := splitKeyLine(trimmed)
		if !ok || len(pinTargets) == 0 {
			kept = append(kept, line)
			continue
		}
		var rem []string
		n := 0
		for _, tok := range strings.Split(hostsField, ",") {
			if tokenMatchesPlain(tok, pinTargets) {
				n++
			} else {
				rem = append(rem, tok)
			}
		}
		removed += n
		if n == 0 {
			kept = append(kept, line)
		} else if len(rem) > 0 {
			kept = append(kept, strings.Join(rem, ",")+trimmed[len(hostsField):])
		}
	}
	return kept, removed, sc.Err()
}

func fileHasTokenMatch(path string, targets []string) (bool, bool, error) {
	if path == "" || len(targets) == 0 {
		return false, false, nil
	}
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, false, nil
	}
	if err != nil {
		return false, false, err
	}
	h, p := bytesHasTokenMatch(raw, targets)
	return h, p, nil
}

func bytesHasTokenMatch(raw []byte, targets []string) (hashed, plain bool) {
	for sc := newLineScanner(raw); sc.Scan(); {
		if hf, _, ok := splitKeyLine(strings.TrimSpace(sc.Text())); ok {
			for _, tok := range strings.Split(hf, ",") {
				if tok = strings.TrimSpace(tok); tok == "" || tok[0] == '!' {
					continue
				}
				hashed = hashed || tokenMatchesHashed(tok, targets)
				plain = plain || tokenMatchesPlain(tok, targets)
			}
		}
	}
	return hashed, plain
}

func listKnownHostsFile(path string, source TrustSource) ([]TrustEntry, error) {
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("%w: stat known_hosts %s: %w", sshcore.ErrHostTrustRejected, path, err)
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%w: known_hosts must be a regular file: %s", sshcore.ErrHostTrustRejected, path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("%w: read known_hosts %s: %w", sshcore.ErrHostTrustRejected, path, err)
	}
	return listKnownHostsBytes(raw, path, info.ModTime().UTC(), source)
}

func listKnownHostsBytes(raw []byte, label string, fallback time.Time, source TrustSource) ([]TrustEntry, error) {
	meta := map[string]trustMeta{}
	var keyLines []string
	sc := newLineScanner(raw)
	for sc.Scan() {
		tr := strings.TrimSpace(sc.Text())
		if tr == "" || tr[0] == '@' {
			continue
		}
		if tr[0] == '#' {
			if tok, m, ok := parseMetaLine(tr); ok {
				meta[strings.ToLower(tok)] = m
			}
			continue
		}
		keyLines = append(keyLines, tr)
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("%w: scan known_hosts %s: %w", sshcore.ErrHostTrustRejected, label, err)
	}
	var out []TrustEntry
	for _, line := range keyLines {
		hf, kf, ok := splitKeyLine(line)
		if !ok {
			return nil, fmt.Errorf("%w: malformed known_hosts line in %s", sshcore.ErrHostTrustRejected, label)
		}
		pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(kf))
		if err != nil {
			return nil, fmt.Errorf("%w: parse known_hosts %s: %w", sshcore.ErrHostTrustRejected, label, err)
		}
		pubText, algo, fp := formatAuthorizedKey(pub), pub.Type(), ssh.FingerprintSHA256(pub)
		for _, tok := range strings.Split(hf, ",") {
			if tok = strings.TrimSpace(tok); tok == "" || tok[0] == '!' {
				continue
			}
			h, p, hashed := parseKnownHostToken(tok)
			name := trustEntryName(tok, h, p, hashed)
			e := TrustEntry{ID: trustEntryID(source, name, algo, pubText), Host: h, Port: p, Algorithm: algo, FingerprintSHA256: fp, PublicKey: pubText, Source: source, AddedAt: fallback, Hashed: hashed}
			if !hashed {
				if m, ok := meta[strings.ToLower(tok)]; ok {
					e.AddedAt, e.Scope = m.addedAt, m.scope
				} else if m, ok := meta[strings.ToLower(formatKnownHostToken(h, p))]; ok {
					e.AddedAt, e.Scope = m.addedAt, m.scope
				}
			}
			out = append(out, e)
		}
	}
	return out, nil
}

func parseMetaLine(trimmed string) (string, trustMeta, bool) {
	rest, ok := strings.CutPrefix(trimmed, airttyMetaPrefix)
	if !ok {
		return "", trustMeta{}, false
	}
	tok, tail, ok := strings.Cut(strings.TrimSpace(rest), " ")
	if !ok || tok == "" {
		return "", trustMeta{}, false
	}
	tsStr, scope, _ := strings.Cut(strings.TrimSpace(tail), " ")
	ts, err := time.Parse(time.RFC3339, tsStr)
	if err != nil {
		if ts, err = time.Parse(time.RFC3339Nano, tsStr); err != nil {
			return "", trustMeta{}, false
		}
	}
	return tok, trustMeta{addedAt: ts.UTC(), scope: strings.TrimSpace(scope)}, true
}

func formatMetaLine(token string, addedAt time.Time, scope string) string {
	line := airttyMetaPrefix + token + " " + addedAt.UTC().Format(time.RFC3339)
	if scope != "" {
		return line + " " + scope
	}
	return line
}

func sanitizeScope(scope string) string {
	return strings.TrimSpace(strings.ReplaceAll(strings.ReplaceAll(scope, "\r", " "), "\n", " "))
}

func newLineScanner(raw []byte) *bufio.Scanner {
	sc := bufio.NewScanner(bytes.NewReader(raw))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	return sc
}

func joinKnownHostLines(lines []string) []byte {
	if len(lines) == 0 {
		return nil
	}
	return []byte(strings.Join(lines, "\n") + "\n")
}

func writeKnownHosts(path string, lines []string) error {
	return writeFileAtomic(path, ".airtty-known-hosts-*", joinKnownHostLines(lines))
}

func writeFileAtomic(path, pattern string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, pattern)
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer os.Remove(name)
	if err := errors.Join(tmp.Chmod(0o600), func() error { _, e := tmp.Write(data); return e }(), tmp.Close()); err != nil {
		return err
	}
	return os.Rename(name, path)
}
