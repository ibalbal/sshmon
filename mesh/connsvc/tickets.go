package connsvc

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"strings"
	"time"

	"github.com/google/uuid"

	"sshmon/mesh/conn"
)

// ticketTTL is the lifetime of an unused stream ticket.
const ticketTTL = 60 * time.Second

type ticket struct {
	token       string
	session     *session
	kind        conn.StreamKind
	pty         *conn.PTYTicketOptions
	exec        *conn.ExecTicketOptions
	monitor     *conn.MonitorTicketOptions
	interactive bool

	expiresAt time.Time
	timer     *time.Timer
}

func newSessionID() (string, error) {
	id, err := uuid.NewRandom()
	return id.String(), err
}

func (s *Service) issueTicket(req conn.TicketRequest, plan conn.RoutePlan, business *sshBusiness, participants ...conn.ProviderKey) (conn.TicketResponse, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return conn.TicketResponse{}, err
	}
	id, err := newSessionID()
	if err != nil {
		return conn.TicketResponse{}, err
	}
	token := hex.EncodeToString(raw[:])

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ctx.Err(); err != nil {
		return conn.TicketResponse{}, err
	}
	ctx, cancel := context.WithCancel(s.ctx)
	interactive := req.Interactive == nil || *req.Interactive
	entry := &session{
		id: id, kind: req.Kind, target: plan.Target, plan: plan, pendingTicket: token,
		interactive: interactive, ctx: ctx, cancel: cancel, business: business,
	}

	entry.requestID = req.RequestID
	if business != nil {
		entry.provider = business.provider
	} else if len(participants) > 0 {
		entry.provider = participants[0]
	}
	t := &ticket{
		token:       token,
		session:     entry,
		kind:        req.Kind,
		pty:         req.PTY,
		exec:        req.Exec,
		monitor:     req.Monitor,
		interactive: interactive,

		expiresAt: s.now().UTC().Add(ticketTTL),
	}
	t.timer = time.AfterFunc(ticketTTL, func() { s.expireTicket(token) })
	s.sessions[id], s.tickets[token] = entry, t
	s.lifecycle.PublishState(conn.StateEvent{SessionID: id, State: conn.SessionStateConnecting})
	return conn.TicketResponse{
		Ticket: token, SessionID: id, ExpiresAt: t.expiresAt, Plan: plan,
	}, nil
}

type ticketCancellation context.CancelFunc

func (cancel ticketCancellation) Close() error { cancel(); return nil }

// consume grants exactly one stream owner. The session stays registered until
// the stream ends or a client closes it.
func (s *Service) consume(token string, kind conn.StreamKind) (*ticket, error) {
	token = strings.TrimSpace(token)
	s.mu.Lock()
	var release *sshBusiness
	defer func() { s.mu.Unlock(); release.Close() }()
	t := s.tickets[token]
	if t == nil {
		return nil, invalidRequest("invalid or already consumed ticket")
	}
	if !s.now().Before(t.expiresAt) {
		release = s.removeSessionLocked(t.session.id, nil).business
		return nil, invalidRequest("ticket expired")
	}
	if t.kind != kind {
		return nil, invalidRequest("stream kind does not match ticket")
	}
	// Register under the pool lock to catch invalidation even before its
	// deferred cancellation has propagated to the owner context.
	if b := t.session.business; b != nil {
		if err := b.owner.Register(ticketCancellation(t.session.cancel)); err != nil {
			release = s.removeSessionLocked(t.session.id, nil).business
			return nil, sshBusinessError(err)
		}
	}
	t.timer.Stop()
	delete(s.tickets, token)
	t.session.pendingTicket = ""
	return t, nil
}

func (s *Service) expireTicket(token string) {
	s.mu.Lock()
	var release *sshBusiness
	defer func() { s.mu.Unlock(); release.Close() }()
	if t := s.tickets[token]; t != nil {
		release = s.removeSessionLocked(t.session.id, nil).business
	}
}
