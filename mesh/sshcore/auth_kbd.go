package sshcore

import (
	"errors"
	"fmt"
	"strings"

	"golang.org/x/crypto/ssh"
)

// passwordCandidate is the endpoint's single password-method candidate: the
// static password if it was not already rejected, otherwise the one
// interactive password prompt. It records the tag of what it submits so the
// scheduler can attribute acceptance (K7-1, K7-3).
// loadPassword is entered only for a server-requested password factor.
// A missing saved password can still be supplied interactively.
func (b *candidateBuilder) loadPassword() error {
	a := b.state
	a.mu.Lock()
	pull, skip := a.spec.pull, a.revoked || a.spec.Password != "" || a.staticRejected
	a.mu.Unlock()
	if pull == nil || skip {
		return nil
	}
	result, err := pull.get(b.ctx, NeedPassword)
	if err != nil {
		a.abort(err)
		return err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked {
		return ErrAuthFailed
	}
	a.spec.Password = result.Password
	a.passwordPromptID = result.PromptID
	return nil
}

func (b *candidateBuilder) promptBroker() PromptAsker {
	b.state.mu.Lock()
	defer b.state.mu.Unlock()
	return b.state.broker
}

func (b *candidateBuilder) passwordCandidate() *authCandidate {
	state := b.state
	c := &authCandidate{method: "password"}
	c.auth = ssh.PasswordCallback(func() (string, error) {
		if aerr := state.abortedErr(); aerr != nil {
			return "", aerr
		}
		if err := b.loadPassword(); err != nil {
			return "", err
		}
		pw, ok := state.staticPassword()
		state.mu.Lock()
		id, user, host := state.passwordPromptID, state.spec.Username, state.spec.Host
		state.mu.Unlock()
		if !ok {
			if state.isRevoked() {
				return "", ErrAuthFailed
			}
			if b.promptBroker() == nil {
				state.abort(ErrCredentialsRequired)
				return "", ErrCredentialsRequired
			}
			var err error
			if pw, id, err = b.askPassword(fmt.Sprintf("%s@%s's password:", user, host), "", false); err != nil {
				return "", err
			}
		}
		tag, err := state.passwordTag("password", pw)
		if err != nil {
			return "", err
		}
		c.notePassword("password", tag, id, ok)
		return pw, nil
	})
	return c
}

// askPassword reserves the single interactive password prompt of the endpoint
// (B3) and asks it.
func (b *candidateBuilder) askPassword(promptText, instruction string, echo bool) (string, string, error) {
	state := b.state
	allowed, wasCancelled := state.claimPasswordPrompt()
	if !allowed {
		if wasCancelled {
			return "", "", ErrPromptCancelled
		}
		return "", "", ErrAuthFailed
	}
	resp, err := b.ask(PromptPassword, "输入 SSH 密码", promptText, instruction, echo, nil)
	if err != nil {
		if errors.Is(err, ErrPromptCancelled) {
			state.markPasswordCancelled()
		}
		return "", "", err
	}
	ans := resp.Secret
	if ans == "" && len(resp.Answers) > 0 {
		ans = resp.Answers[0]
	}
	return ans, resp.PromptID, nil
}

// ask sends one prompt and turns cancellation into a terminal abort.
func (b *candidateBuilder) ask(kind string, title, promptText, instruction string, echo bool, questions []PromptQuestion) (PromptResponse, error) {
	state := b.state
	serverID, jumpHop, host, port, username, revoked := state.promptMeta()
	if revoked {
		return PromptResponse{}, ErrAuthFailed
	}
	broker := b.promptBroker()
	if broker == nil {
		return PromptResponse{}, ErrAuthFailed
	}
	resp, err := broker.Ask(b.ctx, PromptItem{
		SessionID: b.sessionID, ServerID: serverID, JumpHop: jumpHop, Kind: kind,
		Host: host, Port: port, Username: username, Title: title,
		Instruction: strings.TrimSpace(instruction), PromptText: strings.TrimSpace(promptText),
		Echo: echo, Questions: questions,
	})
	if err != nil {
		abortIfTerminalPromptErr(state, err)
		return PromptResponse{}, err
	}
	if !resp.Accepted {
		state.abort(ErrPromptCancelled)
		return PromptResponse{}, ErrPromptCancelled
	}
	if err := state.abortedErr(); err != nil {
		return PromptResponse{}, err
	}
	if state.isRevoked() {
		return PromptResponse{}, ErrAuthFailed
	}
	return resp, nil
}

// kbdCandidate is one complete keyboard-interactive method exchange (every
// info-request round until the server's verdict). Its answers are classified
// per round: a recognised password (tagged, one-time gated), an OTP (a
// value-less step), or an unattributable answer set, which makes the
// resulting identity unprovable (K1-5, K7-2).
func (b *candidateBuilder) kbdCandidate(allowStaticPassword, allowPasswordPrompt bool) *authCandidate {
	state := b.state
	c := &authCandidate{method: "keyboard-interactive"}
	c.auth = ssh.KeyboardInteractive(func(name, instruction string, questions []string, echos []bool) ([]string, error) {
		if aerr := state.abortedErr(); aerr != nil {
			return nil, aerr
		}
		if state.isRevoked() {
			return nil, ErrAuthFailed
		}
		if len(questions) == 0 {
			c.noteAnswers(0, false)
			return nil, nil
		}
		if len(questions) > 1 {
			return b.kbdChallenge(c, name, instruction, questions, echos)
		}
		q := questions[0]
		echo := len(echos) > 0 && echos[0]
		isOTP := isOTPOrChallengePrompt(instruction, q, false)
		isPwd := isPasswordPrompt(q) && !isOTP

		submitPassword := func(pw, id string, static bool) ([]string, error) {
			tag, err := state.passwordTag("keyboard-interactive", pw)
			if err != nil {
				return nil, err
			}
			c.notePassword("keyboard-interactive", tag, id, static)
			c.noteAnswers(1, false)
			return []string{pw}, nil
		}
		if !isOTP && !isPwd {
			return b.kbdChallenge(c, name, instruction, questions, echos)
		}
		if allowStaticPassword && isPwd {
			if err := b.loadPassword(); err != nil {
				return nil, err
			}
			if pw, ok := state.takeStaticPasswordForKbdInt(); ok {
				state.mu.Lock()
				id := state.passwordPromptID
				state.mu.Unlock()
				return submitPassword(pw, id, true)
			}
		}
		if b.promptBroker() != nil {
			if isPwd {
				if !allowPasswordPrompt {
					return nil, ErrAuthFailed
				}
				pw, id, err := b.askPassword(q, instruction, echo)
				if err != nil {
					return nil, err
				}
				return submitPassword(pw, id, false)
			}
			resp, err := b.ask(PromptOneTimeCode, "二次验证 (2FA / OTP)", q, instruction, echo, nil)
			if err != nil {
				return nil, err
			}
			ans := resp.Secret
			if ans == "" && len(resp.Answers) > 0 {
				ans = resp.Answers[0]
			}
			// The OTP value never enters the identity; the step does.
			c.noteAnswers(1, false, authFactor{method: "keyboard-interactive", source: "otp"})
			return []string{ans}, nil
		}
		// Non-interactive fallback: the static password once for a generic,
		// non-OTP prompt.
		state.abort(ErrCredentialsRequired)
		return nil, ErrCredentialsRequired
	})
	return c
}

// kbdChallenge asks a multi-question challenge. Its answers cannot be
// attributed to known factors, so an exchange that succeeds with them leaves
// the identity unprovable.
func (b *candidateBuilder) kbdChallenge(c *authCandidate, name, instruction string, questions []string, echos []bool) ([]string, error) {
	if b.promptBroker() == nil {
		return nil, ErrAuthFailed
	}
	qs := make([]PromptQuestion, len(questions))
	for i, q := range questions {
		qs[i] = PromptQuestion{Text: strings.TrimSpace(q), Echo: i < len(echos) && echos[i]}
	}
	title := strings.TrimSpace(name)
	if title == "" {
		title = "Verification"
	}
	resp, err := b.ask(PromptChallenge, title, "", instruction, false, qs)
	if err != nil {
		return nil, err
	}
	if len(resp.Answers) != len(questions) {
		return nil, ErrAuthFailed
	}
	c.noteAnswers(len(questions), true, authFactor{method: "keyboard-interactive", source: "challenge"})
	return append([]string(nil), resp.Answers...), nil
}
