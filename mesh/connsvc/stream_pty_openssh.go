package connsvc

import (
	"context"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type openSSHPTY struct {
	service *Service
	grant   *helperGrant
	stderr  openssh.StderrBuffer
	token   string // Redact the helper credential from process diagnostics.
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
	secrets := append(targetSecrets(p.grant.target), p.token)
	err := openssh.ClassifyExit(code, p.stderr.String(), secrets...)
	return p.service.openSSHExitError(p.grant, code, err)
}

func sameHostedTarget(a, b conn.Target) bool {
	ah, ap, as := conn.TrustName(a)
	bh, bp, bs := conn.TrustName(b)
	return a.ServerID == b.ServerID && a.Host == b.Host && a.Port == b.Port && a.Username == b.Username &&
		a.PeerNodeID == b.PeerNodeID && a.PeerService == b.PeerService && a.SSHConfigAlias == b.SSHConfigAlias &&
		ah == bh && ap == bp && as == bs
}

func (st *activeStream) startHostedOpenSSH(host *ptyhost.Host, caller ptyhost.Caller, opts ptyhost.CreateOptions) (*ptyhost.Session, error) {
	s, entry := st.service, st.ticket.session
	inv, grant, err := s.prepareOpenSSH(st.ctx, entry, openssh.PTY, "")
	if err != nil {
		return nil, err
	}
	metadata := &openSSHPTY{service: s, grant: grant, token: inv.Env["AIRTTY_HELPER_TOKEN"]}
	opts.AttachmentMetadata, opts.LocalOnly = metadata, true
	opts.Spec.Command, opts.Spec.Args = inv.Executable, inv.Args
	opts.Spec.ProcessEnv, opts.Spec.Stderr = inv.Environment(opts.Spec.Term), &metadata.stderr
	opts.Spec.TerminateProcessOnly = true
	pty, err := createHostedPTY(host, caller, opts)
	if err != nil {
		inv.Cleanup()
		return nil, err
	}

	s.mu.Lock()
	grant.processDone = pty.Done()
	s.mu.Unlock()
	stop := context.AfterFunc(s.ctx, func() { host.TerminateIfMatch(pty.ID(), pty) })
	go func() {
		defer stop()
		<-pty.Done()
		inv.Cleanup()
	}()
	return pty, nil
}
