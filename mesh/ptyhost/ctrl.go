package ptyhost

import (
	"fmt"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

func (m *Host) HandleCtrlRequest(caller Caller, req proto.PTYCtrlRequest) proto.PTYCtrlResponse {
	resp, _ := m.HandleCtrlRequestWithSession(caller, req)
	return resp
}

func (m *Host) HandleCtrlRequestWithSession(caller Caller, req proto.PTYCtrlRequest) (proto.PTYCtrlResponse, *Session) {
	if caller.GrantExpiresAt > 0 && time.Now().Unix() >= caller.GrantExpiresAt {
		return proto.PTYCtrlResponse{OK: false, Error: "grantTicket expired"}, nil
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	switch action {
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
		if sess == nil || sess.AuthorizeCaller(caller) != nil {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		info, ok := sess.SnapshotInfo()
		if !ok {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		return proto.PTYCtrlResponse{OK: true, Session: &info}, sess

	case proto.PTYCtrlCreateSession:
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
			StartDetachedTTL:  true,
		})
		if err != nil {
			return proto.PTYCtrlResponse{OK: false, Error: err.Error()}, nil
		}
		info, _ := sess.SnapshotInfo()
		return proto.PTYCtrlResponse{OK: true, Session: &info}, sess

	case proto.PTYCtrlTerminateSession:
		sid := SanitizeSessionID(req.SessionID)
		if sid == "" {
			return proto.PTYCtrlResponse{OK: false, Error: "invalid or missing sessionId"}, nil
		}
		sess := m.Lookup(sid)
		if sess == nil || sess.AuthorizeCaller(caller) != nil {
			return proto.PTYCtrlResponse{OK: false, Error: "pty session not found or unauthorized"}, nil
		}
		if !sess.canCallerTerminateViaCtrl(caller) {
			return proto.PTYCtrlResponse{OK: false, Error: "control denied: only owner or active controller can terminate session"}, nil
		}
		m.CloseSessionClean(sid, sess)
		return proto.PTYCtrlResponse{OK: true}, nil

	default:
		return proto.PTYCtrlResponse{OK: false, Error: fmt.Sprintf("unsupported pty ctrl action %q", req.Action)}, nil
	}
}
