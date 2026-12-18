package connsvc

import (
	"context"
	"net/http"
	"path"
	"strings"

	"sshmon/mesh/conn"
)

func (s *Service) managementHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/conn/hello", s.handleHello)
	mux.HandleFunc("POST /v1/conn/plan", s.handlePlan)
	mux.HandleFunc("POST /v1/conn/ticket", s.handleTicket)
	mux.HandleFunc("GET /v1/conn/stream/{kind}", s.handleStream)
	mux.HandleFunc("GET /v1/conn/events", s.handleEvents)
	mux.HandleFunc("GET /v1/conn/pty-sessions", s.handlePTYSessions)
	mux.HandleFunc("PATCH /v1/conn/pty-sessions/{id}", s.handlePTYSessions)
	mux.HandleFunc("DELETE /v1/conn/pty-sessions/{id}", s.handlePTYSessions)
	mux.HandleFunc("POST /v1/conn/prompts/{id}", s.handlePrompt)
	mux.HandleFunc("GET /v1/conn/trust", s.handleTrustList)
	mux.HandleFunc("POST /v1/conn/trust", s.handleTrustAccept)
	mux.HandleFunc("DELETE /v1/conn/trust", s.handleTrustReset)
	mux.HandleFunc("DELETE /v1/conn/trust/{id}", s.handleTrustRemove)
	mux.HandleFunc("POST /v1/conn/environment", s.handleEnvironment)
	mux.HandleFunc("GET /v1/conn/preferences", s.handlePreferencesGet)
	mux.HandleFunc("PUT /v1/conn/preferences", s.handlePreferencesPut)
	mux.HandleFunc("POST /v1/conn/sessions/{id}/close", s.handleSessionClose)
	mux.HandleFunc("POST /v1/conn/sessions/{id}/reconnect", s.handleSessionReconnect)
	mux.HandleFunc("POST /v1/conn/servers/{id}/evict", s.handleEvict)
	mux.HandleFunc("POST /v1/conn/servers/{id}/retire", s.handleRetire)

	s.registerMaintenanceRoutes(mux)
	s.registerOpenSSHHelpers(mux)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.ctx.Err() != nil {
			api := conn.ToAPIError(conn.APIError{Code: conn.ErrCodeCancelled, Message: "connection service closed"}, "")
			writeJSON(w, http.StatusServiceUnavailable, api)
			return
		}
		if r.URL.EscapedPath() != path.Clean(r.URL.EscapedPath()) {
			writeError(w, invalidRequest("invalid request path"))
			return
		}
		_, pattern := mux.Handler(r)
		if pattern == "" || r.Method == http.MethodHead {
			writeRoutingError(w, r, mux)
			return
		}
		ctx, cancel := context.WithCancel(r.Context())
		stop := context.AfterFunc(s.ctx, cancel)
		defer stop()
		defer cancel()
		mux.ServeHTTP(w, r.WithContext(ctx))
	})
}

func writeRoutingError(w http.ResponseWriter, r *http.Request, mux *http.ServeMux) {
	var allowed []string
	probe := *r
	for _, method := range []string{http.MethodDelete, http.MethodGet, http.MethodPatch, http.MethodPost, http.MethodPut} {
		probe.Method = method
		if _, pattern := mux.Handler(&probe); pattern != "" {
			allowed = append(allowed, method)
		}
	}
	if len(allowed) != 0 {
		w.Header().Set("Allow", strings.Join(allowed, ", "))
		writeJSON(w, http.StatusMethodNotAllowed, conn.ToAPIError(invalidRequest("method not allowed"), ""))
		return
	}
	writeJSON(w, http.StatusNotFound, conn.ToAPIError(invalidRequest("route not found"), ""))
}
