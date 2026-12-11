package connsvc

import (
	"log/slog"
	"net/http"
	"strings"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
)

func (s *Service) handlePrompt(w http.ResponseWriter, r *http.Request) {
	var req conn.PromptRespondRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	id := r.PathValue("id")
	answer, err := req.ToPromptAnswer(id)
	if err == nil {
		err = s.prompts.Respond(id, answer)
	}
	if err != nil {
		writeError(w, err, append(req.Answers, req.Secret)...)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) handleTrustList(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	entries, err := s.trust.List()
	if err != nil {
		writeError(w, err)
		return
	}
	if entries == nil {
		entries = []conn.TrustEntry{}
	}
	writeJSON(w, http.StatusOK, entries)
}

func (s *Service) handleTrustAccept(w http.ResponseWriter, r *http.Request) {
	var req conn.TrustAcceptRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	host := strings.TrimSpace(req.Host)
	if !validTrustAddress(host, req.Port) {
		writeError(w, invalidRequest("valid host and port are required"))
		return
	}
	key, _, options, rest, err := ssh.ParseAuthorizedKey([]byte(req.PublicKey))
	if err != nil || len(options) != 0 || len(strings.TrimSpace(string(rest))) != 0 {
		writeError(w, invalidRequest("publicKey must contain one authorized_keys public key"))
		return
	}
	if err := s.trust.Accept(host, req.Port, key, req.Replace); err != nil {
		writeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Service) handleTrustReset(w http.ResponseWriter, r *http.Request) {
	if _, ok := query(w, r); !ok {
		return
	}
	var req conn.TrustResetRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	secrets := targetSecrets(req.Target)
	target, err := s.planner.ResolveTrustTarget(r.Context(), req.Target)
	if err != nil {
		writeError(w, err, secrets...)
		return
	}
	host, port, _ := conn.TrustName(target)
	if !validTrustAddress(host, port) {
		writeError(w, invalidRequest("target has no valid SSH host key address"))
		return
	}
	if err := s.trust.Reset(host, port); err != nil {
		writeError(w, err, secrets...)
		return
	}
	s.pool.DisconnectTrust(host, port)
	if s.masters != nil {
		if err := s.masters.EvictTrust(r.Context(), host, port); err != nil {
			writeError(w, err, secrets...)
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func validTrustAddress(host string, port int) bool {
	return host != "" && !strings.ContainsAny(host, " \t\r\n\x00,") && port > 0 && port <= 65535
}

func (s *Service) handleTrustRemove(w http.ResponseWriter, r *http.Request) {
	if _, ok := query(w, r); !ok || !requireNoBody(w, r) {
		return
	}
	entry, err := s.trust.Remove(r.PathValue("id"))
	if err != nil {
		writeError(w, err)
		return
	}
	s.pool.DisconnectTrust(entry.Host, entry.Port)
	if s.masters != nil {
		if err := s.masters.EvictTrust(r.Context(), entry.Host, entry.Port); err != nil {
			slog.Warn("retire OpenSSH connections after removing a trust entry", "error", conn.SanitizeErrorMessage(err.Error()))
		}
	}
	w.WriteHeader(http.StatusNoContent)
}
