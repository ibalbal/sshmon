package connsvc

import (
	"context"
	"errors"
	"strings"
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
	if st.ticket.session.plan.Candidates[0].Engine == proto.EngineSSHCore {
		host = s.sshHost
	}
	if host == nil {
		return nil, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: "local PTY hosting is unavailable", Reason: proto.DenyNotPermitted}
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
	opts := ptyOptions(st.ticket.pty)
	req := proto.StreamOpenRequest{
		Name: opts.Name, Labels: opts.Labels, Cols: uint16(opts.Cols), Rows: uint16(opts.Rows), Term: opts.Term,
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
	core, isCore := metadata.(*sshCorePTY)
	if isCore {
		defer core.unbind(st.ticket.session)
		if !resumed {
			// The hosted handle's size feeds AttachStream's CommitSize, which
			// is what publishes outputSize. This copy is not itself a commit.
			size := core.desiredSize()
			req.Cols, req.Rows = uint16(size>>16), uint16(size)
		}
	}
	var opened bool
	var processErr error
	fw := frame.NewWriter(st.wire)
	code, err := session.AttachStream(st.ctx, st.wire, caller, req, resumed, ptyhost.AttachmentHooks{
		Open: func(resp proto.StreamOpenResponse) error {
			if !resp.OK {
				return nil // AttachStream returns the preamble failure to connsvc.
			}
			if isCore {
				core.bindAttachment(st.ticket.session, resp.AccessScope == proto.PTYAccessScopeOwner)
			} else if resumed {
				metadata.bind(st.ticket.session)
			}
			route, ready, err := metadata.route(st.ctx, session.Done())
			if err != nil {
				return err
			}
			if ready {
				if _, ok := metadata.(*openSSHPTY); ok {
					session.RecordRoute(route)
				}
				st.connected(nil, route, conn.SessionHooks{})
			}
			control, err := controlStateFromOpenResponse(resp)
			if err != nil {
				return err
			}
			replayFrom := max(req.ResumeOffset, resp.BaseOffset)
			replayUntil := max(resp.CurrentOffset, replayFrom)
			err = writePTYStart(
				fw, session.ID(), resumed, replayFrom, replayUntil,
				resp.ShellGeneration, control, resp.AccessScope, route,
			)
			opened = err == nil
			return err
		},
		WriteExit: func(fw *frame.Writer, code int) error {
			if isCore || !session.IsClosing() {
				processErr = metadata.exitError(code)
				if processErr != nil {
					return st.writePTYError(fw, processErr)
				}
			}
			return st.writePTYExit(fw, code)
		},
		Output:            st.output,
		AdminClose:        func() bool { return st.adminClosed() || s.ctx.Err() != nil },
		ExactResumeOffset: true,
	})
	if err != nil && !resumed && !opened {
		host.TerminateIfMatch(session.ID(), session)
	}
	if processErr != nil {
		return code, processErr
	}
	if errors.Is(err, ptyhost.ErrSessionClosed) {
		return nil, sessionTerminated()
	}
	if errors.Is(err, ptyhost.ErrResumeOffsetUnavailable) ||
		errors.Is(err, ptyhost.ErrInvalidCloseRequest) ||
		errors.Is(err, ptyhost.ErrCloseVerdictCapacity) ||
		errors.Is(err, frame.ErrPayloadTooLarge) {
		return nil, invalidRequest(err.Error())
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
		Cols:       req.Cols,
		Rows:       req.Rows,
		Spec:       ptyhost.LaunchSpec{Term: req.Term},
		AttachMode: proto.PTYAttachCreate,
		Name:       strings.TrimSpace(req.Name), Labels: req.Labels, ServerID: st.ticket.session.target.ServerID,
	}
	step := st.ticket.session.plan.Candidates[0]
	if step.Kind != proto.RouteLocal {
		if opts.Name == "" {
			opts.Name = st.ticket.session.target.Host
		}
		opts.Route = proto.RouteInfo{Kind: step.Kind, Engine: step.Engine, Via: step.Via, PeerService: step.PeerService, RTTms: -1, ObservedAt: st.service.now().UTC()}
	}
	return start(host, caller, opts)
}

func createHostedPTY(host *ptyhost.Host, caller ptyhost.Caller, opts ptyhost.CreateOptions) (*ptyhost.Session, error) {
	session, _, err := host.GetOrCreate(host.NewSessionID(), caller, opts)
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
	pty, terminated := host.LookupForResume(id)
	if terminated {
		return nil, sessionTerminated()
	}
	if pty == nil {
		return nil, sessionNotFound()
	}
	if err := pty.AuthorizeCaller(caller); err != nil {
		return nil, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: err.Error(), Reason: proto.DenyNotPermitted}
	}
	if !st.service.hostedPTYMetadata(pty).matches(st.ticket.session) {
		return nil, invalidRequest("hosted PTY target mismatch")
	}
	req.ResumeOffset = resume.ResumeOffset
	if resume.AttachIntent == conn.PTYAttachIntentObserve {
		req.AttachMode = proto.PTYAttachObserve
		req.ControlLease = ""
	} else {
		req.AttachMode = proto.PTYAttachAttach
		req.ControlLease = resume.ControlLease
	}
	return pty, nil
}
