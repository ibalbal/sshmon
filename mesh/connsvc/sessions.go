package connsvc

import (
	"context"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

// session holds the identity, execution plan and active transport of a ticketed
// connection. Mutable fields are protected by Service.mu. Lifecycle owns the
// current route and state for the same ID.
type session struct {
	id          string
	kind        conn.StreamKind
	target      conn.ConnectionTarget
	plan        conn.RoutePlan
	interactive bool
	ctx         context.Context
	cancel      context.CancelFunc

	provider      conn.ProviderKey
	requestID     string
	pendingTicket string
	business      *sshBusiness
	// openSSHDeclarationKey selects a reusable master within this session’s scope.
	openSSHDeclarationKey string
	close                 func(admin bool)
	ssh                   *sshcore.PooledClient
	hosted                *sshCorePTY
}

func (s *Service) sessionSSH(id string) (*session, *sshcore.PooledClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := s.sessions[id]
	if entry == nil {
		return nil, nil
	}
	if entry.hosted != nil {
		return entry, entry.hosted.client()
	}
	return entry, entry.ssh
}

func (s *Service) removeSessionLocked(id string, exitCode *int) *session {
	entry := s.sessions[id]
	if entry == nil {
		return nil
	}
	if t := s.tickets[entry.pendingTicket]; t != nil {
		t.timer.Stop()

		delete(s.tickets, entry.pendingTicket)
	}
	delete(s.sessions, id)
	entry.cancel()
	s.lifecycle.CloseSession(id, exitCode)
	s.prompts.CancelSession(id)
	return entry
}

func (s *Service) closeSession(id string) bool {
	s.mu.Lock()
	entry := s.removeSessionLocked(id, nil)
	s.mu.Unlock()
	if entry == nil {
		return false
	}
	if entry.close != nil {
		entry.close(true)
	}
	// Reaping a process may release a helper under s.mu.
	entry.business.Close()
	return true
}

func (s *Service) reconnectSession(id string) bool {
	s.mu.Lock()
	entry := s.sessions[id]
	if entry == nil {
		s.mu.Unlock()
		return false
	}
	h := entry.hosted
	s.mu.Unlock()
	if h != nil {
		return s.ptyLifecycle.ReconnectNow(h.id)
	}
	return s.lifecycle.ReconnectNow(id)
}
