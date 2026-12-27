package connsvc

import (
	"context"
	"sshmon/mesh/sshcore"
	"strconv"
	"sync"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

func (s *Service) initOpenSSH() {
	if !s.hooks.Caps.OpenSSH || s.hooks.Executable == "" || s.hooks.ControlSocket == "" || s.trust.Path() == "" {
		return
	}
	resolver, ok := s.hooks.SSHConfig.(interface{ Executable() string })
	if !ok {
		resolver = conn.NewOpenSSHConfigResolver()
	}
	s.masters, s.masterErr = openssh.NewMasterManager(resolver.Executable(), s.hooks.StateDir)
}

func (s *Service) openSSHAvailable(kind conn.StreamKind) error {
	if s.masterErr != nil {
		return s.masterErr
	}
	if s.masters == nil || (kind == conn.StreamKindPTY && s.hooks.PTYHost == nil) {
		return conn.APIError{
			Code: conn.ErrCodeOpenSSHRequired, Message: "OpenSSH hosting is unavailable",
			Stage: conn.StageRoute,
		}
	}
	return nil
}

func (s *Service) reserveOpenSSH(entry *session) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] != entry || s.ctx.Err() != nil {
		return context.Canceled
	}
	s.sshWork.Add(1)
	return nil
}

func (s *Service) prepareOpenSSH(ctx context.Context, entry *session, lookupKey string, mode openssh.Mode, command string) (openssh.Invocation, *helperGrant, error) {
	return s.prepareScopedOpenSSH(ctx, entry, entry.business, lookupKey, mode, command)
}

func (s *Service) prepareScopedOpenSSH(ctx context.Context, entry *session, b *sshBusiness, lookupKey string, mode openssh.Mode, command string) (_ openssh.Invocation, _ *helperGrant, err error) {
	if b == nil {
		return openssh.Invocation{}, nil, sshcore.ErrScopeInvalidated
	}
	if err := s.checkBusinessEgressForDial(b); err != nil {
		return openssh.Invocation{}, nil, err
	}
	scope, generation, err := b.owner.ExternalScope()
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	if err := s.openSSHAvailable(entry.kind); err != nil {
		return openssh.Invocation{}, nil, err
	}
	if err := s.reserveOpenSSH(entry); err != nil {
		return openssh.Invocation{}, nil, err
	}
	cleanup := s.sshWork.Done
	defer func() {
		if err != nil {
			cleanup()
		}
	}()
	grant, token, err := newHelperGrant(scope, entry)
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	if _, ok := grant.plan.EgressDecision(); !ok && b.req.EgressMode.Valid() {
		grant.plan = grant.plan.WithEgressDecision(bypass.DialEgressDecision{
			Mode:                   b.req.EgressMode,
			AllowPublicDNSFallback: b.req.AllowPublicDNSFallback,
			AllowCoordinatorSTUN:   true,
			CanonicalHostKey:       b.req.CanonicalHostKey,
		})
	}
	cleanup = func() {
		grant.clearAuthAll()
		grant.cancel()
		s.sshWork.Done()
	}
	unlink, err := b.owner.Track(ticketCancellation(grant.cancel))
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	previous := cleanup
	cleanup = func() { unlink(); previous() }
	grant.flight, grant.leave = s.joinAttempt(grant.ctx, b)
	grant.auth = &authMaterial{}
	prep, cancel := grant.requestContext(ctx)
	defer cancel()
	inv, err := s.masters.Prepare(prep, openssh.Options{
		Target: entry.target, Scope: scope, ScopeKey: strconv.FormatUint(generation, 10),
		Identity: func(hop int) (conn.EndpointCredentials, error) { return grant.identity(prep, hop) }, DeclarationKey: lookupKey,
		Mode: mode, Command: command, Trust: s.trust,
		JumpAliases: entry.plan.OpenSSHJumpAliases(),
		Helper: openssh.HelperEnv{
			Executable: s.hooks.Executable, Socket: s.hooks.ControlSocket, Token: token,
		},
	})
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	if inv.Reused {
		grant.clearAuthAll()
	} else {
		grant.auth.setCleanup(inv.CleanupAuth)
		if len(inv.StagedInlineKeys) > 0 {
			grant.stagedInlineKeys = make(map[int]string, len(inv.StagedInlineKeys))
			for k, v := range inv.StagedInlineKeys {
				grant.stagedInlineKeys[k] = v
			}
		}
	}
	if inv.DeclarationKey != "" {
		s.mu.Lock()
		entry.openSSHDeclarationKey = inv.DeclarationKey
		s.mu.Unlock()
	}
	releaseInvocation := inv.Cleanup
	cleanup = sync.OnceFunc(func() {
		unlink()
		s.revokeHelper(grant)
		releaseInvocation()
		s.sshWork.Done()
	})
	grant.master = inv.Master
	if err := s.registerHelper(entry, grant); err != nil {
		return openssh.Invocation{}, nil, err
	}
	inv.Owner = b.owner
	inv.Cleanup = cleanup
	return inv, grant, nil
}

func (s *Service) startOpenSSHProcess(ctx context.Context, entry *session, lookupKey string, subsystem bool) (*recordedOpenSSHProcess, error) {
	mode := openssh.Script
	if subsystem {
		mode = openssh.SFTP
	}
	return s.launchOpenSSH(ctx, entry, lookupKey, mode, "")
}

func (s *Service) launchOpenSSH(ctx context.Context, entry *session, lookupKey string, mode openssh.Mode, command string) (*recordedOpenSSHProcess, error) {
	inv, grant, err := s.prepareOpenSSH(ctx, entry, lookupKey, mode, command)
	if err != nil {
		return nil, err
	}
	process, err := inv.Start(ctx, grant.auth.secretsSnapshot)
	if err != nil {
		grant.clearAuthAll()
		return nil, err
	}
	grant.watchAuth(inv.Master, process.FinishAuthPhase)
	return &recordedOpenSSHProcess{Process: process, service: s, grant: grant, declarationKey: inv.DeclarationKey}, nil
}

type recordedOpenSSHProcess struct {
	*openssh.Process
	service        *Service
	grant          *helperGrant
	declarationKey string
}

func (p *recordedOpenSSHProcess) Wait() (int, error) {
	code, err := p.Process.Wait()
	return code, p.service.openSSHExitError(p.grant, code, err)
}

func (p *recordedOpenSSHProcess) route(ctx context.Context) (proto.RouteInfo, bool, error) {
	return p.service.openSSHRoute(ctx, p.grant, p.Done())
}

func (s *Service) openSSHExitError(grant *helperGrant, code int, err error) error {
	if code != 255 {
		grant.clearAuthAll()
		return err
	}
	secrets := grant.auth.secretsSnapshot()
	grant.clearAuthAll()
	s.mu.Lock()
	failure := grant.failure
	s.mu.Unlock()
	if failure != nil {
		err = failure
	}
	if err != nil {
		return conn.ToAPIError(err, "", secrets...)
	}
	return nil
}

func (s *Service) openSSHRoute(ctx context.Context, grant *helperGrant, done <-chan struct{}) (proto.RouteInfo, bool, error) {
	route, authenticated, err := grant.master.Route(ctx, done)
	if err != nil {
		return proto.RouteInfo{}, false, err
	}
	if route.Kind == "" { // ssh exited before it could dial.
		step := grant.plan.Candidates[0]
		route = proto.RouteInfo{Kind: step.Kind, Engine: step.Engine, Via: step.Via, PeerService: step.PeerService, RTTms: -1}
	}
	route.ObservedAt = s.now().UTC()
	return route, authenticated, nil
}
