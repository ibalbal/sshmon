package openssh

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

const (
	unixSocketPathBytes = 104
	controlHashBytes    = 40
	// ssh binds a temporary ControlPath with a dot and a random 16-byte suffix
	// before atomically linking it to the final path.
	controlSuffixBytes = 17
)

type MasterManager struct {
	executable string
	dir        string
	lock       *os.File
	closeOnce  sync.Once
	removeFile func(string) error // nil defaults to os.Remove; injectable in tests

	mu       sync.Mutex
	masters  map[string]*Master
	cleaners map[*tempFileCleaner]struct{}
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
	manager := &MasterManager{
		executable: executable, dir: dir, lock: lock,
		masters:  make(map[string]*Master),
		cleaners: make(map[*tempFileCleaner]struct{}),
	}
	if err := manager.sweep(); err != nil {
		return nil, errors.Join(err, lock.Close())
	}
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
		if len(dir)+1+controlHashBytes+controlSuffixBytes >= unixSocketPathBytes ||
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

// EvictScoped snapshots the old generation before disconnect removes its
// index. A concurrently created replacement must not be retired here.
func (m *MasterManager) EvictScoped(ctx context.Context, serverID string, invalidate func()) (int, error) {
	m.mu.Lock()
	var old []*Master
	for _, master := range m.masters {
		if _, ok := master.serverIDs[serverID]; ok {
			old = append(old, master)
		}
	}
	m.mu.Unlock()
	invalidate()
	var err error
	for _, master := range old {
		err = errors.Join(err, master.invalidate())
	}
	return len(old), errors.Join(err, ctx.Err())
}

// EvictTrust retires every identity authenticated against the reset endpoint,
// including other records for the same host and routes through that hop.
func (m *MasterManager) EvictTrust(ctx context.Context, host string, port int) error {
	endpoint := canonicalTrustEndpoint(host, port)
	_, err := m.evict(ctx, func(master *Master) bool {
		_, matches := master.trustNames[endpoint]
		return matches
	})
	return err
}

func (m *MasterManager) evict(ctx context.Context, matches func(*Master) bool) (int, error) {
	m.mu.Lock()
	var masters []*Master
	for _, master := range m.masters {
		if matches(master) {
			masters = append(masters, master)
		}
	}
	m.mu.Unlock()

	count := 0
	var err error
	for _, master := range masters {
		exited, cause := m.retire(ctx, master)
		if exited {
			count++
		}
		err = errors.Join(err, cause)
	}
	return count, err
}

func (m *MasterManager) retire(ctx context.Context, master *Master) (bool, error) {
	m.mu.Lock()
	for master.retiring != nil {
		retiring := master.retiring
		m.mu.Unlock()
		select {
		case <-retiring:
		case <-ctx.Done():
			return false, ctx.Err()
		}
		m.mu.Lock()
	}
	if m.masters[master.key] != master {
		m.mu.Unlock()
		return false, nil
	}
	master.retiring = make(chan struct{})
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if !master.reusable() {
			delete(m.masters, master.key)
			master.stopScope()
		}
		close(master.retiring)
		master.retiring = nil
		m.mu.Unlock()
	}()

	select {
	case <-master.ready:
	case <-ctx.Done():
		return false, ctx.Err()
	}
	master.forwardMu.Lock()
	defer master.forwardMu.Unlock()
	if !master.reusable() {
		return false, nil
	}
	exited, err := m.exitMaster(ctx, master.path)
	if err == nil {
		master.transportClosed()
	}
	return exited, err
}

func (m *MasterManager) trackCleaner(c *tempFileCleaner) {
	if c == nil || len(c.Remaining()) == 0 {
		return
	}
	m.mu.Lock()
	if m.cleaners == nil {
		m.cleaners = make(map[*tempFileCleaner]struct{})
	}
	m.cleaners[c] = struct{}{}
	m.mu.Unlock()
}

func (m *MasterManager) untrackCleaner(c *tempFileCleaner) {
	if c == nil {
		return
	}
	m.mu.Lock()
	delete(m.cleaners, c)
	m.mu.Unlock()
}

func (m *MasterManager) flushCleaners() error {
	m.mu.Lock()
	list := make([]*tempFileCleaner, 0, len(m.cleaners))
	for c := range m.cleaners {
		list = append(list, c)
	}
	m.mu.Unlock()
	var errs []error
	for _, c := range list {
		if err := c.Clean(); err != nil {
			errs = append(errs, err)
		} else {
			m.untrackCleaner(c)
		}
	}
	return errors.Join(errs...)
}

func (m *MasterManager) Close() {
	m.closeOnce.Do(func() {
		if err := errors.Join(m.flushCleaners(), m.sweep(), m.lock.Close()); err != nil {
			slog.Error("close OpenSSH ControlMaster manager", "error", err)
		}
	})
}

func (m *MasterManager) sweep() error {
	entries, err := os.ReadDir(m.dir)
	if err != nil {
		return err
	}
	var failures []error
	for _, entry := range entries {
		path := filepath.Join(m.dir, entry.Name())
		var err error
		if entry.Type()&os.ModeSocket != 0 && isControlSocketName(entry.Name()) {
			_, err = m.exitMaster(context.Background(), path)
		} else if strings.HasPrefix(entry.Name(), "stage-") && checkPrivateDirectory(path) == nil {
			err = os.RemoveAll(path)
		}
		if err != nil {
			failures = append(failures, err)
		}
	}
	return errors.Join(failures...)
}

func (m *MasterManager) exitMaster(ctx context.Context, path string) (bool, error) {
	watch, err := watchControlDirectory(m.dir)
	if err != nil {
		return false, err
	}
	stop := context.AfterFunc(ctx, watch.stop)
	defer watch.close()
	defer watch.stop()
	defer stop()
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	args := controlExitArguments(path)
	cmd := exec.CommandContext(ctx, m.executable, args...)
	cmd.Env = controlEnvironment()
	output, err := cmd.CombinedOutput()
	for {
		current, statErr := os.Lstat(path)
		if errors.Is(statErr, os.ErrNotExist) || (statErr == nil && !os.SameFile(info, current)) {
			return err == nil, nil
		}
		if statErr != nil {
			return false, statErr
		}
		if ctx.Err() != nil {
			return false, ctx.Err()
		}
		if err != nil {
			// A socket abandoned without a listener is safe to remove.
			if strings.Contains(string(output), "Connection refused") {
				removeErr := os.Remove(path)
				if errors.Is(removeErr, os.ErrNotExist) {
					removeErr = nil
				}
				return false, removeErr
			}
			return false, fmt.Errorf("exit OpenSSH ControlMaster: %w: %s", err, strings.TrimSpace(string(output)))
		}
		if watchErr := watch.wait(); watchErr != nil {
			return false, watchErr
		}
	}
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
