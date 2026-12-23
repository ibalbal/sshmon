package netd

import (
	"errors"
	"fmt"
	"os"
	"sync/atomic"
	"time"

	"sshmon/mesh/proto"
)

// ExitCodeBinaryReplaced is the sshmon-netd exit status after it found its
// executable replaced and restarted itself with no PTY session to end.
// launchd (KeepAlive on failure) or the App starts the new build at once.
const ExitCodeBinaryReplaced = 76

// ErrBinaryReplaced is returned by a daemon that shut down for ExitCodeBinaryReplaced.
var ErrBinaryReplaced = errors.New("netd executable was replaced; restarting")

// executableCheckInterval paces the stat of the executable.
const executableCheckInterval = 5 * time.Second

const (
	restartNone int32 = iota
	restartPending
	restartSealed
)

// executableRestart is owned by the daemon: the executable it watches and
// whether a replacement is waiting for the last PTY session or has sealed the
// host. Only the watcher reads stamp.
type executableRestart struct {
	path  string
	stamp executableStamp
	state atomic.Int32
}

// executableStamp changes when the file at the path is replaced. A touch that
// only changes mtime counts as a replacement too: telling the two apart would
// mean hashing the file, and a needless restart of an idle netd costs nothing.
type executableStamp struct {
	dev, ino uint64
	size     int64
	mtime    time.Time
}

func statExecutable(path string) (executableStamp, error) {
	info, err := os.Stat(path)
	if err != nil {
		return executableStamp{}, err
	}
	dev, ino := fileIdentity(info)
	return executableStamp{dev: dev, ino: ino, size: info.Size(), mtime: info.ModTime()}, nil
}

// watchExecutable records the executable's stamp and checks it every
// executableCheckInterval for the life of the daemon.
func (d *Daemon) watchExecutable() error {
	path := d.cfg.Executable
	if path == "" {
		return nil
	}
	stamp, err := statExecutable(path)
	if err != nil {
		return fmt.Errorf("watch executable: %w", err)
	}
	d.restart.path, d.restart.stamp = path, stamp
	d.startWorker(func() {
		ticker := time.NewTicker(executableCheckInterval)
		defer ticker.Stop()
		for {
			select {
			case <-d.ctx.Done():
				return
			case <-ticker.C:
				d.checkExecutable()
			}
		}
	})
	return nil
}

// checkExecutable starts the restart once the file differs from the one this
// process started from. A missing file is an install in progress: the check
// waits for it to reappear, which then differs.
func (d *Daemon) checkExecutable() {
	if d.restart.state.Load() != restartNone {
		return
	}
	stamp, err := statExecutable(d.restart.path)
	if err != nil || stamp == d.restart.stamp {
		return
	}
	d.restart.state.Store(restartPending)
	d.publishDaemonStatusChange()
	d.restartIfIdle()
}

// restartIfIdle shuts the daemon down for ExitCodeBinaryReplaced once a
// pending restart finds the PTY host idle. The executable check and the PTY
// host's session count change call it; the latter is the last session ending.
func (d *Daemon) restartIfIdle() {
	if d.restart.state.Load() != restartPending {
		return
	}
	if d.ptyManager != nil && !d.ptyManager.SealIfIdle() {
		return
	}
	if d.restart.state.CompareAndSwap(restartPending, restartSealed) {
		d.RequestShutdown()
	}
}

func (d *Daemon) ptySessionCountChanged() {
	d.publishDaemonStatusChange()
	d.restartIfIdle()
}

// pendingRestart is the status of a restart waiting for PTY sessions to end.
func (d *Daemon) pendingRestart() *proto.PendingRestart {
	if d.restart.state.Load() != restartPending {
		return nil
	}
	return &proto.PendingRestart{Reason: proto.RestartReasonBinaryReplaced, LiveSessions: d.activePTYCount()}
}

// BinaryReplaced reports whether the daemon shut down to restart a replaced executable.
func (d *Daemon) BinaryReplaced() bool {
	return d.restart.state.Load() == restartSealed
}

// ShutdownCh returns a channel closed when graceful shutdown is requested (via /v1/shutdown, Close, parent watchdog, or a replaced executable).
func (d *Daemon) ShutdownCh() <-chan struct{} {
	return d.shutdownCh
}

// RequestShutdown triggers graceful daemon shutdown on all platforms (including Windows where SIGTERM signaling is unavailable).
func (d *Daemon) RequestShutdown() {
	d.shutdownOnce.Do(func() {
		close(d.shutdownCh)
	})
}
