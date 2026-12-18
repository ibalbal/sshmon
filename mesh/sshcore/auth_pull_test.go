package sshcore

import (
	"context"
	"testing"

	"golang.org/x/crypto/ssh"
	"reflect"
)

func TestPullPasswordRequiresAcceptedFactor(t *testing.T) {
	s, cleanup, err := buildAuthScheduler(context.Background(), authSpec{AuthMethod: "password"}, nil, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer cleanup()
	if _, err = s.finish(); err == nil {
		t.Fatal("none success without password")
	}
}

func TestPullSchedulerReleasesHistory(t *testing.T) {
	s, cleanup, err := buildAuthScheduler(context.Background(), authSpec{AuthMethod: "password", Password: "sent"}, nil, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer cleanup()
	c := s.queue[0]
	s.sent = []*authCandidate{c}
	s.accepted = []*authCandidate{c}
	s.close()
	if c.auth != nil || s.sent != nil || s.accepted != nil || s.ep.spec.Password != "" {
		t.Fatal("closed scheduler retains callbacks or material")
	}
}

func TestPullUnknownSingleChallenge(t *testing.T) {
	var kind string
	broker := PromptFunc(func(_ context.Context, p PromptItem) (PromptResponse, error) {
		kind = p.Kind
		return PromptResponse{Accepted: true, Answers: []string{"answer"}}, nil
	})
	s, cleanup, err := buildAuthScheduler(context.Background(), authSpec{AuthMethod: "automatic"}, broker, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer cleanup()
	c := s.newKbd()
	v := reflect.ValueOf(c.auth).Call([]reflect.Value{reflect.ValueOf(""), reflect.ValueOf(""), reflect.ValueOf([]string{"Favorite color?"}), reflect.ValueOf([]bool{true})})
	err, _ = v[1].Interface().(error)
	if err != nil {
		t.Fatal(err)
	}
	s.current = c
	result, err := s.finish()
	if err != nil || kind != PromptChallenge || !result.unprovable {
		t.Fatalf("kind=%s unknown=%t err=%v", kind, result.unprovable, err)
	}
}

func TestPullCandidateOrigin(t *testing.T) {
	count := 0
	pull := &credentialPull{source: CredentialSourceFunc(func(_ context.Context, r CredentialRequest) (CredentialResult, error) {
		count++
		return CredentialResult{Status: CredentialAvailable, Password: "same", PromptID: "saved"}, nil
	})}
	broker := PromptFunc(func(_ context.Context, p PromptItem) (PromptResponse, error) {
		if p.Kind != PromptPassword {
			t.Fatal("wrong prompt", p.Kind)
		}
		return PromptResponse{Accepted: true, Secret: "same", PromptID: "fresh"}, nil
	})
	attempt := newAuthAttempt(context.Background())
	defer attempt.release(nil)
	s, ep, err := newEndpointScheduler(attempt, authSpec{AuthMethod: "password", pull: pull}, broker, "", newAuthObserver())
	if err != nil {
		t.Fatal(err)
	}
	defer s.close()
	raw, err := s.next(&ssh.ClientAuthContext{AllowedMethods: []string{"password"}})
	if err != nil || count != 0 {
		t.Fatalf("unexpected prefetch %v, %d", err, count)
	}
	if v := reflect.ValueOf(raw).Call(nil); v[1].Interface() != nil || count != 1 {
		t.Fatalf("password callback %v, %d", v[1], count)
	}
	rejected := s.current
	next, err := s.next(&ssh.ClientAuthContext{AllowedMethods: []string{"keyboard-interactive"}, TriedMethods: []string{"password"}})
	if err != nil {
		t.Fatal(err)
	}
	accepted := s.current
	v := reflect.ValueOf(next).Call([]reflect.Value{reflect.ValueOf(""), reflect.ValueOf(""), reflect.ValueOf([]string{"Password:"}), reflect.ValueOf([]bool{false})})
	if v[1].Interface() != nil {
		t.Fatal(v[1])
	}
	result, err := s.finish()
	if err != nil || !result.passwordAccepted || result.passwordPromptID != "fresh" || count != 1 {
		t.Fatalf("attribution err=%v accepted=%v id=%q calls=%d", err, result.passwordAccepted, result.passwordPromptID, count)
	}
	s.close()
	if rejected.auth != nil || accepted.auth != nil || ep.spec.pull != nil || ep.broker != nil || pull.source != nil || pull.calls != nil {
		t.Fatal("retained callbacks")
	}
	if v := reflect.ValueOf(raw).Call(nil); v[1].Interface() == nil {
		t.Fatal("old callback survived close")
	}
}

func TestPullLateBrokerAnswer(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	broker := PromptFunc(func(_ context.Context, _ PromptItem) (PromptResponse, error) {
		close(entered)
		<-release
		return PromptResponse{Accepted: true, Secret: "late"}, nil
	})
	attempt := newAuthAttempt(context.Background())
	defer attempt.release(nil)
	s, _, err := newEndpointScheduler(attempt, authSpec{AuthMethod: "password"}, broker, "", newAuthObserver())
	if err != nil {
		t.Fatal(err)
	}
	method, err := s.next(&ssh.ClientAuthContext{AllowedMethods: []string{"password"}})
	if err != nil {
		t.Fatal(err)
	}
	result := make(chan bool, 1)
	go func() {
		v := reflect.ValueOf(method).Call(nil)
		result <- v[0].String() == "" && v[1].Interface() != nil
	}()
	<-entered
	s.close()
	close(release)
	if !<-result {
		t.Fatal("late answer escaped closed endpoint")
	}
}

func TestPullMissingPassword(t *testing.T) {
	for _, pull := range []*credentialPull{nil, {source: CredentialSourceFunc(func(context.Context, CredentialRequest) (CredentialResult, error) {
		return CredentialResult{Status: CredentialMissing}, nil
	})}} {
		s, cleanup, err := buildAuthScheduler(context.Background(), authSpec{AuthMethod: "password", pull: pull}, nil, "", nil)
		if err != nil {
			t.Fatal(err)
		}
		defer cleanup()
		method, err := s.next(&ssh.ClientAuthContext{AllowedMethods: []string{"password"}})
		if err != nil {
			t.Fatal(err)
		}
		v := reflect.ValueOf(method).Call(nil)
		err, _ = v[1].Interface().(error)
		if err != ErrCredentialsRequired {
			t.Errorf("missing: %v", err)
		}
	}
}
