package connsvc

import (
	"net/http"
	"strings"

	"sshmon/mesh/conn"
)

func (s *Service) handleSessionClose(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	if !s.closeSession(r.PathValue("id")) {
		writeError(w, sessionNotFound())
		return
	}
	writeJSON(w, http.StatusOK, conn.SessionCloseResponse{OK: true, Closed: true})
}

func (s *Service) handleSessionReconnect(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	if !s.reconnectSession(r.PathValue("id")) {
		writeError(w, sessionNotFound())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) handleEvict(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, invalidRequest("serverId is required"))
		return
	}
	evicted := s.pool.EvictIdle(id)
	if s.masters != nil {
		count, err := s.masters.Evict(r.Context(), id)
		if err != nil {
			writeError(w, err)
			return
		}
		evicted += count
	}
	writeJSON(w, http.StatusOK, conn.EvictResponse{OK: true, ServerID: id, Evicted: evicted})
}
