package sshcore

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"
)

// CredentialSource is scoped to the current dial. The provider must respect
// ctx and may return material only for the requested endpoint and factor.
type CredentialSource interface {
	Credential(context.Context, CredentialRequest) (CredentialResult, error)
}
type CredentialSourceFunc func(context.Context, CredentialRequest) (CredentialResult, error)

func (f CredentialSourceFunc) Credential(ctx context.Context, r CredentialRequest) (CredentialResult, error) {
	return f(ctx, r)
}

type CredentialNeed string

const (
	NeedPassword             CredentialNeed = "password"
	NeedPrivateKey           CredentialNeed = "privateKey"
	NeedPassphrase           CredentialNeed = "passphrase"
	NeedCertificate          CredentialNeed = "certificatePEM"
	NeedExternalCertificates CredentialNeed = "externalKeyCertificates"
)

type CredentialRequest struct {
	ServerID, RecordID, Role string
	Index                    int
	Host, Username           string
	Port                     int
	CredentialRevision       string
	Need                     CredentialNeed
}
type CredentialStatus string

const (
	CredentialAvailable   CredentialStatus = "available"
	CredentialMissing     CredentialStatus = "missing"
	CredentialStale       CredentialStatus = "stale"
	CredentialCancelled   CredentialStatus = "cancelled"
	CredentialUnavailable CredentialStatus = "unavailable"
)

type CredentialResult struct {
	Status                                              CredentialStatus
	PromptID                                            string
	Password, PrivateKeyPEM, Passphrase, CertificatePEM string
	ExternalKeyCertificates                             map[string]string
}

func (CredentialResult) String() string   { return "<redacted>" }
func (CredentialResult) GoString() string { return "<redacted>" }
func (CredentialResult) MarshalJSON() ([]byte, error) {
	return nil, errors.New("SSH material is not serializable")
}

var (
	ErrCredentialsRequired = fmt.Errorf("%w: credentialsRequired", ErrAuthRequired)
	ErrConfigChanged       = fmt.Errorf("%w: configChanged", ErrAuthRequired)
)

// credentialPull belongs to one endpoint of one handshake. Even a missing
// factor is looked up at most once across methods and encrypted key files.
type credentialPull struct {
	mu       sync.Mutex
	source   CredentialSource
	endpoint CredentialRequest
	calls    map[CredentialNeed]*credentialCall
}
type credentialCall struct {
	done   chan struct{}
	result CredentialResult
	err    error
}

func (p *credentialPull) clear() {
	if p == nil {
		return
	}
	p.mu.Lock()
	p.source = nil
	for _, c := range p.calls {
		c.result = CredentialResult{}
	}
	p.calls = nil
	p.mu.Unlock()
}

func (p *credentialPull) get(ctx context.Context, need CredentialNeed) (CredentialResult, error) {
	if p == nil {
		return CredentialResult{}, nil
	}
	if err := ctx.Err(); err != nil {
		return CredentialResult{}, err
	}
	p.mu.Lock()
	src := p.source
	if src == nil {
		p.mu.Unlock()
		return CredentialResult{}, ErrAttemptAborted
	}
	if c := p.calls[need]; c != nil {
		p.mu.Unlock()
		select {
		case <-c.done:
		case <-ctx.Done():
			return CredentialResult{}, ctx.Err()
		}
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.source == nil {
			return CredentialResult{}, ErrAttemptAborted
		}
		return c.result, c.err
	}
	c := &credentialCall{done: make(chan struct{})}
	if p.calls == nil {
		p.calls = make(map[CredentialNeed]*credentialCall)
	}
	p.calls[need] = c
	req := p.endpoint
	req.Need = need
	p.mu.Unlock()
	result, err := fetchCredential(ctx, src, req)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.source == nil {
		result, err = CredentialResult{}, ErrAttemptAborted
	}
	c.result, c.err = result, err
	close(c.done)
	return result, err
}

func fetchCredential(parent context.Context, src CredentialSource, req CredentialRequest) (CredentialResult, error) {
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	r, err := src.Credential(ctx, req)
	if parent.Err() != nil {
		return CredentialResult{}, parent.Err()
	}
	if ctx.Err() != nil || err != nil {
		return CredentialResult{}, ErrCredentialsRequired
	}
	switch r.Status {
	case CredentialMissing:
		return CredentialResult{}, nil
	case CredentialStale:
		return CredentialResult{}, ErrConfigChanged
	case CredentialCancelled:
		return CredentialResult{}, ErrPromptCancelled
	case CredentialAvailable:
		out := CredentialResult{Status: r.Status, PromptID: r.PromptID}
		switch req.Need {
		case NeedPassword:
			out.Password = r.Password
		case NeedPrivateKey:
			out.PrivateKeyPEM = r.PrivateKeyPEM
		case NeedCertificate:
			out.CertificatePEM = r.CertificatePEM
		case NeedPassphrase:
			out.Passphrase = r.Passphrase
		case NeedExternalCertificates:
			out.ExternalKeyCertificates = r.ExternalKeyCertificates
		default:
			return CredentialResult{}, ErrInvalidRequest
		}
		return out, nil
	default:
		return CredentialResult{}, ErrCredentialsRequired
	}
}
