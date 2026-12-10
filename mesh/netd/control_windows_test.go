//go:build windows

package netd

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

func dialControl(ctx context.Context, controlSocket string) (net.Conn, error) {
	if strings.TrimSpace(controlSocket) == "" {
		return nil, errors.New("--control-socket is required")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	if addr, isTCP, err := parseLoopbackTCPControlAddr(controlSocket); err != nil {
		return nil, err
	} else if isTCP {
		conn, derr := dialer.DialContext(ctx, "tcp", addr)
		if derr != nil {
			return nil, fmt.Errorf("connect control tcp %s: %w", addr, derr)
		}
		return conn, nil
	}

	sockPath := ExpandPath(controlSocket)
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err == nil {
		return conn, nil
	}

	// Check if listenControl wrote a loopback TCP fallback pointer file at sockPath.
	if raw, rerr := os.ReadFile(sockPath); rerr == nil && len(raw) > 0 && len(raw) < 256 {
		if addr, isTCP, perr := parseLoopbackTCPControlAddr(string(raw)); perr == nil && isTCP {
			if tcpConn, terr := dialer.DialContext(ctx, "tcp", addr); terr == nil {
				return tcpConn, nil
			}
		}
	}
	return nil, fmt.Errorf("connect control socket %s: %w", sockPath, err)
}
