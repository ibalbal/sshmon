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
	session   *session
	request   conn.TicketRequest
	lane      conn.Lane
	expiresAt time.Time
	timer     *time.Timer
}

func newSessionID() (string, error) {
	id, err := uuid.NewRandom()
	return id.String(), err
}

func (s *Service) issueTicket(req conn.TicketRequest, plan conn.RoutePlan) (conn.TicketResponse, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return conn.TicketResponse{}, err
	}
	id, err := newSessionID()
	if err != nil {
		return conn.TicketResponse{}, err
	}
	token := hex.EncodeToString(raw[:])
	lane := conn.LaneBulk
	if req.Kind == conn.StreamKindPTY {
		lane = conn.LaneInteractive
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ctx.Err(); err != nil {
		return conn.TicketResponse{}, err
	}
	ctx, cancel := context.WithCancel(s.ctx)
	entry := &session{
		id: id, kind: req.Kind, target: plan.Target, plan: plan, pendingTicket: token,
		interactive: req.Interactive == nil || *req.Interactive, ctx: ctx, cancel: cancel,
	}
	t := &ticket{
		session: entry, request: req, lane: lane,
		expiresAt: s.now().UTC().Add(ticketTTL),
	}
	t.timer = time.AfterFunc(ticketTTL, func() { s.expireTicket(token) })
	s.sessions[id], s.tickets[token] = entry, t
	s.lifecycle.PublishState(conn.StateEvent{SessionID: id, State: conn.SessionStateConnecting})
	return conn.TicketResponse{
		Ticket: token, SessionID: id, ExpiresAt: t.expiresAt, Plan: plan,
	}, nil
}

// consume grants exactly one stream owner. The session stays registered until
// the stream ends or a client closes it.
func (s *Service) consume(token string, kind conn.StreamKind) (*ticket, error) {
	token = strings.TrimSpace(token)
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.tickets[token]
	if t == nil {
		return nil, invalidRequest("invalid or already consumed ticket")
	}
	if !s.now().Before(t.expiresAt) {
		s.removeSessionLocked(t.session.id, nil)
		return nil, invalidRequest("ticket expired")
	}
	if t.request.Kind != kind {
		return nil, invalidRequest("stream kind does not match ticket")
	}
	t.timer.Stop()
	delete(s.tickets, token)
	t.session.pendingTicket = ""
	return t, nil
}

func (s *Service) expireTicket(token string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t := s.tickets[token]; t != nil {
		s.removeSessionLocked(t.session.id, nil)
	}
}
