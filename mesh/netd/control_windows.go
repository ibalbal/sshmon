//go:build windows

package netd

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
)

// parseLoopbackTCPControlAddr parses explicit loopback TCP control endpoints
// ("tcp://127.0.0.1:<port>" or "127.0.0.1:<port>"). Non-loopback TCP addresses are rejected.
func parseLoopbackTCPControlAddr(controlSocket string) (addr string, isTCP bool, err error) {
	s := strings.TrimSpace(controlSocket)
	if strings.HasPrefix(strings.ToLower(s), "tcp://") {
		addr = strings.TrimSpace(s[len("tcp://"):])
		isTCP = true
	} else if strings.HasPrefix(s, "127.0.0.1:") || strings.HasPrefix(s, "[::1]:") {
		addr = s
		isTCP = true
	}
	if !isTCP {
		return "", false, nil
	}
	host, port, serr := net.SplitHostPort(addr)
	if serr != nil || port == "" {
		return "", true, fmt.Errorf("invalid tcp control address %q", controlSocket)
	}
	if !strings.EqualFold(host, "localhost") {
		ip, perr := netip.ParseAddr(strings.Trim(host, "[]"))
		if perr != nil || !ip.IsLoopback() {
			return "", true, fmt.Errorf("security error: control tcp address %q must be loopback", controlSocket)
		}
	}
	return addr, true, nil
}

// listenControl opens a local control listener on Windows.
//   - If controlSocket is "tcp://127.0.0.1:<port>" (or "127.0.0.1:<port>"), binds loopback TCP and requires X-SSHMon-Control-Token.
//   - Otherwise prefers native Windows 10 1803+ AF_UNIX ("unix") socket, skipping POSIX chmod 0600.
//   - If AF_UNIX is unavailable on the host, safely falls back to loopback TCP 127.0.0.1:0 (token-protected)
//     and records "tcp://127.0.0.1:<port>" at controlSocket for control clients.
func listenControl(controlSocket string) (net.Listener, bool, error) {
	if strings.TrimSpace(controlSocket) == "" {
		return nil, false, errors.New("empty control socket path")
	}
	if addr, isTCP, err := parseLoopbackTCPControlAddr(controlSocket); err != nil {
		return nil, false, err
	} else if isTCP {
		ln, lerr := net.Listen("tcp", addr)
		if lerr != nil {
			return nil, false, fmt.Errorf("listen loopback control %s: %w", addr, lerr)
		}
		return ln, true, nil
	}

	sockPath := ExpandPath(controlSocket)
	parentDir := filepath.Dir(sockPath)
	if err := EnsureSecureDir(parentDir); err != nil {
		return nil, false, err
	}
	_ = os.Remove(sockPath)

	if ln, err := net.Listen("unix", sockPath); err == nil {
		return ln, false, nil
	} else {
		// Safe fallback to token-authenticated loopback TCP if AF_UNIX fails.
		tcpLn, terr := net.Listen("tcp", "127.0.0.1:0")
		if terr != nil {
			return nil, false, fmt.Errorf("listen control socket %s: %w (tcp fallback failed: %v)", sockPath, err, terr)
		}
		endpoint := "tcp://" + tcpLn.Addr().String()
		if werr := WriteSecureFile(sockPath, []byte(endpoint+"\n")); werr != nil {
			_ = tcpLn.Close()
			return nil, false, fmt.Errorf("write control fallback endpoint %s: %w", sockPath, werr)
		}
		return &fallbackEndpointListener{Listener: tcpLn, pointerPath: sockPath}, true, nil
	}
}

// fallbackEndpointListener removes the endpoint pointer file it wrote when it
// closes. A native AF_UNIX listener already unlinks its own socket on Close.
type fallbackEndpointListener struct {
	net.Listener
	pointerPath string
}

func (l *fallbackEndpointListener) Close() error {
	err := l.Listener.Close()
	_ = os.Remove(l.pointerPath)
	return err
}
