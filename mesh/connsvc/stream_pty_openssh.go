package connsvc

import (
	"context"
	"os"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type openSSHPTY struct {
	token   string
	service *Service
	grant   *helperGrant
	stderr  *openssh.StderrPipeConsumer
}

func (p *openSSHPTY) matches(entry *session) bool {
	return entry.plan.Candidates[0].Engine == p.grant.plan.Candidates[0].Engine &&
		sameHostedTarget(entry.target, p.grant.target)
}

func (p *openSSHPTY) bind(entry *session) {
	p.service.rebindHelper(entry, p.grant)
}

func (p *openSSHPTY) route(ctx context.Context, done <-chan struct{}) (proto.RouteInfo, bool, error) {
	return p.service.openSSHRoute(ctx, p.grant, done)
}

func (p *openSSHPTY) exitError(code int) error {
	p.stderr.FinishOnExit()
	err := openssh.ClassifyExit(code, p.stderr.Diagnostics())
	return p.service.openSSHExitError(p.grant, code, err)
}

func sameHostedTarget(a, b conn.ConnectionTarget) bool {
	ah, ap, as := conn.TrustName(a)
	bh, bp, bs := conn.TrustName(b)
	return a.ServerID == b.ServerID && a.Host == b.Host && a.Port == b.Port && a.Username == b.Username &&
		a.PeerNodeID == b.PeerNodeID && a.PeerService == b.PeerService && a.SSHConfigAlias == b.SSHConfigAlias &&
		ah == bh && ap == bp && as == bs
}

func (st *activeStream) startHostedOpenSSH(host *ptyhost.Host, caller ptyhost.Caller, opts ptyhost.CreateOptions) (*ptyhost.Session, error) {
	s, entry := st.service, st.ticket.session
	inv, grant, err := s.prepareOpenSSH(st.ctx, entry, "", openssh.PTY, "")
	if err != nil {
		return nil, err
	}
	stderrR, stderrW, err := os.Pipe()
	if err != nil {
		inv.Cleanup()
		return nil, err
	}
	token := inv.Env["AIRTTY_HELPER_TOKEN"]
	consumer := inv.StderrConsumer(stderrR, grant.auth.secretsSnapshot)
	metadata := &openSSHPTY{service: s, grant: grant, stderr: consumer, token: token}
	grant.watchAuth(inv.Master, metadata.stderr.FinishAuthPhase)
	opts.AttachmentMetadata = metadata
	opts.Spec.Command, opts.Spec.Args = inv.Executable, inv.Args
	opts.Spec.ProcessEnv, opts.Spec.Stderr = inv.Environment(opts.Spec.Term), stderrW
	opts.Spec.TerminateProcessOnly = true
	// Transfer ownership before starting the external process. Detaching
	// cancels the prompt binding, while the PTY keeps the business alive.
	s.mu.Lock()
	b := entry.business
	if s.sessions[entry.id] != entry || grant.ctx.Err() != nil {
		s.mu.Unlock()
		_ = stderrW.Close()
		consumer.FinishOnExit()
		inv.Cleanup()
		return nil, context.Canceled
	}
	entry.business = nil
	s.mu.Unlock()
	var pty *ptyhost.Session
	if err = b.owner.Enter(); err == nil {
		pty, err = createHostedPTY(host, caller, opts)
		if err != nil {
			b.owner.Exit()
		}
	}
	_ = stderrW.Close()
	if err != nil {
		metadata.stderr.FinishOnExit()
		inv.Cleanup()
		b.Close()
		return nil, err
	}

	s.mu.Lock()
	grant.processDone = pty.Done()
	s.mu.Unlock()
	terminate := func() { host.TerminateIfMatch(pty.ID(), pty) }
	stop := context.AfterFunc(s.ctx, terminate)
	unlink, err := b.owner.Track(ticketCancellation(terminate))
	b.owner.Exit()
	go func() {
		defer stop()
		<-pty.Done()
		// The process has already exited and retains its exit record for
		// attachments to read; detach the owner-invalidation killer before
		// b.Close() so closing the business does not terminate the session
		// out from under WriteExit.
		if unlink != nil {
			unlink()
		}
		// Unified S4/R4 order: drain & sanitize auth-phase stderr BEFORE revoking grant/secrets!
		metadata.stderr.FinishOnExit()
		inv.Cleanup()
		b.Close()
	}()
	if err != nil {
		return nil, err
	}
	return pty, nil
}
