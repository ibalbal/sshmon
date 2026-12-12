package ptyhost

import (
	"errors"
	"fmt"
	"strings"

	"sshmon/mesh/proto"
)

func (m *Host) HandleCtrlRequest(caller Caller, req proto.PTYCtrlRequest) proto.PTYCtrlResponse {
	resp, _ := m.HandleCtrlRequestWithSession(caller, req)
	return resp
}

func (m *Host) HandleCtrlRequestWithSession(caller Caller, req proto.PTYCtrlRequest) (proto.PTYCtrlResponse, *Session) {
	now := m.now()
	if caller.expired(now) {
		return proto.PTYCtrlResponse{DenyReason: proto.DenyExpired, Error: "grantTicket expired"}, nil
	}
	if err := caller.validateIdentity(now); err != nil {
		return deniedSession(err), nil
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	switch action {
	case proto.PTYCtrlListInfo:
		return proto.PTYCtrlResponse{OK: true, Infos: m.listInfo(caller)}, nil
	case proto.PTYCtrlListSessions:
		return proto.PTYCtrlResponse{
			OK:       true,
			Sessions: m.List(caller),
		}, nil

	case proto.PTYCtrlInspectSession:
		sid := SanitizeSessionID(req.SessionID)
		if sid == "" {
			return proto.PTYCtrlResponse{OK: false, Error: "invalid or missing sessionId"}, nil
		}
		sess := m.Lookup(sid)
		if sess == nil || sess.authorizeView(caller) != nil {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		info, ok := sess.SnapshotInfo()
		if !ok {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		return proto.PTYCtrlResponse{OK: true, Session: &info}, nil

	case proto.PTYCtrlCreateSession:
		// This control request launches a detached session with no initial stream.
		if caller.IsGuest && caller.shareDeadline() == nil {
			return deniedSession(callerDeniedError("detached PTY requires a known share deadline")), nil
		}
		sid := strings.TrimSpace(req.SessionID)
		if sid == "" {
			sid = GenerateSessionID()
		} else {
			sid = SanitizeSessionID(sid)
			if sid == "" {
				return proto.PTYCtrlResponse{OK: false, Error: "invalid sessionId"}, nil
			}
		}
		sess, _, err := m.GetOrCreate(sid, caller, CreateOptions{
			Cols: req.Cols,
			Rows: req.Rows,
			Spec: LaunchSpec{
				Cwd:     req.Cwd,
				Command: req.Command,
				Args:    req.Args,
				Env:     req.Env,
				Term:    req.Term,
			},
			AttachMode:        proto.PTYAttachCreate,
			WriteMode:         req.WriteMode,
			Labels:            req.Labels,
			RingCapacityBytes: req.RingCapacityBytes,
			Name:              req.Name,
		})
		if err != nil {
			var limit SessionLimitError
			switch {
			case errors.As(err, &limit):
				return proto.PTYCtrlResponse{ErrorCode: proto.StreamOpenMaxSessions, Error: err.Error()}, nil
			case errors.Is(err, ErrCallerDenied):
				return deniedSession(err), nil
			default:
				return proto.PTYCtrlResponse{ErrorCode: proto.StreamOpenInvalidRequest, Error: err.Error()}, nil
			}
		}
		info, _ := sess.SnapshotInfo()
		return proto.PTYCtrlResponse{OK: true, Session: &info}, sess

	case proto.PTYCtrlTerminateSession, proto.PTYCtrlRenameSession:
		sid := SanitizeSessionID(req.SessionID)
		if sid == "" {
			return proto.PTYCtrlResponse{ErrorCode: proto.StreamOpenInvalidRequest, Error: "invalid or missing sessionId"}, nil
		}
		sess := m.Lookup(sid)
		if sess == nil {
			return missingSession(), nil
		}
		if err := sess.authorizeManage(caller); err != nil {
			return deniedSession(err), nil
		}
		if action == proto.PTYCtrlRenameSession {
			return m.rename(sess, req.Name), nil
		}
		if !m.closeSession(sid, sess) {
			return missingSession(), nil
		}
		return proto.PTYCtrlResponse{OK: true}, nil
	default:
		return proto.PTYCtrlResponse{OK: false, Error: fmt.Sprintf("unsupported pty ctrl action %q", req.Action)}, nil
	}
}

func missingSession() proto.PTYCtrlResponse {
	return proto.PTYCtrlResponse{ErrorCode: proto.StreamOpenSessionNotFound, Error: "PTY session not found"}
}

func deniedSession(err error) proto.PTYCtrlResponse {
	return proto.PTYCtrlResponse{DenyReason: proto.DenyNotPermitted, Error: err.Error()}
}
