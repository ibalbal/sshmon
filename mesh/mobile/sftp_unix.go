//go:build unix

package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"syscall"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// SFTPOpenRequest configures an in-process SFTP stream bridged over an anonymous POSIX socketpair.
// Supports both standard SSH SFTP (`RequestSubsystem("sftp")`) and Mesh zero-sshd peer self-host SFTP.
type SFTPOpenRequest struct {
	Transport       string                     `json:"transport,omitempty"`
	Connection      *sshcore.ConnectionRequest `json:"connection,omitempty"`
	SSH             *SSHConnectConfig          `json:"ssh,omitempty"`
	PeerNodeID      string                     `json:"peerNodeId,omitempty"`
	IsPeerSelfHost  bool                       `json:"isPeerSelfHost,omitempty"`
	PromptSessionID string                     `json:"promptSessionId,omitempty"`
	SessionID       string                     `json:"sessionId,omitempty"`
	TimeoutSeconds  int                        `json:"timeoutSeconds,omitempty"`
}

type sftpBridgeEndpoint interface {
	io.ReadWriteCloser
}

type closeWriter interface {
	CloseWrite() error
}

func createSFTPSocketPair() (sftpBridgeEndpoint, int, error) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, -1, fmt.Errorf("create SFTP socketpair: %w", err)
	}
	goFD := fds[0]
	peerFD := fds[1]
	syscall.CloseOnExec(goFD)
	syscall.CloseOnExec(peerFD)
	configureSFTPSocketPairFDs(goFD, peerFD)

	goFile := os.NewFile(uintptr(goFD), "sftp-pair")
	if goFile == nil {
		_ = syscall.Close(goFD)
		_ = syscall.Close(peerFD)
		return nil, -1, errors.New("wrap SFTP socketpair fd failed")
	}

	// Prefer net.FileConn so Go's kqueue/epoll netpoller manages non-blocking full-duplex I/O
	// and CloseWrite() half-close cleanly while peerFD remains a standard blocking FD for Swift FileHandle.
	if fc, ferr := net.FileConn(goFile); ferr == nil {
		_ = goFile.Close()
		return fc, peerFD, nil
	}

	// Fallback if net.FileConn is unavailable on a given Unix variant.
	_ = syscall.SetNonblock(goFD, true)
	return goFile, peerFD, nil
}

// OpenSFTPFD connects/reuses a pooled SSH SFTP subsystem (or Mesh PEER_SFTP stream),
// bridges it in background goroutines to an anonymous AF_UNIX/SOCK_STREAM socketpair,
// and returns the peer file descriptor (>= 0) for direct FileHandle I/O in Swift.
func (m *BridgeManager) OpenSFTPFD(reqJSON string) (int32, error) {
	var req SFTPOpenRequest
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		return -1, fmt.Errorf("解析 SFTP 请求失败: %w", err)
	}

	eng := m.getEngineOrNil()
	transport := strings.ToLower(strings.TrimSpace(req.Transport))
	isPeerSelf := transport != "mesh_host_ssh" && (req.IsPeerSelfHost ||
		transport == "mesh_peer" ||
		(req.Connection == nil && req.SSH == nil && strings.TrimSpace(req.PeerNodeID) != ""))

	if isPeerSelf {
		if eng == nil {
			return -1, errors.New("组网引擎尚未初始化，无法建立节点直连 SFTP")
		}
		var connPeerID, sshPeerID string
		if req.Connection != nil {
			connPeerID = req.Connection.PeerNodeID
		}
		if req.SSH != nil {
			sshPeerID = req.SSH.PeerNodeID
		}
		peerID := firstNonEmpty(req.PeerNodeID, sshPeerID, connPeerID)
		if peerID == "" {
			return -1, errors.New("peerNodeId is required for peer self-host SFTP")
		}

		timeout := normalizeTimeout(req.TimeoutSeconds)
		dialCtx, cancelDial := context.WithTimeout(context.Background(), timeout)
		stream, err := eng.OpenPeerSFTP(dialCtx, peerID)
		cancelDial()
		if err != nil {
			return -1, err
		}

		goEp, peerFD, err := createSFTPSocketPair()
		if err != nil {
			_ = stream.Close()
			return -1, err
		}

		go bridgeSFTPReadWriteCloser(goEp, stream)
		return int32(peerFD), nil
	}

	if req.Connection == nil && req.SSH == nil {
		return -1, errors.New("SFTP connection configuration is required")
	}

	var (
		connReq      sshcore.ConnectionRequest
		sshCfg       SSHConnectConfig
		sshPromptSID string
		timeoutSec   int
	)
	if req.Connection != nil {
		connReq = normalizeJumpChain(*req.Connection)
		if req.TimeoutSeconds > 0 && connReq.TimeoutSeconds <= 0 {
			connReq.TimeoutSeconds = req.TimeoutSeconds
		}
		if connReq.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
			connReq.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
		}
		if transport == "mesh_host_ssh" && !sshcore.IsHostSSHRoute(connReq.PeerRoute) {
			connReq.PeerRoute = sshcore.PeerRouteHostSSH
		}
		if strings.TrimSpace(connReq.PoolLane) == "" {
			connReq.PoolLane = sshcore.PoolLaneBulk
		}
		timeoutSec = connReq.TimeoutSeconds
	} else {
		sshCfg = *req.SSH
		if strings.TrimSpace(sshCfg.Transport) == "" && req.Transport != "" {
			sshCfg.Transport = req.Transport
		} else if transport == "mesh_host_ssh" && strings.EqualFold(strings.TrimSpace(sshCfg.Transport), "direct") {
			sshCfg.Transport = req.Transport
		}
		if req.TimeoutSeconds > 0 && sshCfg.TimeoutSeconds <= 0 {
			sshCfg.TimeoutSeconds = req.TimeoutSeconds
		}
		if sshCfg.PeerNodeID == "" && strings.TrimSpace(req.PeerNodeID) != "" {
			sshCfg.PeerNodeID = strings.TrimSpace(req.PeerNodeID)
		}
		if strings.TrimSpace(sshCfg.PoolLane) == "" {
			sshCfg.PoolLane = sshcore.PoolLaneBulk
		}
		timeoutSec = sshCfg.TimeoutSeconds
		sshPromptSID = sshCfg.PromptSessionID
	}

	promptSID := firstNonEmpty(req.PromptSessionID, req.SessionID, sshPromptSID)
	opTimeout := normalizeTimeout(timeoutSec) + 15*time.Second
	if promptSID != "" && opTimeout < 3*time.Minute {
		opTimeout = 3 * time.Minute
	}
	dialCtx, cancelDial := context.WithTimeout(context.Background(), opTimeout)
	defer cancelDial()
	if promptSID != "" {
		defer m.promptBroker().CancelSession(promptSID)
	}

	var (
		plan       conn.RoutePlan
		plannedReq sshcore.ConnectionRequest
		perr       error
	)
	if req.Connection != nil {
		plan, plannedReq, perr = m.planSSHRequest(dialCtx, eng, connReq, req.Transport, conn.StreamKindSFTP)
	} else {
		plan, plannedReq, perr = planSSHConnectConfig(dialCtx, m.planner(eng), sshCfg, conn.StreamKindSFTP)
	}
	if perr != nil {
		return -1, perr
	}
	if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
		return -1, conn.ErrNotDialable
	}

	pc, err := m.sshPool().Acquire(dialCtx, plannedReq, m.sshDialOptions(eng, plannedReq, promptSID))
	if err != nil {
		return -1, err
	}

	sess, err := pc.Client().NewSession()
	if err != nil {
		pc.Invalidate()
		return -1, fmt.Errorf("create SFTP SSH session: %w", err)
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		pc.Release()
		return -1, err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		pc.Release()
		return -1, err
	}
	if err := sess.RequestSubsystem("sftp"); err != nil {
		_ = sess.Close()
		pc.Release()
		return -1, fmt.Errorf("request sftp subsystem: %w", err)
	}

	goEp, peerFD, err := createSFTPSocketPair()
	if err != nil {
		_ = sess.Close()
		pc.Release()
		return -1, err
	}

	go bridgeSFTPSSHSession(pc, sess, stdin, stdout, goEp)
	return int32(peerFD), nil
}

func bridgeSFTPSSHSession(
	pc *sshcore.PooledClient,
	sess *ssh.Session,
	stdin io.WriteCloser,
	stdout io.Reader,
	goEp sftpBridgeEndpoint,
) {
	defer pc.Release()
	defer sess.Close()
	defer goEp.Close()

	inDone := make(chan struct{})
	outDone := make(chan struct{})

	go func() {
		defer close(inDone)
		buf := make([]byte, 64*1024)
		_, err := io.CopyBuffer(stdin, goEp, buf)
		_ = stdin.Close()
		if err != nil {
			_ = sess.Close()
		}
	}()

	go func() {
		defer close(outDone)
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(goEp, stdout, buf)
		if cw, ok := goEp.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}()

	select {
	case <-outDone:
		_ = sess.Close()
		_ = goEp.Close()
		<-inDone
	case <-inDone:
		select {
		case <-outDone:
		case <-time.After(1 * time.Second):
			_ = sess.Close()
			_ = goEp.Close()
			<-outDone
		}
	}
}

func bridgeSFTPReadWriteCloser(goEp sftpBridgeEndpoint, stream io.ReadWriteCloser) {
	defer stream.Close()
	defer goEp.Close()

	inDone := make(chan struct{})
	outDone := make(chan struct{})

	go func() {
		defer close(inDone)
		buf := make([]byte, 64*1024)
		_, err := io.CopyBuffer(stream, goEp, buf)
		_ = stream.Close()
		if err != nil {
			_ = goEp.Close()
		}
	}()

	go func() {
		defer close(outDone)
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(goEp, stream, buf)
		if cw, ok := goEp.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}()

	select {
	case <-outDone:
		_ = stream.Close()
		_ = goEp.Close()
		<-inDone
	case <-inDone:
		select {
		case <-outDone:
		case <-time.After(1 * time.Second):
			_ = stream.Close()
			_ = goEp.Close()
			<-outDone
		}
	}
}
