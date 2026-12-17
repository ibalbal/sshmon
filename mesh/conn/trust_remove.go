package conn

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

func trustEntryName(token, host string, port int, hashed bool) string {
	if hashed {
		return token
	}
	return formatKnownHostToken(host, port)
}

func trustEntryID(source TrustSource, name, algorithm, publicKey string) string {
	sum := sha256.Sum256([]byte(string(source) + "\x00" + name + "\x00" + algorithm + "\x00" + publicKey))
	return hex.EncodeToString(sum[:8])
}

// Remove deletes the listed app-owned pin, including any duplicate copies of the same pin.
func (s *FileTrustStore) Remove(id string) (TrustEntry, error) {
	s.mu.Lock()
	entry, err := s.removeLocked(id)
	var change TrustRevisionChange
	var observer func(TrustRevisionChange)
	if err == nil && entry.ID != "" {
		change, observer = s.advanceRevisionLocked(entry.Host, entry.Port, nil)
	}
	s.mu.Unlock()
	notifyTrustChange(change, observer)
	return entry, err
}

func (s *FileTrustStore) removeLocked(id string) (TrustEntry, error) {

	raw, _, err := s.readAppRawLocked()
	if err != nil {
		return TrustEntry{}, err
	}
	lines, entry, err := removeKnownHostID(raw, id)
	if err != nil {
		return TrustEntry{}, err
	}
	if entry.ID != "" {
		if s.appPath == "" {
			s.memRaw = joinKnownHostLines(lines)
		} else if err := writeKnownHosts(s.appPath, lines); err != nil {
			return TrustEntry{}, err
		}
		return entry, nil
	}
	if s.userPath != "" {
		entries, err := listKnownHostsFile(s.userPath, TrustSourceUser)
		if err != nil {
			return TrustEntry{}, err
		}
		for _, entry := range entries {
			if entry.ID == id {
				return TrustEntry{}, ErrTrustReadOnly
			}
		}
	}
	return TrustEntry{}, APIError{Code: ErrCodeInvalidRequest, Message: "条目不存在"}
}

func removeKnownHostID(raw []byte, id string) ([]string, TrustEntry, error) {
	var lines []string
	var removed TrustEntry
	var removedName string
	remainingNames := make(map[string]bool)
	scanner := newLineScanner(raw)
	for scanner.Scan() {
		line := scanner.Text()
		trimmed := strings.TrimSpace(line)
		hosts, key, ok := splitKeyLine(trimmed)
		if !ok {
			lines = append(lines, line)
			continue
		}
		pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(key))
		if err != nil {
			return nil, TrustEntry{}, fmt.Errorf("%w: parse app known_hosts: %w", sshcore.ErrHostTrustRejected, err)
		}
		publicKey := formatAuthorizedKey(pub)
		tokens := strings.Split(hosts, ",")
		kept := make([]string, 0, len(tokens))
		for _, token := range tokens {
			if token == "" || token[0] == '!' {
				kept = append(kept, token)
				continue
			}
			host, port, hashed := parseKnownHostToken(token)
			name := trustEntryName(token, host, port, hashed)
			if trustEntryID(TrustSourceApp, name, pub.Type(), publicKey) != id {
				kept = append(kept, token)
				remainingNames[strings.ToLower(name)] = true
				continue
			}
			if hashed {
				return nil, TrustEntry{}, ErrTrustHashed
			}
			removed = TrustEntry{ID: id, Host: host, Port: port, Source: TrustSourceApp}
			removedName = strings.ToLower(name)
		}
		if len(kept) == len(tokens) {
			lines = append(lines, line)
		} else if len(kept) > 0 {
			lines = append(lines, strings.Join(kept, ",")+trimmed[len(hosts):])
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, TrustEntry{}, err
	}
	if removed.ID != "" && !remainingNames[removedName] {
		filtered := lines[:0]
		for _, line := range lines {
			if token, _, ok := parseMetaLine(strings.TrimSpace(line)); ok {
				host, port, hashed := parseKnownHostToken(token)
				if strings.EqualFold(removedName, trustEntryName(token, host, port, hashed)) {
					continue
				}
			}
			filtered = append(filtered, line)
		}
		lines = filtered
	}
	return lines, removed, nil
}
