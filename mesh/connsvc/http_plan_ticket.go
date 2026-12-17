package connsvc

import (
	"math"
	"net/http"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

const maxScriptBytes = 256 << 10

func (s *Service) handlePlan(w http.ResponseWriter, r *http.Request) {
	var target conn.ConnectionTarget
	if !decodeJSON(w, r, &target) {
		return
	}
	plan, err := s.planner.Plan(r.Context(), target)
	if err == nil {
		err = s.validateLocalPTY(plan.Candidates[0])
	}
	if err != nil {
		writeError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, plan)
}

func (s *Service) handleTicket(w http.ResponseWriter, r *http.Request) {
	var req conn.TicketRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if err := normalizeTicket(&req); err != nil {
		writeError(w, err)
		return
	}
	plan, err := s.planner.PlanFor(r.Context(), req.Target, req.Kind)
	if err == nil {
		err = s.validateStreamPlan(req, plan)
	}
	if err != nil {
		writeError(w, err)
		return
	}
	step := plan.Candidates[0]
	var b *sshBusiness
	if step.Engine == proto.EngineOpenSSH {
		err = s.openSSHAvailable(req.Kind)
	}
	if err == nil && step.Kind != proto.RouteLocal && (step.Engine == proto.EngineSSHCore || step.Engine == proto.EngineOpenSSH) && (req.PTY == nil || req.PTY.Resume == nil) {
		b, err = s.beginSSH(r, plan, req.RequestID, req.QuickConnectActionID)
	}
	if err != nil {
		writeError(w, sshBusinessError(err))
		return
	}
	var participant conn.ProviderKey
	if req.PTY != nil && req.PTY.Resume != nil && (step.Engine == proto.EngineSSHCore || step.Engine == proto.EngineOpenSSH) && r.Header.Get("AirTTY-Instance") != "" {
		key, err := s.providerKey(r)
		if err != nil {
			writeError(w, err)
			return
		}
		if s.prompts.HasProvider(key) {
			participant = key
		}
	}
	response, err := s.issueTicket(req, plan, b, participant)
	if err != nil {
		b.Close()
		writeError(w, err)
		return
	}
	if r.Context().Err() != nil {
		s.closeSession(response.SessionID)
		return
	}
	if err := writeJSON(w, http.StatusOK, response); err != nil {
		s.closeSession(response.SessionID)
	}
}

func normalizeTicket(req *conn.TicketRequest) error {
	if !req.Kind.Valid() {
		return invalidRequest("ticket kind is required")
	}
	if (req.PTY != nil && req.Kind != conn.StreamKindPTY) ||
		(req.Exec != nil && req.Kind != conn.StreamKindExec) ||
		(req.Monitor != nil && req.Kind != conn.StreamKindMonitor) {
		return invalidRequest("ticket options must match the stream kind")
	}
	if req.PTY != nil {
		if req.PTY.Resume == nil {
			if err := ptyhost.ValidateLabels(req.PTY.Labels); err != nil {
				return invalidRequest(err.Error())
			}
		}
		if req.PTY.Cols < 0 || req.PTY.Rows < 0 || req.PTY.Cols > math.MaxUint16 || req.PTY.Rows > math.MaxUint16 {
			return invalidRequest("PTY dimensions must fit in 16 bits")
		}
		if req.PTY.Resume != nil {

			if strings.TrimSpace(req.PTY.Resume.PTYSessionID) == "" {
				return invalidRequest("PTY resume requires a session ID")
			}
			if !req.PTY.Resume.AttachIntent.Valid() {
				return invalidRequest("PTY resume requires attachIntent observe or auto")
			}
			if req.PTY.Resume.ControlLease != "" && req.PTY.Resume.AttachIntent != conn.PTYAttachIntentAuto {
				return invalidRequest("PTY resume controlLease requires attachIntent auto")
			}
		}
	}
	if req.Kind == conn.StreamKindExec {
		if req.Exec == nil || strings.TrimSpace(req.Exec.Command) == "" {
			return invalidRequest("exec command is required")
		}
		if req.Exec.TimeoutSeconds < 0 || req.Exec.TimeoutSeconds > 600 {
			return invalidRequest("exec timeout must be between 0 and 600 seconds")
		}
		if req.Exec.TimeoutSeconds == 0 {
			req.Exec.TimeoutSeconds = 60
		}
	}
	if req.Monitor != nil &&
		max(len(req.Monitor.Script), len(req.Monitor.BasicScript), len(req.Monitor.SlowScript)) > maxScriptBytes {
		return conn.APIError{Code: conn.ErrCodeScriptTooLarge, Message: "monitor script exceeds 256 KiB"}
	}
	return nil
}

func (s *Service) validateStreamPlan(req conn.TicketRequest, plan conn.RoutePlan) error {
	step := plan.Candidates[0]
	if err := s.validateLocalPTY(step); err != nil {
		return err
	}
	switch {
	case step.Kind == proto.RouteLocal && req.Kind != conn.StreamKindPTY:
		return invalidRequest("local targets support PTY tickets")
	case step.Engine == proto.EngineNetd && req.Kind == conn.StreamKindExec:
		return invalidRequest("peer targets support PTY, monitor, and SFTP tickets")
	}
	return nil
}

func (s *Service) validateLocalPTY(step proto.RouteStep) error {
	if step.Kind == proto.RouteLocal && s.hooks.PTYHost == nil {
		return conn.APIError{Code: conn.ErrCodePolicyDenied, Message: "local PTY hosting is unavailable"}
	}
	return nil
}
