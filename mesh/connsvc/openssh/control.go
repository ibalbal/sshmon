package openssh

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	unixSocketPathBytes = 104
	controlHashBytes    = 40
	// ssh binds a temporary ControlPath with a dot and a random 16-byte suffix
	// before atomically linking it to the final path.
	controlSuffixBytes = 17
	serverDirBytes     = 12
	masterExitBudget   = time.Second
)

type MasterManager struct {
	executable string
	dir        string
	lock       *os.File
	controlKey [controlKeySize]byte
	closeOnce  sync.Once

	mu      sync.Mutex
	masters map[string]*Master
}

func NewMasterManager(executable, stateDir string) (*MasterManager, error) {
	if executable == "" || stateDir == "" {
		return nil, errors.New("OpenSSH executable and state directory are required")
	}
	stateDir, err := filepath.Abs(stateDir)
	if err != nil {
		return nil, err
	}
	dir, err := chooseControlDirectory(controlDirectories(stateDir))
	if err != nil {
		return nil, err
	}
	lock, err := lockDirectory(dir)
	if err != nil {
		return nil, err
	}
	key, err := loadControlKey(dir)
	if err != nil {
		_ = lock.Close()
		return nil, fmt.Errorf("OpenSSH control key: %w", err)
	}
	manager := &MasterManager{
		executable: executable, dir: dir, lock: lock, controlKey: key,
		masters: make(map[string]*Master),
	}
	manager.sweep()
	return manager, nil
}

func controlDirectories(stateDir string) []string {
	label := "at-" + strconv.Itoa(os.Getuid()) + "-" + digest(stateDir, 6)
	return []string{
		filepath.Join(stateDir, "ssh"),
		filepath.Join(os.TempDir(), label),
		filepath.Join("/tmp", label),
	}
}

func chooseControlDirectory(candidates []string) (string, error) {
	var failures []error
	for _, dir := range candidates {
		dir = filepath.Clean(dir)
		if len(dir)+1+serverDirBytes+1+controlHashBytes+controlSuffixBytes >= unixSocketPathBytes ||
			!validConfigLiteral(dir) {
			continue
		}
		if err := privateDirectory(dir); err != nil {
			failures = append(failures, err)
			continue
		}
		return dir, nil
	}
	if err := errors.Join(failures...); err != nil {
		return "", fmt.Errorf("no private OpenSSH control directory: %w", err)
	}
	return "", errors.New("no OpenSSH control directory fits the Unix socket path limit")
}

func privateDirectory(path string) error {
	if err := os.Mkdir(path, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	return checkPrivateDirectory(path)
}

func checkPrivateDirectory(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode().Perm() != 0o700 || !ownedByCurrentUser(info) {
		return fmt.Errorf("OpenSSH control directory is not private and owned by the current user: %q", path)
	}
	return nil
}

func digest(value string, bytes int) string {
	sum := sha256.Sum256([]byte(value))
	return fmt.Sprintf("%x", sum[:bytes])
}

func (m *MasterManager) Evict(serverID string) int {
	return m.exitDirectory(filepath.Join(m.dir, digest(serverID, serverDirBytes/2)))
}

func (m *MasterManager) Close() {
	m.closeOnce.Do(func() {
		m.sweep()
		_ = m.lock.Close()
	})
}

func (m *MasterManager) sweep() {
	entries, _ := os.ReadDir(m.dir)
	for _, entry := range entries {
		path := filepath.Join(m.dir, entry.Name())
		if isHex(entry.Name(), serverDirBytes) && entry.IsDir() {
			m.exitDirectory(path)
		} else if strings.HasPrefix(entry.Name(), "stage-") && checkPrivateDirectory(path) == nil {
			_ = os.RemoveAll(path)
		}
	}
}

func (m *MasterManager) exitDirectory(dir string) int {
	if checkPrivateDirectory(dir) != nil {
		return 0
	}
	entries, _ := os.ReadDir(dir)
	count := 0
	for _, entry := range entries {
		if entry.Type()&os.ModeSocket == 0 || !isControlSocketName(entry.Name()) {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		if m.exitMaster(path) {
			count++
		}
	}
	return count
}

func (m *MasterManager) exitMaster(path string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), masterExitBudget)
	defer cancel()
	args := controlExitArguments(path)
	cmd := exec.CommandContext(ctx, m.executable, args...)
	cmd.Env = []string{"PATH=/usr/bin:/bin", "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never"}
	output, err := cmd.CombinedOutput()
	if err == nil {
		return true
	}
	// A socket abandoned without a listener is safe to remove. A running
	// master may still own the socket after a timed-out control request.
	if strings.Contains(string(output), "Connection refused") {
		_ = os.Remove(path)
	}
	return false
}

func isControlSocketName(name string) bool {
	hash, temporary, ok := strings.Cut(name, ".")
	if !isHex(hash, controlHashBytes) {
		return false
	}
	if !ok {
		return true
	}
	return len(temporary) == controlSuffixBytes-1 && strings.IndexFunc(temporary, func(c rune) bool {
		return !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", c)
	}) == -1
}

func isHex(value string, length int) bool {
	if len(value) != length {
		return false
	}
	for _, c := range value {
		if !strings.ContainsRune("0123456789abcdef", c) {
			return false
		}
	}
	return true
}
