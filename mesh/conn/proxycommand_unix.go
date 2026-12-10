//go:build unix && !ios

package conn

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	proxyStderrLimit = 8 * 1024
	proxyStderrGrace = 100 * time.Millisecond
)

type proxyCommandConn struct {
	in, out *os.File
	cmd     *exec.Cmd
	stderr  *proxyStderr
	done    chan struct{}
	remote  proxyAddr
	close   sync.Once
	closeIn sync.Once
}

func dialProxyCommand(ctx context.Context, command, addr string) (net.Conn, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	shell := os.Getenv("SHELL")
	if shell == "" {
		shell = "/bin/sh"
	}
	inRead, inWrite, err := os.Pipe()
	if err != nil {
		return nil, fmt.Errorf("ProxyCommand stdin: %w", err)
	}
	defer inRead.Close()
	outRead, outWrite, err := os.Pipe()
	if err != nil {
		_ = inWrite.Close()
		return nil, fmt.Errorf("ProxyCommand stdout: %w", err)
	}
	defer outWrite.Close()

	// Only the dial startup uses ctx. Go's SSH core cancels the dial context
	// before beginning the handshake and owns this connection thereafter.
	cmd := exec.Command(shell, "-c", "exec "+command)
	cmd.Env = proxyEnvironment()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Stdin, cmd.Stdout = inRead, outWrite
	cmd.WaitDelay = proxyStderrGrace
	stderr := new(proxyStderr)
	cmd.Stderr = stderr
	c := &proxyCommandConn{
		in: inWrite, out: outRead, cmd: cmd, stderr: stderr,
		done: make(chan struct{}), remote: proxyAddr(addr),
	}
	if err := cmd.Start(); err != nil {
		_ = inWrite.Close()
		_ = outRead.Close()
		return nil, fmt.Errorf("start ProxyCommand: %w", err)
	}
	go func() {
		_ = cmd.Wait()
		close(c.done)
	}()
	if err := ctx.Err(); err != nil {
		_ = c.Close()
		return nil, err
	}
	return c, nil
}

func proxyEnvironment() []string {
	env := os.Environ()
	result := env[:0]
	for _, entry := range env {
		name, _, _ := strings.Cut(entry, "=")
		switch name {
		case "SSHMON_CONTROL_TOKEN", "AIRTTY_CONTROL_TOKEN", "AIRTTY_HELPER_TOKEN":
		default:
			result = append(result, entry)
		}
	}
	return result
}

func (c *proxyCommandConn) Read(p []byte) (int, error) {
	n, err := c.out.Read(p)
	if errors.Is(err, io.EOF) {
		err = c.diagnose(err)
	}
	return n, err
}

func (c *proxyCommandConn) Write(p []byte) (int, error) {
	n, err := c.in.Write(p)
	if errors.Is(err, syscall.EPIPE) {
		err = c.diagnose(err)
	}
	return n, err
}

func (c *proxyCommandConn) diagnose(err error) error {
	// stdout can reach EOF just before os/exec finishes draining stderr.
	timer := time.NewTimer(proxyStderrGrace)
	defer timer.Stop()
	select {
	case <-c.done:
	case <-timer.C:
	}
	if detail := c.stderr.message(); detail != "" {
		return fmt.Errorf("ProxyCommand: %s: %w", detail, err)
	}
	return err
}

func (c *proxyCommandConn) CloseWrite() error {
	var err error
	c.closeIn.Do(func() { err = c.in.Close() })
	return err
}

func (c *proxyCommandConn) Close() error {
	c.close.Do(func() {
		// A proxy can leave descendants in the group even after its leader
		// exits. Kill the whole group, then join the one cmd.Wait owner.
		_ = syscall.Kill(-c.cmd.Process.Pid, syscall.SIGKILL)
		_ = c.CloseWrite()
		_ = c.out.Close()
		<-c.done
	})
	return nil
}

func (c *proxyCommandConn) SetDeadline(t time.Time) error {
	return errors.Join(c.SetReadDeadline(t), c.SetWriteDeadline(t))
}

func (c *proxyCommandConn) SetReadDeadline(t time.Time) error  { return c.out.SetReadDeadline(t) }
func (c *proxyCommandConn) SetWriteDeadline(t time.Time) error { return c.in.SetWriteDeadline(t) }
func (c *proxyCommandConn) LocalAddr() net.Addr                { return proxyAddr("local") }
func (c *proxyCommandConn) RemoteAddr() net.Addr               { return c.remote }

type proxyAddr string

func (a proxyAddr) Network() string { return "proxycommand" }
func (a proxyAddr) String() string  { return string(a) }

type proxyStderr struct {
	mu   sync.Mutex
	data []byte
}

func (b *proxyStderr) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := min(proxyStderrLimit-len(b.data), len(p))
	b.data = append(b.data, p[:n]...)
	return len(p), nil
}

func (b *proxyStderr) message() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return SanitizeErrorMessage(strings.TrimSpace(string(b.data)))
}
