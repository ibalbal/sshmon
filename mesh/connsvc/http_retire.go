package connsvc

import (
	"net/http"
	"strings"

	"sshmon/mesh/conn"
)

func (s *Service) handleRetire(w http.ResponseWriter, r *http.Request) {
	var request conn.RetireRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if request.PublishSeq == 0 {
		writeError(w, invalidRequest("publishSeq must be positive"))
		return
	}
	target := request.ConnectionTarget
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" || target.ServerID != id {
		writeError(w, invalidRequest("serverId must match the target"))
		return
	}
	account, _, err := s.requestAccount()
	if err != nil {
		writeError(w, err)
		return
	}
	plan, err := s.planner.Plan(r.Context(), target)
	if err != nil {
		writeError(w, err)
		return
	}
	if err := conn.ValidateCredentialRevisions(plan.Target); err != nil {
		writeError(w, err)
		return
	}
	step := plan.Candidates[0]
	identity := s.identityContext(account, plan.Target)
	identity.EffectiveEngine = string(step.Engine)
	identity.EffectiveRoutePolicy = string(step.PeerService)
	if err := s.pool.RetireRecord(conn.BuildConnectionRequest(plan, step), identity, request.PublishSeq); err != nil {
		writeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
