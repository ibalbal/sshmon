package connsvc

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

var errPTYClientDone = errors.New("PTY client disconnected")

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

type sshPTYBridge struct {
	ctx    context.Context
	cancel context.CancelCauseFunc
	wire   net.Conn
	writer *frame.Writer
	ready  atomic.Bool
	leg    atomic.Pointer[sshPTYLeg]
	size   atomic.Uint32
	output func()
	done   chan struct{}
}

func newSSHPTYBridge(ctx context.Context, wire net.Conn, opts conn.PTYTicketOptions, output func()) *sshPTYBridge {
	ctx, cancel := context.WithCancelCause(ctx)
	b := &sshPTYBridge{ctx: ctx, cancel: cancel, wire: wire, writer: frame.NewWriter(wire), output: output, done: make(chan struct{})}
	b.size.Store(ptySize(opts.Cols, opts.Rows))
	context.AfterFunc(ctx, func() { _ = wire.Close() })
	go b.readInput()
	return b
}

func (b *sshPTYBridge) readInput() {
	defer close(b.done)
	r := bufio.NewReaderSize(b.wire, frame.DataChunk)
	scratch := make([]byte, 0, 4096)
	for b.ctx.Err() == nil {
		kind, payload, next, err := frame.ReadInto(r, scratch)
		scratch = next
		if err != nil {
			switch {
			case errors.Is(err, io.EOF), errors.Is(err, net.ErrClosed), errors.Is(err, io.ErrUnexpectedEOF):
				b.cancel(errPTYClientDone)
			default:
				b.cancel(invalidRequest("invalid PTY input frame"))
			}
			return
		}
		switch kind {
		case proto.PTYFrameClose, proto.PTYFrameDetach:
			b.cancel(errPTYClientDone)
			return
		case proto.PTYFrameResize:
			var resize proto.PTYResizePayload
			if json.Unmarshal(payload, &resize) == nil && resize.Cols > 0 && resize.Rows > 0 {
				b.size.Store(ptySize(int(resize.Cols), int(resize.Rows)))
				if leg := b.leg.Load(); leg != nil {
					_ = leg.session.WindowChange(int(resize.Rows), int(resize.Cols))
				}
			}
		case proto.PTYFrameData:
			if leg := b.leg.Load(); leg != nil && len(payload) > 0 {
				_, _ = leg.input.Write(payload)
			}
		case proto.PTYFramePing:
			if b.ready.Load() {
				_ = b.writer.WritePong()
			}
		}
	}
}

func (b *sshPTYBridge) stop() {
	b.cancel(context.Canceled)
	_ = b.wire.Close()
	<-b.done
}

func (b *sshPTYBridge) runLeg(leg *sshPTYLeg) (int, error) {
	b.leg.Store(leg)
	defer b.leg.Store(nil)
	if size := b.size.Load(); size != leg.size {
		_ = leg.session.WindowChange(int(uint16(size)), int(size>>16))
	}
	stop := context.AfterFunc(b.ctx, func() {
		_ = leg.session.Close()
	})
	defer stop()

	var pumps sync.WaitGroup
	for _, rd := range []io.Reader{leg.stdout, leg.stderr} {
		pumps.Add(1)
		go func() {
			defer pumps.Done()
			_, _ = io.Copy(ptyFrameOutput{bridge: b}, rd)
		}()
	}
	pumps.Wait()
	err := leg.session.Wait()
	var exited *ssh.ExitError
	switch {
	case err == nil:
		return 0, nil
	case errors.As(err, &exited):
		return exited.ExitStatus(), nil
	default:
		return 1, err
	}
}

type ptyFrameOutput struct{ bridge *sshPTYBridge }

func (w ptyFrameOutput) Write(data []byte) (int, error) {
	w.bridge.output()
	if err := w.bridge.writer.WriteData(data); err != nil {
		w.bridge.cancel(errPTYClientDone)
		return 0, err
	}
	return len(data), nil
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

func writePTYStart(fw *frame.Writer, sessionID string, resumed bool, route proto.RouteInfo) error {
	err := fw.WriteControlJSON(conn.PTYSessionControlMessage{
		Type: conn.PTYControlTypeSession, PTYSessionID: sessionID, Resumed: resumed,
	})
	if err != nil {
		return err
	}
	return writePTYRoute(fw, route)
}

func writePTYRoute(fw *frame.Writer, route proto.RouteInfo) error {
	return fw.WriteControlJSON(conn.PTYRouteControlMessage{Type: conn.PTYControlTypeRoute, Route: route})
}
