package connsvc

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"sync/atomic"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/sshcore"
)

// A helperGrant authorizes only one ssh process and its subprocesses.
// Service.mu protects the binding, credentials, diagnostics and processDone.
type helperGrant struct {
	digest [32]byte
	target conn.ConnectionTarget
	plan   conn.RoutePlan
	master *openssh.Master
	ctx    context.Context
	cancel context.CancelFunc

	binding          helperBinding
	processDone      <-chan struct{}
	usedCredentials  map[openSSHCredential]bool
	stagedInlineKeys map[int]string // -1 = target, 0..n-1 = jump hop index (non-secret staged paths)
	failure          error
	auth             *authMaterial
	flight           *conn.ProviderFlight
	passwordPrompts  []atomic.Pointer[string] // jump chain followed by target
	leave            func()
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
		ctx: ctx, cancel: cancel,
		usedCredentials: make(map[openSSHCredential]bool),
		passwordPrompts: make([]atomic.Pointer[string], len(entry.target.JumpChain)+1),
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
	s.bindHelper(grant, entry)
	return nil
}

func (s *Service) rebindHelper(entry *session, grant *helperGrant) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] == entry && s.helperActiveLocked(grant) {
		s.bindHelper(grant, entry)
	}
}

// bind is called with Service.mu held. Cancelling a connection or replacing a
// binding cancels its pending prompts independently of the process grant.
func (s *Service) bindHelper(grant *helperGrant, entry *session) {
	if grant.flight == nil {
		grant.flight = s.prompts.NewProviderFlight(rand.Text(), rand.Text())
	}
	if grant.binding.cancel != nil {
		grant.binding.cancel()
	}
	ctx, cancel := context.WithCancel(entry.ctx)
	if grant.leave == nil || grant.binding.ctx != nil {
		leave := grant.flight.Join(entry.provider, entry.requestID)
		stop := context.AfterFunc(ctx, leave)
		grant.binding = helperBinding{entry.id, entry.interactive, ctx, func() {
			cancel()
			if stop() {
				leave()
			}
		}}
		return
	}
	grant.binding = helperBinding{entry.id, entry.interactive, ctx, cancel}
}

func (grant *helperGrant) clearAuthAll() {
	if grant == nil {
		return
	}
	if grant.leave != nil {
		grant.leave()
	}
	grant.auth.clearAll()
}

func (grant *helperGrant) watchAuth(master *openssh.Master, beforeClear func()) {
	if grant == nil || grant.auth == nil || master == nil {
		return
	}
	master.OnAuthDone(func() {
		if grant.leave != nil {
			grant.leave()
		}
		if master.Authenticated() {
			// The master commits only after all explicit passwords are proven.
			// Complete the flight once with every supplying endpoint.
			var results []sshcore.EndpointAuthResult
			for index := range grant.passwordPrompts {
				if id := grant.passwordPrompts[index].Swap(nil); id != nil {
					results = append(results, sshcore.EndpointAuthResult{Index: index, PromptID: *id, PasswordAccepted: true})
				}
			}
			if len(results) > 0 {
				grant.flight.Authenticated(results)
			}
			if beforeClear != nil {
				beforeClear()
			}
			grant.auth.clearAll()
			return
		}
		grant.auth.releaseCredentials()
	})
}

func (s *Service) revokeHelper(grant *helperGrant) {
	s.mu.Lock()
	if s.helpers[grant.digest] == grant {
		delete(s.helpers, grant.digest)
	}
	grant.cancel()
	if grant.binding.cancel != nil {
		grant.binding.cancel()
		grant.binding = helperBinding{}
	}
	s.mu.Unlock()
	grant.clearAuthAll()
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
