package connsvc

import (
	"net/http"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

type preferencesPutRequest struct {
	BypassTUN              bool                            `json:"bypassTUN"`
	PerHost                map[string]proto.BypassOverride `json:"perHost"`
	BypassTUNSupported     bool                            `json:"bypassTUNSupported"`
	MeshBypassTUN          *bool                           `json:"meshBypassTUN"`
	StrictEgress           *bool                           `json:"strictEgress"`
	AllowPublicDNSFallback *bool                           `json:"allowPublicDNSFallback"`
}

func (s *Service) handleEnvironment(w http.ResponseWriter, r *http.Request) {
	var req conn.EnvironmentRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if !req.Event.Valid() {
		writeError(w, invalidRequest("environment event is required"))
		return
	}
	s.NotifyEnvironment(req.Event)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) handlePreferencesGet(w http.ResponseWriter, r *http.Request) {
	if requireNoBody(w, r) {
		writeJSON(w, http.StatusOK, s.Preferences())
	}
}

func (s *Service) handlePreferencesPut(w http.ResponseWriter, r *http.Request) {
	var req preferencesPutRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	result, err := s.prefs.applyPatch(r.Context(), preferencesPatch{
		BypassTUN:              req.BypassTUN,
		PerHost:                req.PerHost,
		MeshBypassTUN:          req.MeshBypassTUN,
		StrictEgress:           req.StrictEgress,
		AllowPublicDNSFallback: req.AllowPublicDNSFallback,
	})
	if err != nil {
		writeError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, result)
}
