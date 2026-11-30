package sshcore

import (
	"bufio"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"net"
	"os"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type knownHostAddr string

func (a knownHostAddr) Network() string { return "tcp" }
func (a knownHostAddr) String() string  { return string(a) }

// CheckKnownHostsFile checks whether key is trusted or changed for host:port in filePath
// without touching ~/.ssh/known_hosts or spawning any external binary.
func CheckKnownHostsFile(filePath, host string, port int, remote net.Addr, key ssh.PublicKey) (matched bool, changed bool) {
	p := ExpandPath(filePath)
	if p == "" || key == nil {
		return false, false
	}
	st, err := os.Stat(p)
	if err != nil || st.IsDir() {
		return false, false
	}
	hostPort := net.JoinHostPort(strings.TrimSpace(host), strconv.Itoa(normalizePort(port)))
	if remote == nil {
		remote = knownHostAddr(hostPort)
	} else if _, _, serr := net.SplitHostPort(remote.String()); serr != nil {
		remote = knownHostAddr(hostPort)
	}

	knownHostsMu.Lock()
	cb, cbErr := knownhosts.New(p)
	knownHostsMu.Unlock()
	if cbErr != nil {
		return false, false
	}
	checkErr := cb(hostPort, remote, key)
	if checkErr == nil {
		return true, false
	}
	var keyErr *knownhosts.KeyError
	if errors.As(checkErr, &keyErr) && len(keyErr.Want) > 0 {
		return false, true
	}
	return false, false
}

// UpsertKnownHostLine persists key for host:port into filePath in OpenSSH known_hosts format.
func UpsertKnownHostLine(filePath, host string, port int, key ssh.PublicKey, replaceExisting bool) error {
	p := ExpandPath(filePath)
	if p == "" || key == nil {
		return nil
	}
	hostPort := net.JoinHostPort(strings.TrimSpace(host), strconv.Itoa(normalizePort(port)))
	return upsertKnownHostLine(p, hostPort, key, replaceExisting)
}

// RemoveKnownHost removes all entries matching host:port (both plain and OpenSSH |1| hashed)
// from an OpenSSH known_hosts file in pure Go with zero external subprocesses.
func RemoveKnownHost(filePath, host string, port int) (int, error) {
	p := ExpandPath(filePath)
	h := strings.TrimSpace(host)
	if p == "" || h == "" {
		return 0, nil
	}
	port = normalizePort(port)
	hostPort := net.JoinHostPort(h, strconv.Itoa(port))
	targets := knownHostMatchTargets(h, port, hostPort)

	knownHostsMu.Lock()
	defer knownHostsMu.Unlock()

	raw, err := os.ReadFile(p)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return 0, nil
		}
		return 0, err
	}

	var kept []string
	removed := 0
	sc := bufio.NewScanner(strings.NewReader(string(raw)))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			kept = append(kept, line)
			continue
		}

		// Preserve leading @marker (e.g. @cert-authority / @revoked) if present.
		marker := ""
		rest := trimmed
		if strings.HasPrefix(rest, "@") {
			sp := strings.IndexAny(rest, " \t")
			if sp <= 0 {
				kept = append(kept, line)
				continue
			}
			marker = rest[:sp]
			rest = strings.TrimSpace(rest[sp:])
		}

		sp := strings.IndexAny(rest, " \t")
		if sp <= 0 {
			kept = append(kept, line)
			continue
		}
		hostsField := rest[:sp]
		tail := rest[sp:]

		tokens := strings.Split(hostsField, ",")
		var remain []string
		lineRemoved := 0
		for _, tok := range tokens {
			t := strings.TrimSpace(tok)
			if t == "" {
				continue
			}
			if knownHostTokenMatchesAny(t, targets) {
				lineRemoved++
				continue
			}
			remain = append(remain, t)
		}
		if lineRemoved == 0 {
			kept = append(kept, line)
			continue
		}
		removed += lineRemoved
		if len(remain) > 0 {
			if marker != "" {
				kept = append(kept, marker+" "+strings.Join(remain, ",")+tail)
			} else {
				kept = append(kept, strings.Join(remain, ",")+tail)
			}
		}
	}
	if err := sc.Err(); err != nil {
		return 0, err
	}
	if removed == 0 {
		return 0, nil
	}

	content := ""
	if len(kept) > 0 {
		content = strings.Join(kept, "\n") + "\n"
	}
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o600); err != nil {
		return 0, err
	}
	if err := os.Chmod(tmp, 0o600); err != nil {
		_ = os.Remove(tmp)
		return 0, err
	}
	if err := os.Rename(tmp, p); err != nil {
		_ = os.Remove(tmp)
		return 0, err
	}
	return removed, nil
}

func knownHostMatchTargets(host string, port int, hostPort string) []string {
	seen := make(map[string]bool)
	var out []string
	add := func(s string) {
		s = strings.TrimSpace(s)
		if s == "" {
			return
		}
		lower := strings.ToLower(s)
		if !seen[lower] {
			seen[lower] = true
			out = append(out, s)
		}
	}
	add(knownhosts.Normalize(hostPort))
	if port == 22 {
		add(host)
		add("[" + host + "]:22")
	} else {
		add("[" + host + "]:" + strconv.Itoa(port))
	}
	lowerHost := strings.ToLower(strings.TrimSpace(host))
	if strings.HasPrefix(lowerHost, "mesh-host-ssh:") {
		alias := HostSSHKnownHostAlias(strings.TrimPrefix(lowerHost, "mesh-host-ssh:"))
		add(alias)
		add("[" + alias + "]:22")
	} else if strings.HasPrefix(lowerHost, "mesh-host-ssh-") {
		add(lowerHost)
		add("[" + lowerHost + "]:22")
	}
	return out
}

func knownHostTokenMatchesAny(token string, targets []string) bool {
	if strings.HasPrefix(token, "|1|") {
		for _, target := range targets {
			if matchHashedKnownHost(token, target) || matchHashedKnownHost(token, strings.ToLower(target)) {
				return true
			}
		}
		return false
	}
	for _, target := range targets {
		if strings.EqualFold(token, target) {
			return true
		}
	}
	return false
}

func matchHashedKnownHost(hashedToken, hostname string) bool {
	parts := strings.Split(hashedToken, "|")
	// Format: "|1|<base64-salt>|<base64-hmac>" -> ["", "1", salt, digest]
	if len(parts) != 4 || parts[0] != "" || parts[1] != "1" {
		return false
	}
	salt, err := base64.StdEncoding.DecodeString(parts[2])
	if err != nil || len(salt) == 0 {
		return false
	}
	expected, err := base64.StdEncoding.DecodeString(parts[3])
	if err != nil || len(expected) == 0 {
		return false
	}
	mac := hmac.New(sha1.New, salt)
	_, _ = mac.Write([]byte(hostname))
	return hmac.Equal(mac.Sum(nil), expected)
}
