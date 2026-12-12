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
	session        *ssh.Session
	input          io.WriteCloser
	stdout, stderr io.Reader
	size           uint32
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
	if err := sshcore.StartInteractiveSession(ctx, pc, session, pc.LastRequest()); err != nil {
		return nil, fmt.Errorf("start remote shell: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return &sshPTYLeg{pc: pc, session: session, input: input, stdout: stdout, stderr: stderr, size: ptySize(opts.Cols, opts.Rows)}, nil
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
	if opts.Cols <= 0 {
		opts.Cols = 80
	}
	if opts.Rows <= 0 {
		opts.Rows = 24
	}
	opts.Term = ptyhost.SanitizeTerm(opts.Term)
	return opts
}

func writePTYStart(fw *frame.Writer, sessionID string, resumed bool, replayFrom, shellGeneration uint64, route proto.RouteInfo) error {
	err := fw.WriteControlJSON(conn.PTYSessionControlMessage{
		Type: conn.PTYControlTypeSession, PTYSessionID: sessionID, Resumed: resumed, ReplayFrom: replayFrom, ShellGeneration: shellGeneration,
	})
	if err != nil {
		return err
	}
	return writePTYRoute(fw, route)
}

func writePTYRoute(fw *frame.Writer, route proto.RouteInfo) error {
	return fw.WriteControlJSON(conn.PTYRouteControlMessage{Type: conn.PTYControlTypeRoute, Route: route})
}
