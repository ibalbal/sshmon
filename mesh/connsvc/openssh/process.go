package openssh

import (
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"time"

	"sshmon/mesh/sshcore"
)

type Process struct {
	cmd           *exec.Cmd
	input         io.WriteCloser
	stdin, stdout *os.File
	stderr        *os.File
	stderrPipe    *StderrPipeConsumer

	done      chan struct{}
	closeOnce sync.Once
	waitErr   error
}

// Start launches the prepared OpenSSH process and immediately begins draining
// stderr via the unified StderrPipeConsumer, strictly separating auth-phase
// stderr from post-auth stderr (S4 / R4).
func (i Invocation) Start(ctx context.Context, authSecrets func() []string) (*Process, error) {
	if err := ctx.Err(); err != nil {
		i.cleanup()
		return nil, err
	}
	if i.Owner == nil {
		i.cleanup()
		return nil, sshcore.ErrScopeInvalidated
	}
	cmd := exec.Command(i.Executable, i.Args...)
	cmd.Env = i.Environment("")
	var parent [3]*os.File
	var child [3]*os.File
	for idx := range parent {
		read, write, err := os.Pipe()
		if err != nil {
			closeFiles(parent[:])
			closeFiles(child[:])
			i.cleanup()
			return nil, err
		}
		if idx == 0 {
			parent[idx], child[idx] = write, read
		} else {
			parent[idx], child[idx] = read, write
		}
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = child[0], child[1], child[2]
	if err := i.Owner.Enter(); err != nil {
		closeFiles(child[:])
		closeFiles(parent[:])
		i.cleanup()
		return nil, err
	}
	defer i.Owner.Exit()
	stderr := i.StderrConsumer(parent[2], authSecrets)
	err := cmd.Start()
	closeFiles(child[:])
	if err != nil {
		stderr.FinishOnExit()
		closeFiles(parent[:])
		i.cleanup()
		return nil, err
	}
	p := &Process{
		cmd:        cmd,
		stdin:      parent[0],
		input:      i.Owner.CommandInput(parent[0]),
		stdout:     parent[1],
		stderr:     parent[2],
		stderrPipe: stderr,
		done:       make(chan struct{}),
	}

	stop := context.AfterFunc(ctx, func() { _ = p.Close() })
	go func() {
		defer stop()
		p.waitErr = cmd.Wait()
		// ControlMaster retains copies of the mux client's stdio. Set a short
		// drain deadline synchronized with stderrMu so FinishAuthPhase cannot clear it.
		deadline := time.Now().Add(processDrainWindow)
		_ = p.stdout.SetReadDeadline(deadline)
		p.stderrPipe.MarkExited(deadline)
		// Unified S4 cleanup order:
		// (1) finish draining auth-phase stderr & sanitize + zero raw buffer,
		// (2) ONLY THEN invoke i.cleanup() (which revokes helper grant & clears secrets),
		// (3) ONLY THEN close(p.done) to expose Wait() / exit diagnostics.
		<-p.stderrPipe.Done()
		p.stderrPipe.ReleaseAuthSecretsProvider()
		i.cleanup()
		close(p.done)
	}()
	unlink, err := i.Owner.Track(p)
	if err != nil {
		return nil, err
	}
	go func() { <-p.done; unlink() }()
	return p, nil
}

// FinishAuthPhase drains and sanitizes all auth-phase stderr and drops the
// auth secret provider reference before callers release helper grants/secrets (S4).
func (p *Process) FinishAuthPhase() {
	if p == nil {
		return
	}
	p.stderrPipe.FinishAuthPhase()
}

// SanitizeAndReleaseAuthSecrets finishes auth-phase stderr sanitization and
// drops the auth secret provider reference.
func (p *Process) SanitizeAndReleaseAuthSecrets() {
	p.FinishAuthPhase()
}

func (i Invocation) cleanup() {
	if i.Cleanup != nil {
		i.Cleanup()
	}
}

func (p *Process) Stdin() io.WriteCloser { return p.input }
func (p *Process) Stdout() io.Reader     { return processOutput{p.stdout, p.done} }
func (p *Process) Stderr() io.Reader     { return p.stderrPipe.Reader() }
func (p *Process) Done() <-chan struct{} { return p.done }

// MuxClientExitGrace bounds SFTP teardown after stdout closes. ControlMaster
// can retain copies of the mux client's stdio, so EOF and process exit can
// arrive separately while the opposite relay direction remains blocked.
const MuxClientExitGrace = 2 * time.Second

const processDrainWindow = 50 * time.Millisecond

type processOutput struct {
	file *os.File
	done <-chan struct{}
}

func (output processOutput) Read(buf []byte) (int, error) {
	select {
	case <-output.done:
		// Try every queued byte even if downstream writes delayed this read.
		_ = output.file.SetReadDeadline(time.Now().Add(processDrainWindow))
	default:
	}
	n, err := output.file.Read(buf)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return n, io.EOF
	}
	return n, err
}

// Wait returns a normal remote exit status or an error from the local SSH
// client. Auth-phase stderr has already been drained and sanitized before
// p.done closes.
func (p *Process) Wait() (int, error) {
	<-p.done
	code := p.cmd.ProcessState.ExitCode()
	if code < 0 {
		return code, p.waitErr
	}
	return code, ClassifyExit(code, p.stderrPipe.Diagnostics())
}

func (p *Process) Close() error {
	p.closeOnce.Do(func() {
		select {
		case <-p.done:
		default:
			// OpenSSH's background master may still depend on ProxyCommand,
			// which OpenSSH starts before detaching into a new process group.
			// Stop this command's mux client without signalling those helpers.
			_ = p.cmd.Process.Kill()
		}
		_ = p.stdin.Close()
		_ = p.stdout.Close()
		// Wait for p.done (which waits for stderr drain + sanitize + cleanup) BEFORE closing p.stderr!
		<-p.done
		_ = p.stderr.Close()
	})
	return nil
}

func closeFiles(files []*os.File) {
	for _, file := range files {
		if file != nil {
			_ = file.Close()
		}
	}
}
