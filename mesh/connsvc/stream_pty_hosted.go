package connsvc

import (
	"context"
	"errors"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type hostedPTY interface {
	matches(*session) bool
	bind(*session)
	route(context.Context, <-chan struct{}) (proto.RouteInfo, bool, error)
	exitError(int) error
}

type hostedPTYStarter func(*ptyhost.Host, ptyhost.Caller, ptyhost.CreateOptions) (*ptyhost.Session, error)

type localHostedPTY struct {
	now func() time.Time
}

func (localHostedPTY) matches(entry *session) bool {
	return entry.plan.Candidates[0].Kind == proto.RouteLocal
}

func (localHostedPTY) bind(*session)       {}
func (localHostedPTY) exitError(int) error { return nil }

func (p localHostedPTY) route(context.Context, <-chan struct{}) (proto.RouteInfo, bool, error) {
	return proto.RouteInfo{Kind: proto.RouteLocal, RTTms: -1, ObservedAt: p.now().UTC()}, true, nil
}

func (s *Service) hostedPTYMetadata(pty *ptyhost.Session) hostedPTY {
	if metadata, ok := pty.AttachmentMetadata().(hostedPTY); ok {
		return metadata
	}
	return localHostedPTY{now: s.now}
}

func (s *Service) streamHostedPTY(st *activeStream, start hostedPTYStarter) (*int, error) {
	host := s.hooks.PTYHost
	if host == nil {
		return nil, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: "local PTY hosting is unavailable"}
	}
	caller := ptyhost.Caller{Local: true}
	if s.hooks.LocalPTYCaller != nil {
		var err error
		caller, err = s.hooks.LocalPTYCaller()
		if err != nil {
			return nil, err
		}
	}
	if err := st.ctx.Err(); err != nil {
		return nil, err
	}
	opts := ptyOptions(st.ticket.request.PTY)
	req := proto.StreamOpenRequest{
		Cols: uint16(opts.Cols), Rows: uint16(opts.Rows), Term: opts.Term,
		ClientInstanceID: st.ticket.session.id,
	}
	session, err := st.openHostedPTY(host, caller, opts.Resume, &req, start)
	if err != nil {
		return nil, err
	}
	resumed := opts.Resume != nil
	if err := st.ctx.Err(); err != nil {
		if !resumed {
			host.TerminateIfMatch(session.ID(), session)
		}
		return nil, err
	}
	metadata := s.hostedPTYMetadata(session)

	fw := frame.NewWriter(st.wire)
	code, err := session.AttachStream(st.ctx, st.wire, caller, req, resumed, ptyhost.AttachmentHooks{
		Open: func(resp proto.StreamOpenResponse) error {
			if !resp.OK {
				return nil // Report the preamble failure on SSE.
			}
			if resumed {
				metadata.bind(st.ticket.session)
			}
			route, ready, err := metadata.route(st.ctx, session.Done())
			if err != nil {
				return err
			}
			if ready {
				st.connected(nil, route, conn.SessionHooks{})
			}
			return writePTYStart(fw, session.ID(), resumed, route)
		},
		Output:            st.output,
		AdminClose:        st.adminClosed,
		ExactResumeOffset: true,
	})
	if err != nil && !resumed {
		host.TerminateIfMatch(session.ID(), session)
	}
	if errors.Is(err, ptyhost.ErrSessionClosed) {
		return nil, sessionNotFound()
	}
	if errors.Is(err, ptyhost.ErrResumeOffsetUnavailable) {
		return nil, invalidRequest(err.Error())
	}
	if code != nil && err == nil {
		err = metadata.exitError(*code)
	}
	return code, err
}

func (st *activeStream) openHostedPTY(
	host *ptyhost.Host,
	caller ptyhost.Caller,
	resume *conn.PTYResumeOptions,
	req *proto.StreamOpenRequest,
	start hostedPTYStarter,
) (*ptyhost.Session, error) {
	if resume != nil {
		return st.resumeHostedPTY(host, caller, resume, req)
	}

	opts := ptyhost.CreateOptions{
		Cols:             req.Cols,
		Rows:             req.Rows,
		Spec:             ptyhost.LaunchSpec{Term: req.Term},
		AttachMode:       proto.PTYAttachCreate,
		StartDetachedTTL: true,
	}
	return start(host, caller, opts)
}

func createHostedPTY(host *ptyhost.Host, caller ptyhost.Caller, opts ptyhost.CreateOptions) (*ptyhost.Session, error) {
	session, _, err := host.GetOrCreate(ptyhost.GenerateSessionID(), caller, opts)
	var capacityErr ptyhost.SessionLimitError
	if errors.As(err, &capacityErr) {
		return nil, conn.APIError{Code: conn.ErrCodeMaxSessions, Message: err.Error()}
	}
	return session, err
}

func (st *activeStream) resumeHostedPTY(host *ptyhost.Host, caller ptyhost.Caller, resume *conn.PTYResumeOptions, req *proto.StreamOpenRequest) (*ptyhost.Session, error) {
	id := ptyhost.SanitizeSessionID(resume.PTYSessionID)
	if id == "" {
		return nil, invalidRequest("invalid hosted PTY session ID")
	}
	pty := host.Lookup(id)
	if pty == nil {
		return nil, sessionNotFound()
	}
	if err := pty.AuthorizeCaller(caller); err != nil {
		return nil, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: err.Error()}
	}
	if !st.service.hostedPTYMetadata(pty).matches(st.ticket.session) {
		return nil, sessionNotFound()
	}
	req.ResumeOffset = resume.ResumeOffset
	return pty, nil
}
