package connsvc

import (
	"context"
	"errors"
	"strings"
	"sync"

	"sshmon/mesh/conn"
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

func (s *Service) registerOpenSSHMaintenance(ctx context.Context, id string, plan conn.RoutePlan, interactive bool) (context.Context, *session, func(*int, error), error) {
	if err := s.openSSHAvailable(""); err != nil {
		return nil, nil, nil, err
	}
	if strings.TrimSpace(id) == "" {
		var err error
		id, err = newSessionID()
		if err != nil {
			return nil, nil, nil, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ctx.Err() != nil || s.sessions[id] != nil {
		return nil, nil, nil, invalidRequest("session ID is already in use or the service is closed")
	}
	ctx, cancel := context.WithCancel(ctx)
	entry := &session{
		id: id, target: plan.Target, plan: plan, interactive: interactive,
		ctx: ctx, cancel: cancel, close: cancel,
	}
	s.sessions[id] = entry
	s.lifecycle.PublishState(conn.StateEvent{SessionID: id, State: conn.SessionStateConnecting})
	finish := func(code *int, err error) { s.finishOpenSSH(entry, code, err) }
	return ctx, entry, finish, nil
}

func (s *Service) finishOpenSSH(entry *session, code *int, err error) {
	s.mu.Lock()
	if s.sessions[entry.id] == entry {
		if err != nil && !errors.Is(err, context.Canceled) {
			s.lifecycle.FailSession(entry.id, conn.ToAPIError(err, "", targetSecrets(entry.target)...))
		}
		s.removeSessionLocked(entry.id, code)
	}
	s.mu.Unlock()
}

func (s *Service) prepareOpenSSH(ctx context.Context, entry *session, mode openssh.Mode, command string) (_ openssh.Invocation, _ *helperGrant, err error) {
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
	grant, token, err := newHelperGrant(s.ctx, entry)
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	cleanup = func() {
		grant.cancel()
		s.sshWork.Done()
	}
	inv, err := s.masters.Prepare(ctx, openssh.Options{
		Target: entry.target, Mode: mode, Command: command, Trust: s.trust,
		JumpAliases: entry.plan.OpenSSHJumpAliases(),
		Helper: openssh.HelperEnv{
			Executable: s.hooks.Executable, Socket: s.hooks.ControlSocket, Token: token,
		},
	})
	if err != nil {
		return openssh.Invocation{}, nil, err
	}
	releaseInvocation := inv.Cleanup
	cleanup = sync.OnceFunc(func() {
		s.revokeHelper(grant)
		releaseInvocation()
		s.sshWork.Done()
	})
	grant.master = inv.Master
	if err := s.registerHelper(entry, grant); err != nil {
		return openssh.Invocation{}, nil, err
	}
	inv.Cleanup = cleanup
	return inv, grant, nil
}

func (s *Service) startOpenSSHProcess(ctx context.Context, entry *session, subsystem bool) (*recordedOpenSSHProcess, error) {
	mode := openssh.Script
	if subsystem {
		mode = openssh.SFTP
	}
	return s.launchOpenSSH(ctx, entry, mode, "")
}

func (s *Service) launchOpenSSH(ctx context.Context, entry *session, mode openssh.Mode, command string) (*recordedOpenSSHProcess, error) {
	inv, grant, err := s.prepareOpenSSH(ctx, entry, mode, command)
	if err != nil {
		return nil, err
	}
	process, err := inv.Start(ctx, targetSecrets(entry.target)...)
	if err != nil {
		return nil, err
	}
	return &recordedOpenSSHProcess{Process: process, service: s, grant: grant}, nil
}

type recordedOpenSSHProcess struct {
	*openssh.Process
	service *Service
	grant   *helperGrant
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
		return err
	}
	secrets := targetSecrets(grant.target)
	s.mu.Lock()
	failure := grant.failure
	secrets = append(secrets, grant.secrets...)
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
