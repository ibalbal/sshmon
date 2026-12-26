//go:build !windows

package ptyhost

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
)

type unixPTYHandle struct {
	cmd                  *exec.Cmd
	ptmx                 *os.File
	ioctlMu              sync.Mutex // Serializes raw-fd ioctls with Close.
	cols, rows           uint16
	waitOnce             sync.Once
	exitCode             int
	terminateProcessOnly bool
}

var (
	_ Handle              = (*unixPTYHandle)(nil)
	_ AppliedSizeReporter = (*unixPTYHandle)(nil)
)

func Start(cols, rows uint16, termEnv string) (Handle, error) {
	return StartWithSpec(cols, rows, LaunchSpec{Term: termEnv})
}

func StartWithSpec(cols, rows uint16, spec LaunchSpec) (Handle, error) {
	cleanSpec, envOverrides, err := validatePTYLaunchSpec(spec)
	if err != nil {
		return nil, err
	}

	var execPath string
	var execArgs []string
	if cleanSpec.Command != "" {
		execPath = cleanSpec.Command
		execArgs = cleanSpec.Args
	} else {
		execPath, execArgs = resolveLoginShell()
	}

	cmd := exec.Command(execPath, execArgs...)
	cmd.Env = cleanSpec.ProcessEnv
	if cmd.Env == nil {
		cmd.Env = buildPTYEnvWithSpec(cleanSpec.Term, envOverrides)
	}
	cmd.Stderr = cleanSpec.Stderr
	if cmd.Stderr != nil {
		cmd.WaitDelay = time.Second
	}
	if cleanSpec.Cwd != "" {
		cmd.Dir = cleanSpec.Cwd
	} else if home, err := os.UserHomeDir(); err == nil && home != "" {
		if f, err := os.Open(home); err == nil {
			_ = f.Close()
			cmd.Dir = home
		}
	}

	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: cols, Rows: rows})
	if err != nil {
		return nil, err
	}
	return &unixPTYHandle{
		cmd:                  cmd,
		ptmx:                 ptmx,
		cols:                 cols,
		rows:                 rows,
		terminateProcessOnly: cleanSpec.TerminateProcessOnly,
	}, nil
}

func (h *unixPTYHandle) Read(p []byte) (int, error) {
	return h.ptmx.Read(p)
}

func (h *unixPTYHandle) Write(p []byte) (int, error) {
	return h.ptmx.Write(p)
}

func (h *unixPTYHandle) Resize(cols, rows uint16) error {
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	h.ioctlMu.Lock()
	defer h.ioctlMu.Unlock()
	if err := pty.Setsize(h.ptmx, &pty.Winsize{Cols: cols, Rows: rows}); err != nil {
		return err
	}
	h.cols, h.rows = cols, rows
	return nil
}

func (h *unixPTYHandle) AppliedPTYSize() (uint16, uint16) {
	h.ioctlMu.Lock()
	defer h.ioctlMu.Unlock()
	return h.cols, h.rows
}

func (h *unixPTYHandle) signalWinch() error {
	selfPgrp := syscall.Getpgrp()
	if h.ptmx != nil {
		if pgrp, err := unix.IoctlGetInt(int(h.ptmx.Fd()), unix.TIOCGPGRP); err == nil && pgrp > 0 && pgrp != selfPgrp {
			return syscall.Kill(-pgrp, syscall.SIGWINCH)
		}
	}
	if h.cmd != nil && h.cmd.Process != nil {
		if pid := h.cmd.Process.Pid; pid > 0 && pid != selfPgrp {
			return syscall.Kill(-pid, syscall.SIGWINCH)
		}
	}
	return nil
}

// RefreshSize applies (cols, rows) and guarantees a SIGWINCH is delivered to the PTY's
// foreground process group even when dimensions are unchanged (kernels suppress SIGWINCH
// on no-op TIOCSWINSZ).
func (h *unixPTYHandle) RefreshSize(cols, rows uint16) error {
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	h.ioctlMu.Lock()
	defer h.ioctlMu.Unlock()
	prev, prevErr := pty.GetsizeFull(h.ptmx)
	if err := pty.Setsize(h.ptmx, &pty.Winsize{Cols: cols, Rows: rows}); err != nil {
		return err
	}
	unchanged := prevErr != nil || prev == nil || (prev.Cols == cols && prev.Rows == rows)
	if unchanged {
		if sigErr := h.signalWinch(); sigErr != nil {
			return sigErr
		}
	}
	h.cols, h.rows = cols, rows
	return nil
}

func (h *unixPTYHandle) Wait() int {
	h.waitOnce.Do(func() {
		err := h.cmd.Wait()
		if h.cmd.ProcessState != nil {
			h.exitCode = h.cmd.ProcessState.ExitCode()
			if status, ok := h.cmd.ProcessState.Sys().(syscall.WaitStatus); ok && status.Signaled() {
				h.exitCode = 128 + int(status.Signal())
			}
		} else if err != nil {
			h.exitCode = 1
		}
	})
	return h.exitCode
}

func (h *unixPTYHandle) Terminate() {
	_ = h.Close()
	if h.terminateProcessOnly {
		_ = h.cmd.Process.Kill()
		return
	}
	terminateProcessGroup(h.cmd)
}

func (h *unixPTYHandle) Close() error {
	h.ioctlMu.Lock()
	defer h.ioctlMu.Unlock()
	return h.ptmx.Close()
}

func terminateProcessGroup(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	if pid > 0 {
		_ = syscall.Kill(-pid, syscall.SIGHUP)
		_ = syscall.Kill(-pid, syscall.SIGTERM)
	}
	_ = cmd.Process.Kill()
}

func resolveLoginShell() (string, []string) {
	candidates := []string{
		strings.TrimSpace(os.Getenv("SHELL")),
		"/bin/zsh",
		"/bin/bash",
		"/bin/sh",
	}
	for _, c := range candidates {
		if c == "" {
			continue
		}
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, []string{"-l"}
		}
	}
	return "/bin/sh", []string{"-l"}
}

var (
	localUTF8LocaleOnce sync.Once
	cachedLocalUTF8     string
)

func resolveLocalUTF8Locale() string {
	localUTF8LocaleOnce.Do(func() {
		candidates := []string{"en_US.UTF-8", "C.UTF-8", "C.utf8", "en_US.utf8", "zh_CN.UTF-8", "zh_CN.utf8", "UTF-8"}
		for _, loc := range candidates {
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			cmd := exec.CommandContext(ctx, "locale", "charmap")
			cmd.Env = []string{"PATH=/usr/bin:/bin", "LANG=" + loc, "LC_ALL=" + loc}
			out, err := cmd.Output()
			cancel()
			if err == nil && strings.EqualFold(strings.TrimSpace(string(out)), "UTF-8") {
				cachedLocalUTF8 = loc
				return
			}
		}
	})
	return cachedLocalUTF8
}

func buildPTYEnv(term string) []string {
	return buildPTYEnvWithSpec(term, nil)
}

func buildPTYEnvWithSpec(term string, overrides []ptyEnvKV) []string {
	return mergeUnixPTYEnv(os.Environ(), term, overrides, resolveLocalUTF8Locale)
}
