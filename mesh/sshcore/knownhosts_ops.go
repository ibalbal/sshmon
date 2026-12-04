package sshcore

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
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type knownHostAddr string

func (a knownHostAddr) Network() string { return "tcp" }
func (a knownHostAddr) String() string  { return string(a) }

// VerifyKnownHost checks the configured trust files. Only missing files or an
// unknown key allow first-use trust. File, revocation, and certificate errors
// are deliberate trust failures and must never reach a confirmation prompt.
func VerifyKnownHost(host string, port int, remote net.Addr, key ssh.PublicKey, paths ...string) error {
	hostPort := net.JoinHostPort(strings.TrimSpace(host), strconv.Itoa(normalizePort(port)))
	knownHostsMu.Lock()
	defer knownHostsMu.Unlock()
	return verifyKnownHostLocked(hostPort, remote, key, paths)
}

func verifyKnownHostLocked(hostPort string, remote net.Addr, key ssh.PublicKey, paths []string) error {
	if key == nil {
		return fmt.Errorf("%w: missing server public key", ErrHostTrustRejected)
	}

	var files []string
	for _, path := range paths {
		path = ExpandPath(path)
		if path == "" {
			continue
		}
		info, err := os.Stat(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return fmt.Errorf("%w: read known_hosts %s: %w", ErrHostTrustRejected, path, err)
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w: known_hosts must be a regular file: %s", ErrHostTrustRejected, path)
		}
		files = append(files, path)
	}

	verify, err := knownhosts.New(files...)
	if err != nil {
		return fmt.Errorf("%w: load known_hosts: %w", ErrHostTrustRejected, err)
	}
	if remote == nil {
		remote = knownHostAddr(hostPort)
	} else if _, _, err := net.SplitHostPort(remote.String()); err != nil {
		remote = knownHostAddr(hostPort)
	}
	if cert, ok := key.(*ssh.Certificate); ok {
		// Check the keys as well as the certificate itself. The dependency's
		// certificate revocation callback only checks the certificate blob.
		for _, certKey := range []ssh.PublicKey{cert.Key, cert.SignatureKey} {
			var revoked *knownhosts.RevokedError
			if err := verify(hostPort, remote, certKey); errors.As(err, &revoked) {
				return fmt.Errorf("%w: %w", ErrHostTrustRejected, err)
			}
		}
	}
	err = verify(hostPort, remote, key)
	if err == nil {
		return nil
	}
	var keyErr *knownhosts.KeyError
	if errors.As(err, &keyErr) {
		if len(keyErr.Want) > 0 {
			return ErrHostKeyChanged
		}
		return ErrHostKeyUnknown
	}
	return fmt.Errorf("%w: %w", ErrHostTrustRejected, err)
}

// AcceptKnownHost persists a user-approved pin in primaryPath after verifying
// that the current trust policy still permits it. A first-use approval cannot
// replace a pin recorded by another connection while the prompt was open.
func AcceptKnownHost(host string, port int, remote net.Addr, key ssh.PublicKey, allowChanged bool, primaryPath string, otherPaths ...string) error {
	port = normalizePort(port)
	host = strings.TrimSpace(host)
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	primaryPath = ExpandPath(primaryPath)

	knownHostsMu.Lock()
	defer knownHostsMu.Unlock()
	err := verifyKnownHostLocked(hostPort, remote, key, append([]string{primaryPath}, otherPaths...))
	if err == nil {
		return nil
	}
	changed := errors.Is(err, ErrHostKeyChanged)
	if !errors.Is(err, ErrHostKeyUnknown) && !(changed && allowChanged) {
		return err
	}
	if primaryPath == "" {
		return nil
	}
	if err := upsertKnownHostLineLocked(primaryPath, host, port, key, changed); err != nil {
		return fmt.Errorf("%w: persist known_hosts %s: %w", ErrHostTrustRejected, primaryPath, err)
	}
	return nil
}

func upsertKnownHostLineLocked(path, host string, port int, key ssh.PublicKey, replaceExisting bool) error {
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	raw, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}

	var targets []string
	if replaceExisting {
		targets = knownHostMatchTargets(host, port, hostPort)
	}
	kept, _, err := removeKnownHostPins(raw, targets)
	if err != nil {
		return err
	}
	kept = append(kept, knownhosts.Line([]string{hostPort}, key))
	return writeKnownHosts(path, kept)
}

// RemoveKnownHost removes ordinary pins matching host:port from a known_hosts
// file, including hashed pins. Host certificate authorities and revocations
// are policy records, so a host trust reset leaves them intact.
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
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}

	kept, removed, err := removeKnownHostPins(raw, targets)
	if err != nil || removed == 0 {
		return 0, err
	}
	if err := writeKnownHosts(p, kept); err != nil {
		return 0, err
	}
	return removed, nil
}

func removeKnownHostPins(raw []byte, targets []string) ([]string, int, error) {
	var kept []string
	removed := 0
	sc := bufio.NewScanner(bytes.NewReader(raw))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		line, count := removeKnownHostLinePins(sc.Text(), targets)
		removed += count
		if count == 0 || line != "" {
			kept = append(kept, line)
		}
	}
	return kept, removed, sc.Err()
}

func removeKnownHostLinePins(line string, targets []string) (string, int) {
	trimmed := strings.TrimSpace(line)
	if len(targets) == 0 || trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "@") {
		return line, 0
	}
	sep := strings.IndexAny(trimmed, " \t")
	if sep <= 0 {
		return line, 0
	}

	var kept []string
	removed := 0
	for _, token := range strings.Split(trimmed[:sep], ",") {
		if knownHostTokenMatchesAny(token, targets) {
			removed++
		} else {
			kept = append(kept, token)
		}
	}
	if removed == 0 {
		return line, 0
	}
	if len(kept) == 0 {
		return "", removed
	}
	return strings.Join(kept, ",") + trimmed[sep:], removed
}

func writeKnownHosts(path string, lines []string) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".sshmon-known-hosts-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	content := strings.Join(lines, "\n")
	if len(lines) > 0 {
		content += "\n"
	}
	_, writeErr := tmp.WriteString(content)
	if err := errors.Join(writeErr, tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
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
