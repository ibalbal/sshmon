package aiops

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	// SoulFileName and MemoryFileName are the ONLY flat files permitted inside a MemoryStore.
	SoulFileName   = "SOUL.md"
	MemoryFileName = "MEMORY.md"

	// MaxMemoryFileBytes caps SOUL.md and MEMORY.md at 64 KiB each.
	MaxMemoryFileBytes = 64 * 1024
)

var (
	ErrSymlinkForbidden  = errors.New("symlink is forbidden for AIOps storage")
	ErrInvalidMemoryPath = errors.New("invalid AIOps memory file path")
	ErrMemoryTooLarge    = errors.New("AIOps memory file exceeds 64 KiB limit")
)

// MemoryStore provides symlink-safe O_NOFOLLOW bounded reads and atomic 0600 writes
// exclusively for flat SOUL.md and MEMORY.md bot memory files.
type MemoryStore struct {
	mu      sync.Mutex
	rootDir string
}

// NewMemoryStore creates a MemoryStore rooted at rootDir.
func NewMemoryStore(rootDir string) *MemoryStore {
	return &MemoryStore{rootDir: strings.TrimSpace(rootDir)}
}

// ValidateMemoryFileName strictly permits only "SOUL.md" or "MEMORY.md" (rejects "..", slashes, abs paths).
func ValidateMemoryFileName(name string) (string, error) {
	if !utf8.ValidString(name) || hasControlChars(name) {
		return "", fmt.Errorf("%w: disallowed characters in filename", ErrInvalidMemoryPath)
	}
	if filepath.IsAbs(name) || strings.Contains(name, "..") || strings.ContainsAny(name, `/\`) {
		return "", fmt.Errorf("%w: path traversal or separator is forbidden", ErrInvalidMemoryPath)
	}
	trimmed := strings.TrimSpace(name)
	if trimmed != SoulFileName && trimmed != MemoryFileName {
		return "", fmt.Errorf("%w: only %s and %s are permitted", ErrInvalidMemoryPath, SoulFileName, MemoryFileName)
	}
	return trimmed, nil
}

// ReadSoul returns the contents of SOUL.md (empty string if missing).
func (m *MemoryStore) ReadSoul() (string, error) {
	return m.ReadNamed(SoulFileName)
}

// WriteSoul atomically writes SOUL.md with mode 0600 after redacting secrets.
func (m *MemoryStore) WriteSoul(content string) error {
	return m.WriteNamed(SoulFileName, content)
}

// ReadMemory returns the contents of MEMORY.md (empty string if missing).
func (m *MemoryStore) ReadMemory() (string, error) {
	return m.ReadNamed(MemoryFileName)
}

// AppendMemory redacts secrets from entry, appends a bullet line to MEMORY.md atomically (0600),
// and returns the updated non-empty entry count.
func (m *MemoryStore) AppendMemory(entry string) (int, error) {
	if m == nil || m.rootDir == "" {
		return 0, fmt.Errorf("%w: root directory is required", ErrInvalidMemoryPath)
	}
	if !utf8.ValidString(entry) {
		return 0, fmt.Errorf("%w: entry must be valid UTF-8", ErrInvalidMemoryPath)
	}
	redacted := proto.RedactPreview(entry, 1024)
	if redacted == "" {
		return 0, fmt.Errorf("%w: memory entry is empty", ErrInvalidMemoryPath)
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	existing, err := m.readNamedLocked(MemoryFileName)
	if err != nil {
		return 0, err
	}
	var b strings.Builder
	if existing != "" {
		b.WriteString(strings.TrimRight(existing, "\n"))
		b.WriteByte('\n')
	}
	b.WriteString("- ")
	b.WriteString(redacted)
	b.WriteByte('\n')
	next := b.String()
	if len(next) > MaxMemoryFileBytes {
		return 0, ErrMemoryTooLarge
	}
	if err := m.writeNamedLocked(MemoryFileName, next); err != nil {
		return 0, err
	}
	return countMemoryEntries(next), nil
}

// MemoryEntriesCount returns the count of non-empty entries stored in MEMORY.md.
func (m *MemoryStore) MemoryEntriesCount() (int, error) {
	content, err := m.ReadMemory()
	if err != nil {
		return 0, err
	}
	return countMemoryEntries(content), nil
}

// ReadNamed reads SOUL.md or MEMORY.md with O_NOFOLLOW and strict ancestor symlink verification.
func (m *MemoryStore) ReadNamed(name string) (string, error) {
	if m == nil || m.rootDir == "" {
		return "", fmt.Errorf("%w: root directory is required", ErrInvalidMemoryPath)
	}
	cleanName, err := ValidateMemoryFileName(name)
	if err != nil {
		return "", err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.readNamedLocked(cleanName)
}

// WriteNamed atomically writes SOUL.md or MEMORY.md (mode 0600, <= 64 KiB, line-redacted).
func (m *MemoryStore) WriteNamed(name, content string) error {
	if m == nil || m.rootDir == "" {
		return fmt.Errorf("%w: root directory is required", ErrInvalidMemoryPath)
	}
	cleanName, err := ValidateMemoryFileName(name)
	if err != nil {
		return err
	}
	if !utf8.ValidString(content) {
		return fmt.Errorf("%w: content must be valid UTF-8", ErrInvalidMemoryPath)
	}
	if len(content) > MaxMemoryFileBytes {
		return ErrMemoryTooLarge
	}
	sanitized := redactMultilineMarkdown(content)
	if len(sanitized) > MaxMemoryFileBytes {
		return ErrMemoryTooLarge
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.writeNamedLocked(cleanName, sanitized)
}

func (m *MemoryStore) readNamedLocked(cleanName string) (string, error) {
	target := filepath.Join(m.rootDir, cleanName)
	if err := verifyNonSymlinkParent(target, false); err != nil {
		return "", err
	}
	f, info, err := openRegularNoFollow(target)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", nil
		}
		return "", err
	}
	defer f.Close()
	if info.Size() > MaxMemoryFileBytes {
		return "", ErrMemoryTooLarge
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxMemoryFileBytes+1))
	if err != nil {
		return "", err
	}
	if len(data) > MaxMemoryFileBytes {
		return "", ErrMemoryTooLarge
	}
	return string(data), nil
}

func (m *MemoryStore) writeNamedLocked(cleanName, content string) error {
	target := filepath.Join(m.rootDir, cleanName)
	if err := verifyNonSymlinkParent(target, true); err != nil {
		return err
	}
	if info, err := os.Lstat(target); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: %s", ErrSymlinkForbidden, cleanName)
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w: target is not a regular file", ErrInvalidMemoryPath)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return writeAtomicFile0600(target, []byte(content))
}

var multilinePEMBlockRegex = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)

func scrubMultilinePEM(raw string) string {
	return multilinePEMBlockRegex.ReplaceAllString(raw, "[REDACTED]")
}

func redactMultilineMarkdown(raw string) string {
	norm := strings.ReplaceAll(strings.ReplaceAll(raw, "\r\n", "\n"), "\r", "\n")
	norm = scrubMultilinePEM(norm)
	lines := strings.Split(norm, "\n")
	out := make([]string, len(lines))
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			out[i] = ""
			continue
		}
		out[i] = proto.RedactPreview(line, 2048)
	}
	res := strings.Join(out, "\n")
	if res != "" && !strings.HasSuffix(res, "\n") {
		res += "\n"
	}
	return res
}

func countMemoryEntries(content string) int {
	n := 0
	for _, line := range strings.Split(content, "\n") {
		if strings.TrimSpace(line) != "" {
			n++
		}
	}
	return n
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func isAllowedDarwinSystemSymlink(p string) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	cleaned := filepath.Clean(p)
	var wantTarget string
	switch cleaned {
	case "/var":
		wantTarget = "private/var"
	case "/tmp":
		wantTarget = "private/tmp"
	case "/etc":
		wantTarget = "private/etc"
	default:
		return false
	}
	target, err := os.Readlink(cleaned)
	if err != nil {
		return false
	}
	return target == wantTarget || target == "/"+wantTarget
}

func verifyNoSymlinkAncestors(dir string) error {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidMemoryPath, err)
	}
	cleaned := filepath.Clean(absDir)
	var chain []string
	for cur := cleaned; ; {
		chain = append(chain, cur)
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	for i := len(chain) - 1; i >= 0; i-- {
		seg := chain[i]
		info, lerr := os.Lstat(seg)
		if lerr != nil {
			if errors.Is(lerr, os.ErrNotExist) {
				break
			}
			return lerr
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if isAllowedDarwinSystemSymlink(seg) {
				continue
			}
			return fmt.Errorf("%w: ancestor directory is a symlink", ErrSymlinkForbidden)
		}
		if !info.IsDir() {
			return fmt.Errorf("%w: parent path is not a directory", ErrInvalidMemoryPath)
		}
	}
	return nil
}

func verifyNonSymlinkParent(filePath string, create bool) error {
	if hasControlChars(filePath) || !utf8.ValidString(filePath) {
		return fmt.Errorf("%w: invalid path", ErrInvalidMemoryPath)
	}
	dir := filepath.Dir(filePath)
	if dir == "" {
		dir = "."
	}
	if err := verifyNoSymlinkAncestors(dir); err != nil {
		return err
	}
	if create {
		if _, err := os.Lstat(dir); errors.Is(err, os.ErrNotExist) {
			if mkErr := os.MkdirAll(dir, 0o700); mkErr != nil {
				return mkErr
			}
		}
		if err := verifyNoSymlinkAncestors(dir); err != nil {
			return err
		}
	}
	return nil
}

func writeAtomicFile0600(dstPath string, data []byte) error {
	dir := filepath.Dir(dstPath)
	tmp, err := os.CreateTemp(dir, ".airtty-aiops-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(tmpPath)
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
	if err := os.Rename(tmpPath, dstPath); err != nil {
		return err
	}
	keep = true
	return nil
}
