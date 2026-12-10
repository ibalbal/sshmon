package openssh

import (
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"slices"
	"sync"
	"time"
)

type Process struct {
	cmd                   *exec.Cmd
	stdin, stdout, stderr *os.File
	diagnostics           StderrBuffer
	secrets               []string
	done                  chan struct{}
	closeOnce             sync.Once
	waitErr               error
}

func (i Invocation) Start(ctx context.Context, secrets ...string) (*Process, error) {
	if err := ctx.Err(); err != nil {
		i.cleanup()
		return nil, err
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
	err := cmd.Start()
	closeFiles(child[:])
	if err != nil {
		closeFiles(parent[:])
		i.cleanup()
		return nil, err
	}
	p := &Process{cmd: cmd, stdin: parent[0], stdout: parent[1], stderr: parent[2],
		done: make(chan struct{}), secrets: append(slices.Clone(secrets), i.Env[helperTokenEnv])}
	stop := context.AfterFunc(ctx, func() { _ = p.Close() })
	go func() {
		defer stop()
		p.waitErr = cmd.Wait()
		i.cleanup()
		close(p.done)
		// ControlMaster retains copies of the mux client's stdio. An
		// already-blocked reader may not see EOF when the client exits.
		deadline := time.Now().Add(processDrainWindow)
		_ = p.stdout.SetReadDeadline(deadline)
		_ = p.stderr.SetReadDeadline(deadline)
	}()
	return p, nil
}

func (i Invocation) cleanup() {
	if i.Cleanup != nil {
		i.Cleanup()
	}
}

func (p *Process) Stdin() io.WriteCloser { return p.stdin }
func (p *Process) Stdout() io.Reader     { return processOutput{p.stdout, p.done} }
func (p *Process) Stderr() io.Reader {
	return io.TeeReader(processOutput{p.stderr, p.done}, &p.diagnostics)
}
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
// client. Callers drain stderr before waiting to include its diagnostics.
func (p *Process) Wait() (int, error) {
	<-p.done
	code := p.cmd.ProcessState.ExitCode()
	if code < 0 {
		return code, p.waitErr
	}
	return code, ClassifyExit(code, p.diagnostics.String(), p.secrets...)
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
		closeFiles([]*os.File{p.stdin, p.stdout, p.stderr})
		<-p.done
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
