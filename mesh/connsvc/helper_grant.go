package connsvc

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
)

// A helperGrant authorizes only one ssh process and its subprocesses.
// Service.mu protects the binding, credentials, diagnostics and processDone.
type helperGrant struct {
	digest [32]byte
	target conn.Target
	plan   conn.RoutePlan
	kind   conn.StreamKind
	master *openssh.Master
	ctx    context.Context
	cancel context.CancelFunc

	binding         helperBinding
	processDone     <-chan struct{}
	usedCredentials map[openSSHCredential]bool
	failure         error
	secrets         []string
}

type helperBinding struct {
	sessionID   string
	interactive bool
	ctx         context.Context
	cancel      context.CancelFunc
}

type openSSHCredential struct {
	kind string
	hop  int
}

func newHelperGrant(ctx context.Context, entry *session) (*helperGrant, string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return nil, "", err
	}
	token := hex.EncodeToString(raw[:])
	ctx, cancel := context.WithCancel(ctx)
	return &helperGrant{
		digest: sha256.Sum256([]byte(token)), target: entry.target, plan: entry.plan,
		kind: entry.kind, ctx: ctx, cancel: cancel,
		usedCredentials: make(map[openSSHCredential]bool),
	}, token, nil
}

// registerHelper runs after master acquisition, with no Master lock held.
func (s *Service) registerHelper(entry *session, grant *helperGrant) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] != entry || entry.pendingTicket != "" || grant.ctx.Err() != nil {
		return context.Canceled
	}
	s.helpers[grant.digest] = grant
	grant.bind(entry)
	return nil
}

func (s *Service) rebindHelper(entry *session, grant *helperGrant) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] == entry && s.helperActiveLocked(grant) {
		grant.bind(entry)
	}
}

// bind is called with Service.mu held. Cancelling a connection or replacing a
// binding cancels its pending prompts independently of the process grant.
func (grant *helperGrant) bind(entry *session) {
	if grant.binding.cancel != nil {
		grant.binding.cancel()
	}
	ctx, cancel := context.WithCancel(entry.ctx)
	grant.binding = helperBinding{entry.id, entry.interactive, ctx, cancel}
}

func (s *Service) revokeHelper(grant *helperGrant) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.helpers[grant.digest] == grant {
		delete(s.helpers, grant.digest)
	}
	grant.cancel()
	if grant.binding.cancel != nil {
		grant.binding.cancel()
		grant.binding = helperBinding{}
	}
}

func (s *Service) helperActiveLocked(grant *helperGrant) bool {
	if s.helpers[grant.digest] != grant || grant.ctx.Err() != nil {
		return false
	}
	select {
	case <-grant.processDone:
		return false
	default:
		return true
	}
}

func (s *Service) helperBinding(grant *helperGrant) helperBinding {
	s.mu.Lock()
	defer s.mu.Unlock()
	if grant.binding.ctx != nil && grant.binding.ctx.Err() == nil {
		return grant.binding
	}
	return helperBinding{}
}

func (grant *helperGrant) requestContext(ctx context.Context) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(grant.ctx, cancel)
	if grant.ctx.Err() != nil {
		cancel()
	}
	return ctx, func() { stop(); cancel() }
}
