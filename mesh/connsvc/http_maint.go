package connsvc

import (
	"net/http"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func (s *Service) registerMaintenanceRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/conn/engine-options", s.handleEngineOptions)
	mux.HandleFunc("POST /v1/conn/test", s.handleTest)
	mux.HandleFunc("POST /v1/conn/keygen", s.handleKeygen)
	mux.HandleFunc("POST /v1/conn/deploy-key", s.handleDeployKey)
	mux.HandleFunc("POST /v1/conn/cwd", s.handleCWD)
	mux.HandleFunc("GET /v1/conn/agents", s.handleAgents)
	mux.HandleFunc("GET /v1/conn/forwards/status", s.handleForwardStatuses)
	mux.HandleFunc("POST /v1/conn/forwards/sync", s.handleSyncForwards)
}

func (s *Service) handleEngineOptions(w http.ResponseWriter, r *http.Request) {
	var req conn.EngineOptionsRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	options, err := s.planner.EngineOptions(r.Context(), req.Target)
	writeMaintenanceResult(w, options, err, &req.Target)
}

func (s *Service) handleTest(w http.ResponseWriter, r *http.Request) {
	var req conn.TestRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	sid, err := maintenancePromptSessionID(req.SessionID, req.Interactive)
	if err != nil {
		writeError(w, err)
		return
	}
	if req.TimeoutSeconds > 0 && req.Target.TimeoutSeconds <= 0 {
		req.Target.TimeoutSeconds = req.TimeoutSeconds
	}
	report, err := s.testTarget(r.Context(), sid, req.Target, req.Interactive == nil || *req.Interactive)
	writeMaintenanceResult(w, report, err, &req.Target)
}

func (s *Service) handleKeygen(w http.ResponseWriter, r *http.Request) {
	var req conn.KeygenRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	pair, err := sshcore.GenerateEd25519KeyPair(req.Comment, req.SavePath, req.Overwrite)
	if err != nil {
		writeError(w, invalidRequest(conn.SanitizeErrorMessage(err.Error())))
		return
	}
	writeJSON(w, http.StatusOK, pair)
}

func (s *Service) handleDeployKey(w http.ResponseWriter, r *http.Request) {
	var req conn.DeployKeyRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	sid, err := maintenancePromptSessionID(req.SessionID, req.Interactive)
	if err != nil {
		writeError(w, err)
		return
	}
	result, err := s.deployTarget(r.Context(), sid, req.Target, req.PublicKey, req.Interactive == nil || *req.Interactive)
	writeMaintenanceResult(w, result, err, &req.Target)
}

func (s *Service) handleCWD(w http.ResponseWriter, r *http.Request) {
	var req conn.CWDRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if strings.TrimSpace(req.SessionID) == "" {
		writeError(w, invalidRequest("sessionId is required"))
		return
	}
	session, pc := s.sessionSSH(req.SessionID)
	if session == nil {
		writeError(w, sessionNotFound())
		return
	}
	cwd, err := sshcore.ProbeInteractiveCWDOnClient(r.Context(), pc)
	if err != nil {
		writeError(w, err, targetSecrets(session.target)...)
		return
	}
	writeJSON(w, http.StatusOK, conn.CWDResponse{OK: true, SessionID: req.SessionID, CWD: cwd})
}

func (s *Service) handleAgents(w http.ResponseWriter, r *http.Request) {
	if _, ok := query(w, r); !ok || !requireNoBody(w, r) {
		return
	}
	writeJSON(w, http.StatusOK, agentSockets())
}

func (s *Service) handleForwardStatuses(w http.ResponseWriter, r *http.Request) {
	q, ok := query(w, r, "serverId")
	if !ok || !requireNoBody(w, r) {
		return
	}
	result, err := s.forwardStatuses(r.Context(), q.Get("serverId"))
	writeMaintenanceResult(w, result, err, nil)
}

func (s *Service) handleSyncForwards(w http.ResponseWriter, r *http.Request) {
	var req conn.ForwardsSyncRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	sid, err := maintenancePromptSessionID(req.SessionID, req.Interactive)
	if err != nil {
		writeError(w, err)
		return
	}
	result, err := s.syncForwards(r.Context(), sid, req, req.Interactive == nil || *req.Interactive)
	writeMaintenanceResult(w, result, err, req.Target)
}

func maintenancePromptSessionID(sid string, interactive *bool) (string, error) {
	if interactive != nil && !*interactive {
		return "", nil
	}
	if sid != "" {
		return sid, nil
	}
	return newSessionID()
}

func writeMaintenanceResult(w http.ResponseWriter, result any, err error, target *conn.Target) {
	if err != nil {
		var secrets []string
		if target != nil {
			secrets = targetSecrets(*target)
		}
		writeError(w, err, secrets...)
		return
	}
	writeJSON(w, http.StatusOK, result)
}
