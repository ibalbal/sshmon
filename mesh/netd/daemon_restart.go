package netd

import (
	"errors"
	"fmt"
	"os"
	"sync/atomic"
	"time"

	"sshmon/mesh/proto"
)

// ExitCodeBinaryReplaced is the sshmon-netd exit status of a restart: its
// executable was replaced and no PTY session was left, or the user confirmed
// a restart that ends the listed sessions (P2-11 patches F.2, F.3). launchd
// (KeepAlive on failure) or the App starts the executable again at once.
const ExitCodeBinaryReplaced = 76

// ErrBinaryReplaced is returned by a daemon that shut down for ExitCodeBinaryReplaced.
var ErrBinaryReplaced = errors.New("netd executable was replaced; restarting")

// executableCheckInterval paces the stat of the executable. A replacement
// counts once two consecutive checks see the same new, executable file, so an
// install in progress is never taken for the new build.
const executableCheckInterval = 5 * time.Second

const (
	restartNone int32 = iota
	restartPending
	restartSealed
)

// ExecutableImage is the executable file a netd process started from. The
// process records it first, before NewDaemon waits for the state lock, so a
// file replaced during the wait differs from it.
type ExecutableImage struct {
	path  string
	stamp executableStamp
}

// StatExecutableImage records the file at path as the running image.
func StatExecutableImage(path string) (ExecutableImage, error) {
	stamp, _, err := statExecutable(path)
	if err != nil {
		return ExecutableImage{}, fmt.Errorf("record executable %s: %w", path, err)
	}
	return ExecutableImage{path: path, stamp: stamp}, nil
}

// executableRestart is owned by the daemon: whether a replacement waits for
// the PTY sessions to end or has sealed the host. Only the watcher touches
// candidate.
type executableRestart struct {
	candidate *executableStamp
	state     atomic.Int32
}

// executableStamp changes when the file at the path is replaced. A touch that
// only changes mtime counts as a replacement too: telling the two apart would
// mean hashing the file, and a needless restart of an idle netd costs nothing.
type executableStamp struct {
	dev, ino uint64
	size     int64
	mtime    time.Time
}

// statExecutable returns the file's stamp and whether it is a regular file
// this process may execute.
func statExecutable(path string) (executableStamp, bool, error) {
	info, err := os.Stat(path)
	if err != nil {
		return executableStamp{}, false, err
	}
	dev, ino := fileIdentity(info)
	runnable := info.Mode().IsRegular() && executableByThisProcess(path)
	return executableStamp{dev: dev, ino: ino, size: info.Size(), mtime: info.ModTime()}, runnable, nil
}

// watchExecutable checks the image's path every executableCheckInterval for
// the life of the daemon.
func (d *Daemon) watchExecutable() {
	if d.cfg.Executable.path == "" {
		return
	}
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
}

// checkExecutable starts the restart once the path holds a new executable
// file that looked the same in the previous check. A missing, changing or
// non-executable file is an install in progress.
func (d *Daemon) checkExecutable() {
	if d.restart.state.Load() != restartNone {
		return
	}
	stamp, runnable, err := statExecutable(d.cfg.Executable.path)
	if err != nil || !runnable || stamp == d.cfg.Executable.stamp {
		d.restart.candidate = nil
		return
	}
	if d.restart.candidate == nil || *d.restart.candidate != stamp {
		d.restart.candidate = &stamp
		return
	}
	d.restart.state.Store(restartPending)
	d.publishDaemonStatusChange()
	d.restartIfIdle()
}

// restartIfIdle restarts a pending replacement once the PTY host is idle. The
// executable check and every change to the host's sessions or launches call it;
// the latter covers the last session ending and a launch giving up.
func (d *Daemon) restartIfIdle() {
	if d.restart.state.Load() != restartPending {
		return
	}
	if d.sealForRestart(nil) {
		d.RequestShutdown()
	}
}

// sealForRestart seals the PTY host when its sessions are exactly confirmed
// (none for an idle restart) and marks the daemon as restarting, so it exits
// with ExitCodeBinaryReplaced once shut down. The comparison and the seal are
// one step in the host, so no session starts or ends in between.
func (d *Daemon) sealForRestart(confirmed []string) bool {
	if d.ptyManager == nil {
		if len(confirmed) != 0 {
			return false
		}
	} else if !d.ptyManager.SealIfSessionsAre(confirmed) {
		return false
	}
	d.restart.state.Store(restartSealed)
	return true
}

func (d *Daemon) ptySessionCountChanged() {
	d.publishDaemonStatusChange()
	d.restartIfIdle()
}

// pendingRestart is the status of a restart waiting for PTY sessions to end:
// the sessions themselves, which a confirmed restart names.
func (d *Daemon) pendingRestart() *proto.PendingRestart {
	if d.restart.state.Load() != restartPending {
		return nil
	}
	sessions := []string{}
	if d.ptyManager != nil {
		sessions = d.ptyManager.SessionIDs()
	}
	return &proto.PendingRestart{Reason: proto.RestartReasonBinaryReplaced, LiveSessions: len(sessions), Sessions: sessions}
}

// BinaryReplaced reports whether the daemon shut down to restart (exit 76).
func (d *Daemon) BinaryReplaced() bool {
	return d.restart.state.Load() == restartSealed
}

// ShutdownCh returns a channel closed when graceful shutdown is requested (via /v1/shutdown, /v1/restart, Close, stdin EOF, or a replaced executable).
func (d *Daemon) ShutdownCh() <-chan struct{} {
	return d.shutdownCh
}

// RequestShutdown triggers graceful daemon shutdown on all platforms (including Windows where SIGTERM signaling is unavailable).
func (d *Daemon) RequestShutdown() {
	d.shutdownOnce.Do(func() {
		close(d.shutdownCh)
	})
}
