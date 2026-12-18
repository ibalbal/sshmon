package connsvc

import (
	"context"
	"errors"
	"fmt"
	"io"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

// The SSH channel API has no context. A late channel is closed without
// evicting the transport used by the other sessions on this connection.
func openStreamSSHSession(ctx context.Context, pc *sshcore.PooledClient) (*sshcore.Session, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	type result struct {
		session *sshcore.Session
		err     error
	}
	opened := make(chan result)
	go func() {
		sess, err := pc.Client().NewSession()
		select {
		case opened <- result{sess, err}:
		case <-ctx.Done():
			if sess != nil {
				_ = sess.Close()
			}
		}
	}()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case res := <-opened:
		if shouldInvalidateSSHPoolOnSessionError(pc, res.err) {
			pc.Invalidate()
		}
		return res.session, res.err
	}
}

type sshCoreProcess struct {
	session   *sshcore.Session
	stdin     io.WriteCloser
	stdout    io.Reader
	stderr    io.Reader
	subsystem bool
}

func openSSHCoreProcess(ctx context.Context, pc *sshcore.PooledClient, subsystem bool) (_ remoteProcess, err error) {
	sess, err := openStreamSSHSession(ctx, pc)
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { _ = sess.Close() })
	defer stop()
	defer func() {
		if err != nil {
			_ = sess.Close()
			if shouldInvalidateSSHPoolOnSessionError(pc, err) {
				pc.Invalidate()
			}
		}
	}()
	p := &sshCoreProcess{session: sess, subsystem: subsystem}
	if p.stdin, err = sess.StdinPipe(); err != nil {
		return nil, err
	}
	if p.stdout, err = sess.StdoutPipe(); err != nil {
		return nil, err
	}
	if p.stderr, err = sess.StderrPipe(); err != nil {
		return nil, err
	}
	if subsystem {
		if err := sess.RequestSubsystem("sftp"); err != nil {
			return nil, fmt.Errorf("request sftp subsystem: %w", err)
		}
	} else if err = sess.Start("LC_ALL=C sh -s"); err != nil {
		return nil, err
	}
	if err = ctx.Err(); err != nil {
		return nil, err
	}
	if err = pc.Publish(); err != nil {
		return nil, err
	}
	return p, nil
}

func (p *sshCoreProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *sshCoreProcess) Stdout() io.Reader     { return p.stdout }
func (p *sshCoreProcess) Stderr() io.Reader     { return p.stderr }
func (p *sshCoreProcess) Close() error          { return p.session.Close() }

func (p *sshCoreProcess) Wait() (int, error) {
	// x/crypto/ssh RequestSubsystem does not mark Session as started,
	// so Wait cannot provide an exit status. SFTP observes stream EOF.
	if p.subsystem {
		return -1, nil
	}
	err := p.session.Wait()
	var ee *ssh.ExitError
	if errors.As(err, &ee) {
		return ee.ExitStatus(), nil
	}
	if err != nil {
		return 1, err
	}
	return 0, nil
}
