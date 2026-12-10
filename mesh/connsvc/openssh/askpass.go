package openssh

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

const maxAskpassReplyBytes = 1023

type AskpassRequest struct {
	Prompt  string `json:"prompt"`
	Hint    string `json:"hint,omitempty"`
	JumpHop *int   `json:"jumpHop,omitempty"`
}

type AskpassReply struct {
	Value string `json:"value"`
}

var (
	passwordPrompt = regexp.MustCompile("^(?:[^@\\s()]+@[^\\s()']+'s password:|\\([^@\\s()]+@[^\\s()]+\\) [Pp]assword:)$")
	fingerprint    = regexp.MustCompile("SHA256:[A-Za-z0-9+/=]+")
	algorithm      = regexp.MustCompile("([A-Za-z0-9@._+-]+) key fingerprint is (SHA256:[A-Za-z0-9+/=]+)")
)

func ClassifyPrompt(req AskpassRequest) conn.Prompt {
	result := conn.Prompt{PromptText: req.Prompt, JumpHop: req.JumpHop}
	text := strings.TrimSpace(req.Prompt)
	switch {
	case req.Hint == "none":
		result.Kind = sshcore.PromptChallenge
	case req.Hint == "confirm" || (strings.HasPrefix(text, "The authenticity of host '") &&
		strings.Contains(text, "Are you sure you want to continue connecting")):
		result.Kind = sshcore.PromptHostKeyUnknown
		result.Fingerprint = fingerprint.FindString(text)
		if match := algorithm.FindStringSubmatch(text); len(match) == 2 {
			result.Algorithm = match[1]
		}
	case passwordPrompt.MatchString(text):
		result.Kind = sshcore.PromptPassword
	case strings.HasPrefix(text, "Enter passphrase for key '") && strings.HasSuffix(text, "':"):
		result.Kind = sshcore.PromptPassphrase
	default:
		result.Kind = sshcore.PromptChallenge
		result.Questions = []sshcore.PromptQuestion{{Text: req.Prompt}}
	}
	return result
}

func ValidAskpassReply(value string) bool {
	return len(value) <= maxAskpassReplyBytes && !strings.ContainsAny(value, "\x00\r\n")
}

func IsAskpass(args []string) bool {
	if len(args) != 2 || os.Getenv(helperTokenEnv) == "" {
		return false
	}
	self, err := os.Executable()
	if err != nil {
		return false
	}
	selfInfo, err := os.Stat(self)
	if err != nil {
		return false
	}
	wanted, err := os.Stat(os.Getenv("SSH_ASKPASS"))
	return err == nil && os.SameFile(selfInfo, wanted)
}

func RunAskpass(ctx context.Context, prompt string, stdout io.Writer) error {
	payload := AskpassRequest{Prompt: prompt, Hint: os.Getenv("SSH_ASKPASS_PROMPT")}
	if value := os.Getenv(jumpHopEnv); value != "" {
		hop, err := strconv.Atoi(value)
		if err != nil || hop < 0 {
			return errors.New("invalid OpenSSH askpass jump hop")
		}
		payload.JumpHop = &hop
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := newHelperRequest(ctx, http.MethodPost, InternalAskpassPath, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	wire, closeWire, err := openHelperSocket(ctx, 130*time.Second)
	if err != nil {
		return err
	}
	defer closeWire()
	response, err := exchangeHelperRequest(wire, bufio.NewReader(wire), req)
	if err != nil {
		return err
	}
	return writeAskpassReply(response, payload.Hint, stdout)
}

func writeAskpassReply(response *http.Response, hint string, stdout io.Writer) error {
	defer response.Body.Close()
	if response.StatusCode == http.StatusNoContent && hint == "none" {
		return nil
	}
	if response.StatusCode != http.StatusOK {
		return errors.New("OpenSSH askpass request rejected")
	}
	var reply AskpassReply
	if err := json.NewDecoder(io.LimitReader(response.Body, 8*1024)).Decode(&reply); err != nil {
		return err
	}
	if !ValidAskpassReply(reply.Value) {
		return errors.New("invalid OpenSSH askpass reply")
	}
	_, err := io.WriteString(stdout, reply.Value+"\n")
	return err
}
