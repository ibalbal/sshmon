package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	openSSHDirectStreamLocalChannel    = "direct-streamlocal@openssh.com"
	openSSHForwardedStreamLocalChannel = "forwarded-streamlocal@openssh.com"
	openSSHStreamLocalForwardRequest   = "streamlocal-forward@openssh.com"
	openSSHCancelStreamLocalRequest    = "cancel-streamlocal-forward@openssh.com"
)

// OpenSSH PROTOCOL section 2.4.1: direct-streamlocal@openssh.com channel open payload.
type directStreamLocalOpenMsg struct {
	SocketPath string
	Reserved0  string
	Reserved1  uint32
}

// OpenSSH PROTOCOL section 2.4.2: forwarded-streamlocal@openssh.com incoming channel payload.
type forwardedStreamLocalOpenMsg struct {
	SocketPath string
	Reserved0  string
}

type unixStreamAddr string

func (a unixStreamAddr) Network() string { return "unix" }
func (a unixStreamAddr) String() string  { return string(a) }

type sshChannelConn struct {
	ssh.Channel
	localAddr  net.Addr
	remoteAddr net.Addr
}

func newSSHChannelConn(ch ssh.Channel, localPath, remotePath string) net.Conn {
	return &sshChannelConn{
		Channel:    ch,
		localAddr:  unixStreamAddr(localPath),
		remoteAddr: unixStreamAddr(remotePath),
	}
}

func (c *sshChannelConn) LocalAddr() net.Addr                { return c.localAddr }
func (c *sshChannelConn) RemoteAddr() net.Addr               { return c.remoteAddr }
func (c *sshChannelConn) SetDeadline(_ time.Time) error      { return nil }
func (c *sshChannelConn) SetReadDeadline(_ time.Time) error  { return nil }
func (c *sshChannelConn) SetWriteDeadline(_ time.Time) error { return nil }

// DialStreamLocal opens an OpenSSH `direct-streamlocal@openssh.com` channel to remoteSocketPath.
func DialStreamLocal(ctx context.Context, client *ssh.Client, remoteSocketPath string) (net.Conn, error) {
	if client == nil {
		return nil, ErrNotConnected
	}
	sock := strings.TrimSpace(remoteSocketPath)
	if sock == "" || strings.ContainsAny(sock, "\x00\r\n") {
		return nil, errors.New("invalid remote unix socket path")
	}
	conn, err := client.DialContext(ctx, "unix", sock)
	if err != nil {
		return nil, fmt.Errorf("open direct-streamlocal %s: %w", sock, err)
	}
	return conn, nil
}

// ListenStreamLocal requests remote Unix domain socket forwarding (`streamlocal-forward@openssh.com`)
// on client for remoteSocketPath and returns a standard net.Listener.
func ListenStreamLocal(client *ssh.Client, remoteSocketPath string) (net.Listener, error) {
	if client == nil {
		return nil, ErrNotConnected
	}
	sock := strings.TrimSpace(remoteSocketPath)
	if sock == "" || strings.ContainsAny(sock, "\x00\r\n") {
		return nil, errors.New("invalid remote bind unix socket path")
	}
	ln, err := client.ListenUnix(sock)
	if err != nil {
		return nil, fmt.Errorf("streamlocal-forward %s failed: %w", sock, err)
	}
	return ln, nil
}

type managedLocalUnixListener struct {
	net.Listener
	path      string
	cleanOnce sync.Once
}

func (l *managedLocalUnixListener) Close() error {
	err := l.Listener.Close()
	l.cleanOnce.Do(func() {
		if st, serr := os.Lstat(l.path); serr == nil && (st.Mode()&os.ModeSocket) != 0 {
			_ = os.Remove(l.path)
		}
	})
	return err
}

func listenLocalUnixSocket(listenFn func(network, address string) (net.Listener, error), rawSocketPath string) (net.Listener, error) {
	sockPath := ExpandPath(rawSocketPath)
	if sockPath == "" || strings.ContainsAny(sockPath, "\x00\r\n") {
		return nil, errors.New("invalid local unix socket path")
	}
	if listenFn != nil {
		return listenFn("unix", sockPath)
	}

	parent := filepath.Dir(sockPath)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return nil, fmt.Errorf("create unix socket directory %s: %w", parent, err)
	}
	if st, err := os.Lstat(sockPath); err == nil {
		if (st.Mode() & os.ModeSocket) == 0 {
			return nil, fmt.Errorf("refusing to overwrite non-socket file %s", sockPath)
		}
		_ = os.Remove(sockPath)
	}

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("listen local unix socket %s: %w", sockPath, err)
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		return nil, fmt.Errorf("chmod 0600 %s: %w", sockPath, err)
	}
	return &managedLocalUnixListener{
		Listener: ln,
		path:     sockPath,
	}, nil
}
