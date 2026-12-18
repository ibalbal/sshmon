package connsvc

import (
	"context"
	"io"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// remoteProcess represents one command or subsystem, independent of its SSH
// engine. Wait reports the remote exit status and any transport failure.
type remoteProcess interface {
	Stdin() io.WriteCloser
	Stdout() io.Reader
	Stderr() io.Reader
	Wait() (int, error)
	Close() error
}

type remoteProcessOpener func(context.Context, bool) (remoteProcess, error)

type remoteLeg struct {
	process remoteProcess
	open    remoteProcessOpener
	pc      *sshcore.PooledClient
	ready   bool
}

func (l *remoteLeg) connect(st *activeStream, route conn.RouteInfo, hooks conn.SessionHooks) {
	if l.ready {
		st.connected(l.pc, route, hooks)
	}
}

func (l *remoteLeg) close() {
	if l == nil {
		return
	}
	_ = l.process.Close()
	if l.pc != nil {
		l.pc.Release()
	}
}

func (st *activeStream) openRemote(ctx context.Context, subsystem bool) (*remoteLeg, conn.RouteInfo, error) {
	entry := st.ticket.session
	s := st.service
	if entry.plan.Candidates[0].Engine == proto.EngineOpenSSH {
		s.mu.Lock()
		lookupKey := entry.openSSHDeclarationKey
		s.mu.Unlock()
		proc, err := s.startOpenSSHProcess(ctx, entry, lookupKey, subsystem)
		if err != nil {
			return nil, conn.RouteInfo{}, err
		}
		route, ready, err := proc.route(ctx)
		if err != nil {
			_ = proc.Close()
			return nil, conn.RouteInfo{}, err
		}
		savedKey := proc.declarationKey
		open := func(ctx context.Context, subsystem bool) (remoteProcess, error) {
			return s.startOpenSSHProcess(ctx, entry, savedKey, subsystem)
		}
		return &remoteLeg{process: proc, open: open, ready: ready}, route, nil
	}
	pc, route, err := st.acquireSSH(ctx)
	if err != nil {
		return nil, conn.RouteInfo{}, err
	}
	leg, err := openSSHCoreLeg(ctx, pc, subsystem)
	return leg, route, err
}

func openSSHCoreLeg(ctx context.Context, pc *sshcore.PooledClient, subsystem bool) (*remoteLeg, error) {
	open := func(ctx context.Context, subsystem bool) (remoteProcess, error) {
		return openSSHCoreProcess(ctx, pc, subsystem)
	}
	proc, err := open(ctx, subsystem)
	if err != nil {
		pc.Release()
		return nil, err
	}
	return &remoteLeg{process: proc, open: open, pc: pc, ready: true}, nil
}

func writeRemoteInput(stdin io.WriteCloser, script string) <-chan struct{} {
	if script != "" && !strings.HasSuffix(script, "\n") {
		script += "\n"
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer stdin.Close()
		_, _ = io.WriteString(stdin, script)
	}()
	return done
}

func drainDiagnostics(proc remoteProcess) <-chan struct{} {
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = io.Copy(io.Discard, proc.Stderr())
	}()
	return done
}

func remoteExitCode(code int) *int {
	if code < 0 {
		return nil
	}
	return &code
}
