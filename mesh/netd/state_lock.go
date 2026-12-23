package netd

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// stateLockFile names the lock that makes one netd the sole owner of a state
// directory: its node identity, session, and the control socket it publishes.
const stateLockFile = "netd.lock"

// ExitCodeStateDirLocked is the sshmon-netd exit status when another netd
// still owns the state directory after the lock wait.
const ExitCodeStateDirLocked = 75

// LockWaitForever makes NewDaemon wait for the state directory lock without
// a deadline. launchd starts netd this way, so a start that overlaps the
// previous instance's exit takes over instead of exiting and respawning.
const LockWaitForever time.Duration = math.MaxInt64

// lockRetryInterval paces retries while another netd holds the lock.
const lockRetryInterval = 25 * time.Millisecond

// ErrStateDirLocked reports that another live netd holds the state directory lock.
var ErrStateDirLocked = errors.New("another netd instance holds this state directory")

// stateDirLock is held from NewDaemon until the end of Daemon.Close. The kernel
// drops it when the process exits, so a crashed holder never blocks a successor.
type stateDirLock struct {
	file *os.File
}

// acquireStateDirLock takes the lock, retrying for up to wait while another
// netd holds it; wait 0 tries once.
func acquireStateDirLock(stateDir string, wait time.Duration) (*stateDirLock, error) {
	path := filepath.Join(stateDir, stateLockFile)
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0600)
	if err != nil {
		return nil, fmt.Errorf("open state lock %s: %w", path, err)
	}
	if err := lockWithin(file, wait); err != nil {
		holder := readLockHolder(file)
		_ = file.Close()
		if errors.Is(err, errLockHeld) {
			return nil, fmt.Errorf("%w (%s, holder pid %s)", ErrStateDirLocked, stateDir, holder)
		}
		return nil, fmt.Errorf("lock state directory %s: %w", stateDir, err)
	}
	// The PID is for diagnostics only (P2-11 patch F): nothing identifies or
	// signals the holder by it.
	if err := writeLockHolder(file); err != nil {
		_ = file.Close()
		return nil, fmt.Errorf("record state lock holder in %s: %w", path, err)
	}
	return &stateDirLock{file: file}, nil
}

func lockWithin(file *os.File, wait time.Duration) error {
	start := time.Now()
	for {
		err := lockFileExclusive(file)
		if !errors.Is(err, errLockHeld) || (wait != LockWaitForever && time.Since(start) >= wait) {
			return err
		}
		time.Sleep(lockRetryInterval)
	}
}

func writeLockHolder(file *os.File) error {
	if err := file.Truncate(0); err != nil {
		return err
	}
	_, err := file.WriteAt([]byte(strconv.Itoa(os.Getpid())+"\n"), 0)
	return err
}

func readLockHolder(file *os.File) string {
	buf := make([]byte, 32)
	n, _ := file.ReadAt(buf, 0)
	if holder := strings.TrimSpace(string(buf[:n])); holder != "" {
		return holder
	}
	return "unknown"
}

// Release closes the lock file, which releases the lock.
func (l *stateDirLock) Release() {
	if l != nil {
		_ = l.file.Close()
	}
}
