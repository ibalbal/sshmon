package connsvc

import (
	"bytes"
	"context"
	"crypto/sha256"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/sshcore"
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
	if prompt.Kind == sshcore.PromptPassphrase {
		if verifyErr := verifyOpenSSHStagedInlineKeyPassphrase(grant, prompt, req.Prompt, value); verifyErr != nil {
			s.recordHelperFailure(grant, verifyErr)
			grant.cancel()
			writeError(w, verifyErr)
			return
		}
	}
	if value != "" && prompt.Kind != string(conn.ErrCodeHostKeyUnknown) {
		grant.auth.addSecret(value)
	}
	writeJSON(w, http.StatusOK, openssh.AskpassReply{Value: value})
}

func verifyOpenSSHStagedInlineKeyPassphrase(grant *helperGrant, prompt conn.Prompt, rawPrompt, passphrase string) error {
	if grant == nil || len(grant.stagedInlineKeys) == 0 {
		return nil
	}
	hopIdx := -1
	declared := grant.target.InlineIdentity
	identityFiles := grant.target.IdentityFiles
	if prompt.JumpHop != nil {
		hopIdx = *prompt.JumpHop
		if hopIdx < 0 || hopIdx >= len(grant.target.JumpChain) {
			return nil
		}
		declared = grant.target.JumpChain[hopIdx].InlineIdentity
		identityFiles = grant.target.JumpChain[hopIdx].IdentityFiles
	}
	stagedPath := grant.stagedInlineKeys[hopIdx]
	if stagedPath == "" || declared == nil || !declared.HasPrivateKey() || strings.TrimSpace(declared.PublicKey) == "" {
		return nil
	}
	// Verify when the prompt names this staged inline key or when no other identity files exist.
	if !strings.Contains(rawPrompt, stagedPath) && !strings.Contains(rawPrompt, filepath.Base(stagedPath)) && len(identityFiles) > 0 {
		return nil
	}
	pemBytes, err := os.ReadFile(stagedPath)
	if err != nil {
		return nil
	}
	defer clear(pemBytes)
	pub, _, passphraseMissing, inspectErr := sshcore.InspectPrivateKey(pemBytes, passphrase)
	if inspectErr != nil || passphraseMissing || pub == nil {
		return nil
	}
	declaredPub, perr := declared.ParsePublicKey()
	if perr != nil || declaredPub == nil || !bytes.Equal(pub.Marshal(), declaredPub.Marshal()) {
		return conn.APIError{
			Code:    conn.ErrCodeInvalidRequest,
			Stage:   conn.StageAuth,
			Message: "decrypted inline private key does not match declared inlineIdentity.publicKey",
		}
	}
	return nil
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
	if binding.ctx == nil {
		return "", conn.AuthRequiredReasonError(conn.AuthRequiredCredentialsRequired)
	}
	askCtx, cancel := context.WithCancel(binding.ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, cancel)
	defer stop()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if !notice {
		if secret, err := s.useOpenSSHCredential(askCtx, grant, prompt); secret != "" || err != nil {
			return secret, sshBusinessError(err)
		}
	}
	if !binding.interactive {
		if prompt.Kind == string(conn.ErrCodeHostKeyUnknown) {
			return "", conn.APIError{Code: conn.ErrCodeHostKeyUnknown, Stage: conn.StageHostIdentity, Message: prompt.PromptText}
		}
		return "", conn.AuthRequiredReasonError(conn.AuthRequiredCredentialsRequired)
	}
	if notice {
		grant.flight.Notify(askCtx, prompt)
		return "", nil
	}
	answer, err := grant.flight.Ask(askCtx, prompt)
	if err != nil {
		return "", sshBusinessError(err)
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
		if prompt.Kind == sshcore.PromptPassword && answer.Secret != "" {
			grant.trackPassword(prompt, answer.PromptID)
		}
		return answer.Secret, nil
	}
}

// Only explicit password endpoints participate in the master's proof gate.
func (g *helperGrant) trackPassword(prompt conn.Prompt, id string) {
	index, method := len(g.target.JumpChain), g.target.AuthMethod
	if prompt.JumpHop != nil {
		index = *prompt.JumpHop
		method = g.target.JumpChain[index].AuthMethod
	}
	if id != "" && strings.EqualFold(strings.TrimSpace(method), "password") {
		g.passwordPrompts[index].Store(&id)
	}
}

func (s *Service) useOpenSSHCredential(ctx context.Context, grant *helperGrant, prompt conn.Prompt) (string, error) {
	need := sshcore.CredentialNeed(prompt.Kind)
	if need != sshcore.NeedPassword && need != sshcore.NeedPassphrase {
		return "", nil
	}
	hop := -1
	if prompt.JumpHop != nil {
		hop = *prompt.JumpHop
	}
	key := openSSHCredential{kind: prompt.Kind, hop: hop}
	s.mu.Lock()
	used := grant.usedCredentials[key]
	grant.usedCredentials[key] = true
	s.mu.Unlock()
	if used {
		return "", nil
	}
	result, err := grant.pull(ctx, hop, need)
	if err != nil {
		return "", err
	}
	if need == sshcore.NeedPassword {
		if result.Password != "" {
			grant.trackPassword(prompt, result.PromptID)
		}
		return result.Password, nil
	}
	return result.Passphrase, nil
}

func (s *Service) recordHelperFailure(grant *helperGrant, err error) {
	if err == nil {
		return
	}
	secrets := grant.auth.secretsSnapshot()
	sanitized := conn.ToAPIError(err, "", secrets...)
	clear(secrets)
	s.mu.Lock()
	if s.helperActiveLocked(grant) && grant.failure == nil {
		grant.failure = sanitized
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
	defer cancel()
	if err := s.validateOpenSSHGrantEgress(grant.plan); err != nil {
		s.recordHelperFailure(grant, err)
		writeError(w, err, grant.auth.secretsSnapshot()...)
		return
	}
	dialCtx, stopDial := context.WithTimeout(ctx, openSSHDialTimeout(grant.target.TimeoutSeconds))
	remote, route, err := s.dialer.DialOpenSSH(dialCtx, grant.plan)
	stopDial()
	if err != nil {
		s.recordHelperFailure(grant, err)
		writeError(w, err, grant.auth.secretsSnapshot()...)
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

func (g *helperGrant) pull(ctx context.Context, hop int, need sshcore.CredentialNeed) (sshcore.CredentialResult, error) {
	t := g.target
	r := sshcore.CredentialRequest{ServerID: t.ServerID, RecordID: t.ServerID, Role: "target", Index: len(t.JumpChain), Host: t.Host, Port: t.Port, Username: t.Username, CredentialRevision: t.CredentialRevision, Need: need}
	if hop >= 0 {
		h := t.JumpChain[hop]
		r.RecordID, r.Role, r.Index, r.Host, r.Port, r.Username, r.CredentialRevision = h.ID, "transit", hop, h.Host, h.Port, h.Username, h.CredentialRevision
	}
	result, err := g.flight.Credential(ctx, r)
	if err != nil {
		return sshcore.CredentialResult{}, err
	}
	switch result.Status {
	case sshcore.CredentialAvailable, sshcore.CredentialMissing:
		return result, nil
	case sshcore.CredentialStale:
		return sshcore.CredentialResult{}, sshcore.ErrConfigChanged
	case sshcore.CredentialCancelled:
		return sshcore.CredentialResult{}, sshcore.ErrPromptCancelled
	default:
		return sshcore.CredentialResult{}, sshcore.ErrCredentialsRequired
	}
}

func (g *helperGrant) identity(ctx context.Context, hop int) (conn.EndpointCredentials, error) {
	id := g.target.InlineIdentity
	if hop >= 0 {
		id = g.target.JumpChain[hop].InlineIdentity
	}
	var ep conn.EndpointCredentials
	if id == nil {
		return ep, nil
	}
	if id.HasPrivateKey() {
		r, err := g.pull(ctx, hop, sshcore.NeedPrivateKey)
		if err != nil {
			return ep, sshBusinessError(err)
		}
		ep.PrivateKeyPEM = r.PrivateKeyPEM
	}
	if id.HasCertificate {
		r, err := g.pull(ctx, hop, sshcore.NeedCertificate)
		if err != nil {
			return conn.EndpointCredentials{}, sshBusinessError(err)
		}
		ep.CertificatePEM = r.CertificatePEM
	}
	return ep, nil
}
