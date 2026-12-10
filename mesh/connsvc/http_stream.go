package connsvc

import (
	"context"
	"errors"
	"net"
	"net/http"
	"strings"
	"sync/atomic"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

type activeStream struct {
	service *Service
	ctx     context.Context
	wire    net.Conn
	ticket  *ticket
	admin   atomic.Bool
}

type streamHandler func(*activeStream) (*int, error)

func (s *Service) handleStream(w http.ResponseWriter, r *http.Request) {
	q, ok := query(w, r, "ticket")
	if !ok || !requireNoBody(w, r) {
		return
	}
	kind := conn.StreamKind(r.PathValue("kind"))
	if !kind.Valid() || strings.TrimSpace(q.Get("ticket")) == "" {
		writeError(w, invalidRequest("valid stream kind and ticket are required"))
		return
	}
	if !hasUpgradeToken(r.Header.Values("Connection"), "upgrade") ||
		!hasUpgradeToken(r.Header.Values("Upgrade"), "sshmon-bridge") {
		writeError(w, invalidRequest("sshmon-bridge upgrade is required"))
		return
	}
	t, err := s.consume(q.Get("ticket"), kind)
	if err != nil {
		writeError(w, err)
		return
	}
	s.serveStream(w, r, t)
}

func (s *Service) serveStream(w http.ResponseWriter, r *http.Request, t *ticket) {
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	st := &activeStream{service: s, ctx: ctx, ticket: t}
	var exitCode *int
	var streamErr error
	defer func() { st.finish(exitCode, streamErr) }()

	// Register cancellation before upgrading, so an administrative close during
	// the handshake can also prevent the stream's remote operation from starting.
	s.mu.Lock()
	if s.sessions[t.session.id] != t.session {
		s.mu.Unlock()
		writeError(w, sessionNotFound())
		return
	}
	t.session.close = func() {
		st.admin.Store(true)
		cancel()
	}
	s.mu.Unlock()

	wire, err := upgradeStream(w)
	if err != nil {
		if errors.Is(err, http.ErrNotSupported) {
			writeJSON(w, http.StatusBadGateway, conn.ToAPIError(err, conn.StageChannel))
		}
		streamErr = err
		return
	}
	st.wire = wire
	defer wire.Close()
	stop := context.AfterFunc(ctx, func() { _ = wire.Close() })
	defer stop()
	if ctx.Err() == nil {
		exitCode, streamErr = s.streamHandler(t)(st)
	}
}

func (s *Service) streamHandler(t *ticket) streamHandler {
	step := t.session.plan.Candidates[0]
	switch t.request.Kind {
	case conn.StreamKindPTY:
		switch {
		case step.Kind == proto.RouteLocal:
			return func(st *activeStream) (*int, error) { return s.streamHostedPTY(st, createHostedPTY) }
		case step.Engine == proto.EngineOpenSSH:
			return func(st *activeStream) (*int, error) { return s.streamHostedPTY(st, st.startHostedOpenSSH) }
		case step.Engine == proto.EngineNetd:
			return s.streamPeerPTY
		default:
			return s.streamSSHPTY
		}
	case conn.StreamKindExec:
		return s.streamExec
	case conn.StreamKindSFTP:
		if step.Engine == proto.EngineNetd {
			return s.streamPeerSFTP
		}
		return s.streamSFTP
	default:
		return s.streamMonitor
	}
}

func hasUpgradeToken(values []string, want string) bool {
	for _, value := range values {
		for token := range strings.SplitSeq(value, ",") {
			if strings.EqualFold(strings.TrimSpace(token), want) {
				return true
			}
		}
	}
	return false
}

func (st *activeStream) adminClosed() bool { return st.admin.Load() }

func (st *activeStream) finish(exitCode *int, err error) {
	s, id := st.service, st.ticket.session.id
	s.mu.Lock()
	if s.sessions[id] == st.ticket.session {
		if err != nil && st.ctx.Err() == nil {
			s.lifecycle.FailSession(id, st.apiError(err))
		}
		s.removeSessionLocked(id, exitCode)
	}
	s.mu.Unlock()
}
