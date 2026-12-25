package connsvc

import (
	"context"
	"fmt"
	"io"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

type sshPTYLeg struct {
	pc             *sshcore.PooledClient
	session        *sshcore.Session
	input          io.WriteCloser
	stdout, stderr io.Reader
	size           uint32
	applied        uint32
	gen            uint64
}

func openSSHPTYLeg(ctx context.Context, pc *sshcore.PooledClient, opts conn.PTYTicketOptions) (_ *sshPTYLeg, retErr error) {
	defer func() {
		if retErr != nil {
			if shouldInvalidateSSHPoolOnSessionError(pc, retErr) {
				pc.Invalidate()
			}
			pc.Release()
		}
	}()
	session, err := openStreamSSHSession(ctx, pc)
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { _ = session.Close() })
	defer stop()
	defer func() {
		if retErr != nil {
			_ = session.Close()
		}
	}()
	modes := ssh.TerminalModes{ssh.ECHO: 1, ssh.TTY_OP_ISPEED: 115200, ssh.TTY_OP_OSPEED: 115200}
	if err := session.RequestPty(opts.Term, opts.Rows, opts.Cols, modes); err != nil {
		return nil, fmt.Errorf("request remote PTY: %w", err)
	}
	input, err := session.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := session.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr, err := session.StderrPipe()
	if err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err := sshcore.StartInteractiveSession(ctx, pc, session, pc.Meta()); err != nil {
		return nil, fmt.Errorf("start remote shell: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	size := ptySize(opts.Cols, opts.Rows)
	return &sshPTYLeg{pc: pc, session: session, input: input, stdout: stdout, stderr: stderr, size: size, applied: size}, nil
}

func (leg *sshPTYLeg) close() {
	_ = leg.session.Close()
	leg.pc.Release()
}

func ptySize(cols, rows int) uint32 { return uint32(cols)<<16 | uint32(rows) }

func ptyOptions(req *conn.PTYTicketOptions) conn.PTYTicketOptions {
	var opts conn.PTYTicketOptions
	if req != nil {
		opts = *req
	}
	if opts.Cols < 2 {
		opts.Cols = 80
	}
	if opts.Rows < 1 {
		opts.Rows = 24
	}
	opts.Term = ptyhost.SanitizeTerm(opts.Term)
	return opts
}

func controlStateFromOpenResponse(resp proto.StreamOpenResponse) (proto.PTYControlState, error) {
	state := proto.PTYControlState{
		Role:                 resp.Role,
		WriteMode:            resp.WriteMode,
		ControllerDeviceName: resp.ControllerDeviceName,
		ControlLease:         resp.ControlLease,
	}
	if !state.Valid() {
		return proto.PTYControlState{}, invalidRequest("missing or invalid PTY control state")
	}
	return state, nil
}

func writePTYStart(
	fw *frame.Writer,
	sessionID string,
	resumed bool,
	replayFrom, replayUntil, shellGeneration uint64,
	control proto.PTYControlState,
	accessScope proto.PTYAccessScope,
	route proto.RouteInfo,
) error {
	// A subsequent route failure cannot undo a delivered session frame.
	err := fw.WriteControlJSON(conn.PTYSessionControlMessage{
		Type:            conn.PTYControlTypeSession,
		PTYSessionID:    sessionID,
		Resumed:         resumed,
		ReplayFrom:      replayFrom,
		ReplayUntil:     replayUntil,
		ShellGeneration: shellGeneration,
		Control:         control,
		AccessScope:     accessScope,
	})
	if err != nil {
		return err
	}
	return writePTYRoute(fw, route)
}

func writePTYReplayBoundary(fw *frame.Writer, currentOffset, shellGeneration uint64, control proto.PTYControlState) error {
	return fw.WriteControlJSON(conn.PTYReplayBoundaryControlMessage{
		Type:            conn.PTYControlTypeReplayBoundary,
		CurrentOffset:   currentOffset,
		ShellGeneration: shellGeneration,
		Control:         control,
	})
}

func writePTYRoute(fw *frame.Writer, route proto.RouteInfo) error {
	return fw.WriteControlJSON(conn.PTYRouteControlMessage{Type: conn.PTYControlTypeRoute, Route: route})
}
