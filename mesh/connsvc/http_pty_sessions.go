package connsvc

import (
	"bufio"
	"context"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

// Local and Mesh operations use the same control protocol and the same
// authorization checks on the host that owns the session.
func (s *Service) handlePTYSessions(w http.ResponseWriter, r *http.Request) {
	q, ok := query(w, r, "peerNodeId")
	if !ok {
		return
	}
	peer := q.Get("peerNodeId")
	if peer != strings.TrimSpace(peer) {
		writeError(w, invalidRequest("invalid peerNodeId"))
		return
	}
	req := proto.PTYCtrlRequest{SessionID: r.PathValue("id")}
	if r.Method != http.MethodGet && (req.SessionID == "" || ptyhost.SanitizeSessionID(req.SessionID) != req.SessionID) {
		writeError(w, invalidRequest("invalid ptySessionId"))
		return
	}
	if r.Method != http.MethodPatch && !requireNoBody(w, r) {
		return
	}
	switch r.Method {
	case http.MethodGet:
		req.Action = proto.PTYCtrlListInfo
	case http.MethodDelete:
		req.Action = proto.PTYCtrlTerminateSession
	case http.MethodPatch:
		// A missing or null name must never reset a user-specified name.
		var patch struct {
			Name *string `json:"name"`
		}
		if !decodeJSON(w, r, &patch) {
			return
		}
		if patch.Name == nil || (*patch.Name != "" && strings.TrimSpace(*patch.Name) == "") || utf8.RuneCountInString(strings.TrimSpace(*patch.Name)) > 64 {
			writeError(w, invalidRequest("name must be a string of at most 64 characters"))
			return
		}
		req.Action, req.Name = proto.PTYCtrlRenameSession, strings.TrimSpace(*patch.Name)
	}

	res, err := s.ptyControl(r.Context(), peer, req)
	if err != nil {
		writeError(w, err)
		return
	}
	if !res.OK {
		writeError(w, ptyControlError(res))
		return
	}
	switch req.Action {
	case proto.PTYCtrlListInfo:
		if res.Infos == nil {
			res.Infos = []proto.PTYSessionInfo{}
		}
		writeJSON(w, http.StatusOK, conn.PTYSessionList{Sessions: res.Infos})
	case proto.PTYCtrlRenameSession:
		if res.Info == nil || res.Info.PTYSessionID != req.SessionID {
			writeError(w, conn.APIError{Code: conn.ErrCodeInternal, Message: "invalid PTY session response"})
			return
		}
		writeJSON(w, http.StatusOK, res.Info)
	case proto.PTYCtrlTerminateSession:
		w.WriteHeader(http.StatusNoContent)
	}
}

func ptyControlError(res proto.PTYCtrlResponse) error {
	if res.DenyReason != "" {
		return proto.PeerDenial{DenyReason: res.DenyReason}
	}
	switch res.ErrorCode {
	case proto.StreamOpenSessionNotFound:
		return sessionNotFound()
	case proto.StreamOpenInvalidRequest:
		return invalidRequest(res.Error)
	case proto.StreamOpenMaxSessions:
		return conn.APIError{Code: conn.ErrCodeMaxSessions, Message: res.Error}
	default:
		return conn.APIError{Code: conn.ErrCodeInternal, Message: "unclassified PTY control failure"}
	}
}

func (s *Service) ptyControl(ctx context.Context, peer string, req proto.PTYCtrlRequest) (proto.PTYCtrlResponse, error) {
	if peer != "" {
		return s.peerPTYControl(ctx, peer, req)
	}
	if s.hooks.PTYHost == nil {
		// An in-process iOS service can still manage a peer's hosted sessions.
		if req.Action == proto.PTYCtrlListInfo {
			return proto.PTYCtrlResponse{OK: true}, nil
		}
		return proto.PTYCtrlResponse{}, sessionNotFound()
	}
	caller := ptyhost.Caller{Local: true}
	if s.hooks.LocalPTYCaller != nil {
		var err error
		caller, err = s.hooks.LocalPTYCaller()
		if err != nil {
			return proto.PTYCtrlResponse{}, err
		}
	}
	return s.hooks.PTYHost.HandleCtrlRequest(caller, req), nil
}

func (s *Service) peerPTYControl(ctx context.Context, peer string, req proto.PTYCtrlRequest) (proto.PTYCtrlResponse, error) {
	var res proto.PTYCtrlResponse
	if s.hooks.OpenPeerStream == nil {
		return res, conn.ErrRouteUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	wire, _, err := s.hooks.OpenPeerStream(ctx, peer, proto.StreamOpenRequest{Kind: proto.StreamPeerPTYCtrl})
	if err != nil {
		return res, err
	}
	defer wire.Close()
	stop := context.AfterFunc(ctx, func() {
		setPTYWriteDeadline(wire, time.Now())
		interruptPeerPTYRead(wire)
	})
	defer stop()
	if err := frame.WriteJSONLine(wire, req); err != nil {
		return res, err
	}
	// 64 sessions with full labels can exceed the 64 KiB open-header limit.
	if err := frame.ReadJSONLine(bufio.NewReader(wire), maxJSONBodyBytes, &res); err != nil {
		if ctx.Err() != nil {
			return res, ctx.Err()
		}
		return res, err
	}
	return res, nil
}
