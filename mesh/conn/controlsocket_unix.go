//go:build unix && !ios

package conn

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"sshmon/mesh/sshcore"
)

const (
	meshControlTokenHeader = "X-SSHMon-Control-Token"
	meshControlTokenFile   = "control.token"
	meshBridgeLinkHeader   = "X-SSHMon-Link-Type"
)

type meshControlBridgeConn struct {
	net.Conn
	br       *bufio.Reader
	linkType string
}

func (c *meshControlBridgeConn) Read(p []byte) (int, error) {
	return c.br.Read(p)
}

func (c *meshControlBridgeConn) CloseWrite() error {
	if cw, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return nil
}

func (c *meshControlBridgeConn) MeshLinkType() string {
	return c.linkType
}

func resolveMeshControlToken(controlSocket string) string {
	if tok := strings.TrimSpace(os.Getenv("SSHMON_CONTROL_TOKEN")); tok != "" {
		return tok
	}
	sockPath := sshcore.ExpandPath(controlSocket)
	if sockPath == "" {
		return ""
	}
	if raw, err := os.ReadFile(filepath.Join(filepath.Dir(sockPath), meshControlTokenFile)); err == nil {
		return strings.TrimSpace(string(raw))
	}
	return ""
}

func dialMeshControlBridge(ctx context.Context, controlSocket string, pathAndQuery string) (net.Conn, error) {
	sockPath := sshcore.ExpandPath(controlSocket)
	if sockPath == "" {
		return nil, errors.New("mesh control socket path is empty")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("connect mesh control socket %s: %w", sockPath, err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://unix"+pathAndQuery, nil)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	if tok := resolveMeshControlToken(sockPath); tok != "" {
		req.Header.Set(meshControlTokenHeader, tok)
	}

	handshakeDeadline, hasDeadline := ctx.Deadline()
	if !hasDeadline {
		handshakeDeadline = time.Now().Add(10 * time.Second)
	}
	_ = conn.SetDeadline(handshakeDeadline)
	stopCancel := context.AfterFunc(ctx, func() {
		_ = conn.SetDeadline(time.Now())
	})

	if err := req.Write(conn); err != nil {
		stopCancel()
		_ = conn.Close()
		return nil, fmt.Errorf("write mesh bridge request: %w", err)
	}

	br := bufio.NewReaderSize(conn, 32*1024)
	resp, err := http.ReadResponse(br, req)
	if err != nil {
		stopCancel()
		_ = conn.Close()
		return nil, fmt.Errorf("read mesh bridge response: %w", err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
		stopCancel()
		_ = resp.Body.Close()
		_ = conn.Close()
		var errObj struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(body, &errObj) == nil && errObj.Error != "" {
			return nil, errors.New(errObj.Error)
		}
		return nil, fmt.Errorf("mesh bridge failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	stopCancel()
	_ = conn.SetDeadline(time.Time{})

	return &meshControlBridgeConn{
		Conn:     conn,
		br:       br,
		linkType: strings.TrimSpace(resp.Header.Get(meshBridgeLinkHeader)),
	}, nil
}

func dialMeshSubnetOverControlSocket(ctx context.Context, controlSocket, peerNodeID, targetAddr string) (net.Conn, error) {
	q := url.Values{}
	q.Set("peer", strings.TrimSpace(peerNodeID))
	q.Set("target", strings.TrimSpace(targetAddr))
	return dialMeshControlBridge(ctx, controlSocket, "/v1/bridge/tcp?"+q.Encode())
}

func dialMeshHostSSHOverControlSocket(ctx context.Context, controlSocket, peerNodeID string) (net.Conn, error) {
	q := url.Values{}
	q.Set("peer", strings.TrimSpace(peerNodeID))
	return dialMeshControlBridge(ctx, controlSocket, "/v1/bridge/host-ssh?"+q.Encode())
}
