package openssh

import (
	"errors"
	"strings"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func TestClassifyExit(t *testing.T) {
	tests := []struct {
		stderr string
		code   conn.ErrorCode
	}{
		{"fixture@host: Permission denied (publickey,password).", conn.ErrCodeAuthFailed},
		{"WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", conn.ErrCodeHostKeyChanged},
		{"WARNING: REVOKED HOST KEY DETECTED!", conn.ErrCodeHostKeyRevoked},
		{"Host key verification failed.", conn.ErrCodeHostKeyUnknown},
		{"ssh: connect to host broken port 22: Connection refused", conn.ErrCodeUnreachable},
		{"Connection timed out during banner exchange", conn.ErrCodeTimedOut},
		{"ssh: auth module error details", conn.ErrCodeInternal},
	}
	for _, tt := range tests {
		var api conn.APIError
		if err := ClassifyExit(255, tt.stderr+" unknown-canary"); !errors.As(err, &api) || api.Code != tt.code {
			t.Fatalf("classifying %q: %v, want %s", tt.stderr, err, tt.code)
		}
		if strings.Contains(api.Message, "unknown-canary") || api.Retryable != tt.code.Retryable() {
			t.Fatalf("unsanitized message or inconsistent retry flag: %+v", api)
		}
	}
	if err := ClassifyExit(7, "Permission denied"); err != nil {
		t.Fatalf("remote exit code treated as local ssh error: %v", err)
	}
}

func TestClassifyPrompt(t *testing.T) {
	tests := []struct {
		request     AskpassRequest
		kind        string
		fingerprint string
		questions   int
	}{
		{AskpassRequest{Prompt: "fixture@example.com's password: "}, sshcore.PromptPassword, "", 0},
		{AskpassRequest{Prompt: "(fixture@example.com) Password: "}, sshcore.PromptPassword, "", 0},
		{AskpassRequest{Prompt: "Enter passphrase for key '/private fixture': "}, sshcore.PromptPassphrase, "", 0},
		{AskpassRequest{Prompt: "ED25519 key fingerprint is SHA256:abcd+/=", Hint: "confirm"}, sshcore.PromptHostKeyUnknown, "SHA256:abcd+/=", 0},
		{AskpassRequest{Prompt: "Confirm user presence", Hint: "none"}, sshcore.PromptChallenge, "", 0},
		{AskpassRequest{Prompt: "Password or OTP?\nEnter your code: "}, sshcore.PromptChallenge, "", 1},
	}
	for _, tt := range tests {
		got := ClassifyPrompt(tt.request)
		if got.Kind != tt.kind || got.Fingerprint != tt.fingerprint || len(got.Questions) != tt.questions ||
			got.PromptText != tt.request.Prompt {
			t.Fatalf("classification of %+v: %+v", tt.request, got)
		}
	}
}

func TestAskpassReplyLimits(t *testing.T) {
	if !ValidAskpassReply(strings.Repeat("x", 1023)) ||
		ValidAskpassReply(strings.Repeat("é", 512)) ||
		ValidAskpassReply("a\nb") || ValidAskpassReply("a\rb") || ValidAskpassReply("a\x00b") {
		t.Fatal("askpass reply length or newline validation diverged from OpenSSH's buffer")
	}
}

func TestStderrBufferRetainsBoundedTail(t *testing.T) {
	var buffer StderrBuffer
	_, _ = buffer.Write([]byte(strings.Repeat("a", 2*maxStderrSize)))
	_, _ = buffer.Write([]byte("tail"))
	got := buffer.String()
	if len(got) != maxStderrSize || !strings.HasSuffix(got, "tail") {
		t.Fatalf("stderr retained %d bytes, missing tail %v", len(got), !strings.HasSuffix(got, "tail"))
	}
}
