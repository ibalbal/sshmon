package connsvc

import (
	"net/http"

	"sshmon/mesh/conn"
)

func (s *Service) handleEnvironment(w http.ResponseWriter, r *http.Request) {
	var req conn.EnvironmentRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if !req.Event.Valid() {
		writeError(w, invalidRequest("environment event is required"))
		return
	}
	s.lifecycle.NotifyEnvironment(req.Event)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) handlePreferencesGet(w http.ResponseWriter, r *http.Request) {
	if requireNoBody(w, r) {
		writeJSON(w, http.StatusOK, s.Preferences())
	}
}

func (s *Service) handlePreferencesPut(w http.ResponseWriter, r *http.Request) {
	var prefs conn.Preferences
	if !decodeJSON(w, r, &prefs) {
		return
	}
	result, err := s.prefs.update(r.Context(), prefs)
	if err != nil {
		writeError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, result)
}
