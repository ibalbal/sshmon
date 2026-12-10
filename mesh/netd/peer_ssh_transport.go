package netd

import (
	"context"
	"errors"
	"net"
	"strings"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// DialPeerSubnetTCP opens a fail-closed Mesh SUBNET_TCP stream to targetAddr via peerNodeID
// and adapts it to a standard net.Conn for sshcore.
func (d *Daemon) DialPeerSubnetTCP(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error) {
	peerID := strings.TrimSpace(peerNodeID)
	target := strings.TrimSpace(targetAddr)
	if peerID == "" || target == "" {
		return nil, errors.New("peerNodeId and target address are required")
	}
	qstream, _, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: target,
	})
	if err != nil {
		return nil, err
	}
	return &peerSubnetNetConn{
		trackedStream: qstream,
		daemon:        d,
		peerID:        peerID,
		localAddr:     meshNetAddr("mesh-local"),
		remoteAddr:    meshNetAddr(peerID + "->" + target),
	}, nil
}

// DialPeerHostSSH opens a fail-closed Mesh HOST_SSH stream directly to peerNodeID's local
// loopback SSHD (configured by peerNodeID's own self-policy) and adapts it to net.Conn.
func (d *Daemon) DialPeerHostSSH(ctx context.Context, peerNodeID string) (net.Conn, error) {
	peerID := strings.TrimSpace(peerNodeID)
	if peerID == "" {
		return nil, errors.New("peerNodeId is required")
	}
	qstream, _, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind: proto.StreamHostSSH,
	})
	if err != nil {
		return nil, err
	}
	return &peerSubnetNetConn{
		trackedStream: qstream,
		daemon:        d,
		peerID:        peerID,
		localAddr:     meshNetAddr("mesh-local:0"),
		remoteAddr:    meshNetAddr(net.JoinHostPort(sshcore.HostSSHKnownHostAlias(peerID), "22")),
	}, nil
}

type meshNetAddr string

func (a meshNetAddr) Network() string { return "mesh-quic" }
func (a meshNetAddr) String() string  { return string(a) }

type peerSubnetNetConn struct {
	*trackedStream
	daemon     *Daemon
	peerID     string
	localAddr  net.Addr
	remoteAddr net.Addr
}

func (c *peerSubnetNetConn) LocalAddr() net.Addr  { return c.localAddr }
func (c *peerSubnetNetConn) RemoteAddr() net.Addr { return c.remoteAddr }

func (c *peerSubnetNetConn) Read(p []byte) (int, error) {
	n, err := c.trackedStream.Read(p)
	return n, connPeerPolicyError(err, c.peerGrant)
}

func (c *peerSubnetNetConn) Write(p []byte) (int, error) {
	n, err := c.trackedStream.Write(p)
	return n, connPeerPolicyError(err, c.peerGrant)
}

func (c *peerSubnetNetConn) CloseWrite() error {
	return connPeerPolicyError(c.trackedStream.CloseWrite(), c.peerGrant)
}

func (c *peerSubnetNetConn) MeshLinkType() string {
	if c == nil || c.trackedStream == nil {
		return ""
	}
	return string(c.trackedStream.LinkType())
}
