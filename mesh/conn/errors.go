package conn

import (
	"context"
	"errors"
	"io"
	"net"
	"regexp"
	"sort"
	"strings"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// APIError is the unified HTTP error response body for /v1/conn/* endpoints and
// the optional error payload carried by SSE `state` events.
type APIError struct {
	Upgrade       *proto.Upgrade    `json:"upgrade,omitempty"`
	Code          ErrorCode         `json:"code"`
	Message       string            `json:"message"`
	Retryable     bool              `json:"retryable"`
	Stage         ErrorStage        `json:"stage,omitempty"`
	Reason        proto.DenyReason  `json:"reason,omitempty"`
	Detail        *proto.DenyDetail `json:"-"`
	engineReasons *[]EngineReason
}

// EngineReasons returns the Q48 detail codes when the error concerns engine selection.
func (e APIError) EngineReasons() []EngineReason {
	if e.engineReasons == nil {
		return nil
	}
	return append([]EngineReason{}, (*e.engineReasons)...)
}

func (e APIError) Error() string {
	if e.Code == "" {
		return e.Message
	}
	return string(e.Code) + ": " + e.Message
}

func (e APIError) Is(target error) bool {
	return (e.Code == ErrCodeOpenSSHUnsupported && target == ErrOpenSSHUnsupported) ||
		(e.Code == ErrCodeInvalidRequest && target == ErrInvalidTarget)
}

const redactedPlaceholder = "[REDACTED]"

var (
	pemPrivateKeyFullRe      = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)
	pemPrivateKeyTruncatedRe = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*$`)
	bearerTokenRe            = regexp.MustCompile(`(?i)\b(bearer)(\s+)(?:\[REDACTED\]|[^\s,;'"` + "`" + `)\]]+)`)
	secretDoubleQuotedRe     = regexp.MustCompile(`(?i)\b(password|passphrase|secret)("?\s*[:=]\s*)"(?:[^"\\]|\\.)*"`)
	secretSingleQuotedRe     = regexp.MustCompile(`(?i)\b(password|passphrase|secret)('?\s*[:=]\s*)'(?:[^'\\]|\\.)*'`)
	secretUnquotedRe         = regexp.MustCompile(`(?i)\b(password|passphrase|secret)(\s*[:=]\s*)(?:\[REDACTED\]|[^\s,;'"` + "`" + `)\]}]+)`)
)

// ClassifyError maps err into the three frozen Lifecycle retry categories.
// Auth and hostIdentity errors are never retried automatically (P1-00 §7 #13).
func ClassifyError(err error) ErrorClass {
	if err == nil {
		return ErrorClassTransient
	}
	if apiErr, ok := extractAPIError(err); ok {
		switch apiErr.Code {
		case ErrCodeAuthRequired, ErrCodeAuthFailed:
			return ErrorClassAuth
		case ErrCodeHostKeyUnknown, ErrCodeHostKeyChanged, ErrCodeHostKeyRevoked:
			return ErrorClassHostIdentity
		default:
			return ErrorClassTransient
		}
	}
	if isHostIdentityError(err) {
		return ErrorClassHostIdentity
	}
	if isAuthSentinelError(err) || isAuthErrorMessage(strings.ToLower(err.Error())) {
		return ErrorClassAuth
	}
	return ErrorClassTransient
}

// ToAPIError converts err into a sanitized wire APIError carrying a frozen ErrorCode
// and frozen retryability derived from ErrorCode.Retryable() (P1-00 §8 Q10/Q20).
func ToAPIError(err error, stage ErrorStage, secrets ...string) APIError {
	if err == nil {
		return APIError{}
	}
	if apiErr, ok := extractAPIError(err); ok {
		if apiErr.Code == "" {
			apiErr.Code = ErrCodeInternal
		}
		if apiErr.Stage == "" {
			apiErr.Stage = stage
		}
		apiErr.Message = SanitizeErrorMessage(apiErr.Message, secrets...)
		apiErr.Retryable = apiErr.Code.Retryable()
		return apiErr
	}

	code, defaultStage := mapErrorToCode(err)
	if stage == "" {
		stage = defaultStage
	}
	return APIError{
		Code:      code,
		Message:   SanitizeErrorMessage(err.Error(), secrets...),
		Retryable: code.Retryable(),
		Stage:     stage,
		Reason:    authRequiredReason(code, err),
	}
}

func authRequiredReason(code ErrorCode, err error) proto.DenyReason {
	switch {
	case code != ErrCodeAuthRequired:
		return ""
	case errors.Is(err, sshcore.ErrConfigChanged):
		return AuthRequiredConfigChanged
	case errors.Is(err, sshcore.ErrTransportGone):
		return AuthRequiredTransportUnavailable
	default:
		return AuthRequiredCredentialsRequired
	}
}

// ShouldRetry reports whether Lifecycle may automatically reconnect after err.
func ShouldRetry(err error) bool {
	if err == nil {
		return false
	}
	return ClassifyError(err) == ErrorClassTransient && ToAPIError(err, "").Retryable
}

// SanitizeErrorMessage removes explicit secrets, PEM private key blocks,
// Bearer tokens, and inline password/passphrase/secret values from msg (P1-00 §8 Q20).
func SanitizeErrorMessage(msg string, secrets ...string) string {
	if msg == "" {
		return ""
	}
	out := redactExplicitSecrets(msg, secrets)
	out = pemPrivateKeyFullRe.ReplaceAllString(out, redactedPlaceholder)
	out = pemPrivateKeyTruncatedRe.ReplaceAllString(out, redactedPlaceholder)
	out = bearerTokenRe.ReplaceAllString(out, "${1}${2}"+redactedPlaceholder)
	out = secretDoubleQuotedRe.ReplaceAllString(out, `${1}${2}"`+redactedPlaceholder+`"`)
	out = secretSingleQuotedRe.ReplaceAllString(out, `${1}${2}'`+redactedPlaceholder+`'`)
	out = secretUnquotedRe.ReplaceAllString(out, "${1}${2}"+redactedPlaceholder)
	return out
}

func redactExplicitSecrets(msg string, secrets []string) string {
	if len(secrets) == 0 {
		return msg
	}
	uniq := make([]string, 0, len(secrets))
	seen := make(map[string]struct{}, len(secrets))
	for _, s := range secrets {
		if s == "" {
			continue
		}
		if _, exists := seen[s]; exists {
			continue
		}
		seen[s] = struct{}{}
		uniq = append(uniq, s)
	}
	if len(uniq) == 0 {
		return msg
	}
	// Replace longest secrets first in a single pass to prevent partial leaks
	// and avoid re-scanning already inserted "[REDACTED]" tokens.
	sort.Slice(uniq, func(i, j int) bool {
		if len(uniq[i]) != len(uniq[j]) {
			return len(uniq[i]) > len(uniq[j])
		}
		return uniq[i] < uniq[j]
	})
	pairs := make([]string, 0, len(uniq)*2)
	for _, s := range uniq {
		pairs = append(pairs, s, redactedPlaceholder)
	}
	return strings.NewReplacer(pairs...).Replace(msg)
}

func extractAPIError(err error) (APIError, bool) {
	var apiErr APIError
	if errors.As(err, &apiErr) {
		return apiErr, true
	}
	var apiErrPtr *APIError
	if errors.As(err, &apiErrPtr) && apiErrPtr != nil {
		return *apiErrPtr, true
	}
	return peerDenialAPIError(err)
}

func peerDenialAPIError(err error) (APIError, bool) {
	var denial proto.PeerDenial
	if !errors.As(err, &denial) {
		var ptr *proto.PeerDenial
		if !errors.As(err, &ptr) || ptr == nil {
			return APIError{}, false
		}
		denial = *ptr
	}
	reason := denial.DenyReason.Normalize()
	var detail *proto.DenyDetail
	switch {
	case reason == proto.DenyExpired && denial.ExpiresAt != nil:
		detail = &proto.DenyDetail{ExpiresAt: denial.ExpiresAt}
	case reason == proto.DenyRevoked && denial.RevokedAt != nil:
		detail = &proto.DenyDetail{RevokedAt: denial.RevokedAt}
	}
	return APIError{Code: ErrCodePolicyDenied, Message: denial.Error(), Stage: StageRoute, Reason: reason, Detail: detail}, true
}

func isHostIdentityError(err error) bool {
	if errors.Is(err, ErrHostKeyRevoked) ||
		errors.Is(err, sshcore.ErrHostKeyRevoked) ||
		errors.Is(err, sshcore.ErrHostKeyChanged) ||
		errors.Is(err, sshcore.ErrHostKeyUnknown) ||
		errors.Is(err, sshcore.ErrHostTrustRejected) {
		return true
	}
	var revokedErr *knownhosts.RevokedError
	if errors.As(err, &revokedErr) {
		return true
	}
	var keyErr *knownhosts.KeyError
	return errors.As(err, &keyErr)
}

func isAuthSentinelError(err error) bool {
	if errors.Is(err, sshcore.ErrAuthFailed) || errors.Is(err, sshcore.ErrAuthRequired) || errors.Is(err, sshcore.ErrPassphraseRequired) {
		return true
	}
	var passphraseErr *ssh.PassphraseMissingError
	return errors.As(err, &passphraseErr)
}

func isAuthErrorMessage(lower string) bool {
	return strings.Contains(lower, "unable to authenticate") ||
		strings.Contains(lower, "no supported methods remain")
}

func mapErrorToCode(err error) (ErrorCode, ErrorStage) {
	var revokedErr *knownhosts.RevokedError
	if errors.Is(err, ErrHostKeyRevoked) || errors.Is(err, sshcore.ErrHostKeyRevoked) || errors.As(err, &revokedErr) {
		return ErrCodeHostKeyRevoked, StageHostIdentity
	}
	if errors.Is(err, sshcore.ErrHostKeyChanged) {
		return ErrCodeHostKeyChanged, StageHostIdentity
	}
	if errors.Is(err, sshcore.ErrHostKeyUnknown) {
		return ErrCodeHostKeyUnknown, StageHostIdentity
	}
	var keyErr *knownhosts.KeyError
	if errors.As(err, &keyErr) && keyErr != nil {
		if len(keyErr.Want) > 0 {
			return ErrCodeHostKeyChanged, StageHostIdentity
		}
		return ErrCodeHostKeyUnknown, StageHostIdentity
	}
	if errors.Is(err, sshcore.ErrHostTrustRejected) {
		lower := strings.ToLower(err.Error())
		switch {
		case strings.Contains(lower, "revoked"):
			return ErrCodeHostKeyRevoked, StageHostIdentity
		case strings.Contains(lower, "changed"):
			return ErrCodeHostKeyChanged, StageHostIdentity
		default:
			return ErrCodeHostKeyUnknown, StageHostIdentity
		}
	}

	var passphraseErr *ssh.PassphraseMissingError
	if errors.Is(err, sshcore.ErrScopeInvalidated) {
		return ErrCodePolicyDenied, StageAuth
	}
	if errors.Is(err, sshcore.ErrAuthRequired) || errors.Is(err, sshcore.ErrPassphraseRequired) || errors.As(err, &passphraseErr) {
		return ErrCodeAuthRequired, StageAuth
	}
	if errors.Is(err, sshcore.ErrAuthFailed) || isAuthErrorMessage(strings.ToLower(err.Error())) {
		return ErrCodeAuthFailed, StageAuth
	}

	if errors.Is(err, sshcore.ErrPromptCancelled) || errors.Is(err, context.Canceled) {
		return ErrCodeCancelled, ""
	}
	var netErr net.Error
	if errors.Is(err, sshcore.ErrPromptTimedOut) ||
		errors.Is(err, context.DeadlineExceeded) ||
		(errors.As(err, &netErr) && netErr != nil && netErr.Timeout()) {
		return ErrCodeTimedOut, ""
	}

	if errors.Is(err, ErrOpenSSHUnsupported) {
		return ErrCodeOpenSSHUnsupported, StageRoute
	}
	if errors.Is(err, ErrRouteUnavailable) {
		return ErrCodeRouteUnavailable, StageRoute
	}
	if errors.Is(err, ErrTrustReadOnly) || errors.Is(err, ErrTrustHashed) {
		return ErrCodeTrustReadOnly, StageHostIdentity
	}
	if errors.Is(err, ErrInvalidTarget) ||
		errors.Is(err, sshcore.ErrInvalidRequest) ||
		errors.Is(err, ErrPromptIDMismatch) ||
		errors.Is(err, ErrInvalidPromptReason) {
		return ErrCodeInvalidRequest, ""
	}

	var opErr *net.OpError
	var dnsErr *net.DNSError
	if errors.As(err, &opErr) ||
		errors.As(err, &dnsErr) ||
		errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, net.ErrClosed) {
		return ErrCodeUnreachable, StageTCP
	}
	return ErrCodeInternal, ""
}
