package connsvc

import (
	"context"
	"crypto/sha256"
	"io"
	"net"
	"net/http"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
)

func (s *Service) registerOpenSSHHelpers(mux *http.ServeMux) {
	mux.HandleFunc("POST "+openssh.InternalAskpassPath, s.handleOpenSSHAskpass)
	mux.HandleFunc("GET "+openssh.InternalDialPath, s.handleOpenSSHDial)
}

func (s *Service) authenticateHelper(w http.ResponseWriter, r *http.Request) *helperGrant {
	provided := r.Header.Values(openssh.HelperTokenHeader)
	if len(provided) == 1 && len(provided[0]) == 64 && len(r.Header.Values("X-SSHMon-Control-Token")) == 0 {
		digest := sha256.Sum256([]byte(provided[0]))
		s.mu.Lock()
		grant := s.helpers[digest]
		active := grant != nil && s.helperActiveLocked(grant)
		s.mu.Unlock()
		if active {
			return grant
		}
	}
	writeJSON(w, http.StatusUnauthorized, conn.APIError{
		Code: conn.ErrCodePolicyDenied, Message: "missing or invalid SSH helper token",
	})
	return nil
}

func (s *Service) handleOpenSSHAskpass(w http.ResponseWriter, r *http.Request) {
	grant := s.authenticateHelper(w, r)
	if grant == nil {
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	var req openssh.AskpassRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if len(req.Prompt) > 8192 {
		writeError(w, invalidRequest("SSH prompt is too long"))
		return
	}
	binding := s.helperBinding(grant)
	prompt, err := openSSHPrompt(grant, binding.sessionID, req)
	if err != nil {
		writeError(w, err)
		return
	}
	ctx, cancel := grant.requestContext(r.Context())
	defer cancel()
	value, err := s.answerOpenSSHPrompt(ctx, grant, binding, prompt, req.Hint == "none")
	if err != nil {
		s.recordHelperFailure(grant, err)
		writeError(w, err)
		return
	}
	if req.Hint == "none" {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if !openssh.ValidAskpassReply(value) {
		err := conn.APIError{Code: conn.ErrCodeAuthFailed, Stage: conn.StageAuth, Message: "invalid SSH askpass response"}
		s.recordHelperFailure(grant, err)
		writeError(w, err)
		return
	}
	if value != "" && prompt.Kind != string(conn.ErrCodeHostKeyUnknown) {
		s.mu.Lock()
		grant.secrets = append(grant.secrets, value)
		s.mu.Unlock()
	}
	writeJSON(w, http.StatusOK, openssh.AskpassReply{Value: value})
}

func openSSHPrompt(grant *helperGrant, sessionID string, req openssh.AskpassRequest) (conn.Prompt, error) {
	prompt := openssh.ClassifyPrompt(req)
	prompt.SessionID, prompt.ServerID = sessionID, grant.target.ServerID
	prompt.Host, prompt.Port, prompt.Username = grant.target.Host, grant.target.Port, grant.target.Username
	if hop := req.JumpHop; hop != nil {
		if *hop < 0 || *hop >= len(grant.target.JumpChain) {
			return conn.Prompt{}, invalidRequest("invalid SSH jump index")
		}
		jump := grant.target.JumpChain[*hop]
		prompt.Host, prompt.Port, prompt.Username = jump.Host, jump.Port, jump.Username
	}
	return prompt, nil
}

func (s *Service) answerOpenSSHPrompt(ctx context.Context, grant *helperGrant, binding helperBinding, prompt conn.Prompt, notice bool) (string, error) {
	if prompt.Kind == string(conn.ErrCodeHostKeyUnknown) && prompt.Fingerprint == "" {
		return "", conn.APIError{Code: conn.ErrCodeHostKeyUnknown, Stage: conn.StageHostIdentity, Message: "missing SSH host fingerprint"}
	}
	if secret := s.useOpenSSHCredential(ctx, grant, prompt); secret != "" {
		return secret, nil
	}
	if !binding.interactive {
		if prompt.Kind == string(conn.ErrCodeHostKeyUnknown) {
			return "", conn.APIError{Code: conn.ErrCodeHostKeyUnknown, Stage: conn.StageHostIdentity, Message: prompt.PromptText}
		}
		return "", conn.APIError{Code: conn.ErrCodeAuthRequired, Stage: conn.StageAuth, Message: "SSH authentication requires user interaction"}
	}
	// Use the binding as parent so detach/rebind cancels this prompt even
	// when the grant is still valid for the running process.
	askCtx, cancel := context.WithCancel(binding.ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, cancel)
	defer stop()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if notice {
		s.prompts.Notify(askCtx, prompt)
		return "", nil
	}
	answer, err := s.prompts.Ask(askCtx, prompt)
	if err != nil {
		return "", err
	}
	if !answer.Accepted {
		if prompt.Kind == string(conn.ErrCodeHostKeyUnknown) {
			return "", conn.APIError{Code: conn.ErrCodeHostKeyUnknown, Stage: conn.StageHostIdentity, Message: "SSH host key was not accepted"}
		}
		return "", conn.APIError{Code: conn.ErrCodeAuthFailed, Stage: conn.StageAuth, Message: "SSH authentication was declined"}
	}
	switch prompt.Kind {
	case string(conn.ErrCodeHostKeyUnknown):
		return "yes", nil
	case "challenge":
		if len(answer.Answers) == 1 {
			return answer.Answers[0], nil
		}
		return "", invalidRequest("SSH askpass challenge requires one answer")
	default:
		return answer.Secret, nil
	}
}

func (s *Service) useOpenSSHCredential(ctx context.Context, grant *helperGrant, prompt conn.Prompt) string {
	hop := -1
	password, passphrase := grant.target.Password, grant.target.Passphrase
	if prompt.JumpHop != nil {
		hop = *prompt.JumpHop
		jump := grant.target.JumpChain[hop]
		password, passphrase = jump.Password, jump.Passphrase
	}
	var value string
	switch prompt.Kind {
	case "password":
		value = password
	case "passphrase":
		value = passphrase
	}
	if value == "" {
		return ""
	}
	key := openSSHCredential{kind: prompt.Kind, hop: hop}
	s.mu.Lock()
	defer s.mu.Unlock()
	if grant.usedCredentials[key] || ctx.Err() != nil {
		return ""
	}
	grant.usedCredentials[key] = true
	return value
}

func (s *Service) recordHelperFailure(grant *helperGrant, err error) {
	s.mu.Lock()
	if s.helperActiveLocked(grant) && grant.failure == nil {
		grant.failure = err
	}
	s.mu.Unlock()
}

func (s *Service) handleOpenSSHDial(w http.ResponseWriter, r *http.Request) {
	grant := s.authenticateHelper(w, r)
	if grant == nil {
		return
	}
	if _, ok := query(w, r); !ok || !requireNoBody(w, r) {
		return
	}
	if !hasUpgradeToken(r.Header.Values("Connection"), "upgrade") ||
		!hasUpgradeToken(r.Header.Values("Upgrade"), "sshmon-bridge") {
		writeError(w, invalidRequest("sshmon-bridge upgrade is required"))
		return
	}
	if !s.reserveHelperBridge(grant) {
		writeError(w, context.Canceled)
		return
	}
	defer s.sshWork.Done()
	ctx, cancel := grant.requestContext(r.Context())
	dialCtx, stopDial := context.WithTimeout(ctx, openSSHDialTimeout(grant.target.TimeoutSeconds))
	defer cancel()
	lane := conn.LaneBulk
	if grant.kind == conn.StreamKindPTY {
		lane = conn.LaneInteractive
	}
	remote, route, err := s.dialer.DialOpenSSH(dialCtx, grant.plan, lane)
	stopDial()
	if err != nil {
		s.recordHelperFailure(grant, err)
		writeError(w, err, targetSecrets(grant.target)...)
		return
	}
	defer remote.Close()
	if err := ctx.Err(); err != nil {
		writeError(w, err)
		return
	}
	wire, err := upgradeStream(w)
	if err != nil {
		return
	}
	defer wire.Close()

	// OpenSSH can keep this transport in its ControlMaster after the
	// originating session is gone. The token only authorizes its creation.
	route.RTTms, route.ObservedAt = -1, s.now().UTC()
	unpublish := grant.master.PublishRoute(route)
	defer unpublish()
	s.mu.Lock()
	if binding := grant.binding; binding.ctx != nil && binding.ctx.Err() == nil {
		s.lifecycle.PublishRoute(binding.sessionID, route)
	}
	s.mu.Unlock()
	stopOpening := context.AfterFunc(grant.ctx, func() {
		if !grant.master.Authenticated() {
			_ = wire.Close()
			_ = remote.Close()
		}
	})
	defer stopOpening()
	bridgeOpenSSHTransport(s.ctx, wire, remote)
}

func openSSHDialTimeout(seconds int) time.Duration {
	if seconds <= 0 {
		return 30 * time.Second
	}
	return time.Duration(min(seconds, 300)) * time.Second
}

func (s *Service) reserveHelperBridge(grant *helperGrant) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.helperActiveLocked(grant) {
		return false
	}
	s.sshWork.Add(1)
	return true
}

func bridgeOpenSSHTransport(ctx context.Context, wire, remote net.Conn) {
	stop := context.AfterFunc(ctx, func() { _ = wire.Close(); _ = remote.Close() })
	defer stop()
	in := make(chan struct{})
	go func() {
		defer close(in)
		if _, err := io.Copy(remote, wire); err == nil {
			if c, ok := remote.(interface{ CloseWrite() error }); ok {
				_ = c.CloseWrite()
			}
		} else {
			_ = remote.Close()
		}
	}()
	_, _ = io.Copy(wire, remote)
	_ = wire.Close()
	_ = remote.Close()
	<-in
}
