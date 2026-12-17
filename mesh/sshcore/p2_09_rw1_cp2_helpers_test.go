package sshcore

import (
	"context"
	"sync"
)

// Each fixture acquisition targets exactly one generation.
func borrowLease(ctx context.Context, p *Pool, pc *PooledClient, req ConnectionRequest) (*PooledClient, error) {
	if pc == nil {
		return nil, ErrAuthRequired
	}
	return p.leaseGeneration(ctx, pc.entry.gen, MetaFromRequest(req))
}

func recoverLease(ctx context.Context, pool *Pool, pc *PooledClient, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	return pool.Recover(ctx, pc.Identity(), chainOf(pc.entry), req, opts)
}

// poolForwardTransport authenticates req for a forward route and recovers its
// identity in the background with the credential-free request (no
// registry: every recovery reauthenticates the route's own identity).
func poolForwardTransport(pool *Pool, req *ConnectionRequest, opts DialOptions) ForwardTransport {
	var mu sync.Mutex
	var identity AuthIdentity
	var chain TransportChain
	background := ConnectionRequest{}
	if req != nil {
		background = *req
	}
	return ForwardTransport{
		Replaces: true,
		Acquire: func(ctx context.Context) (*PooledClient, error) {
			if req == nil {
				return nil, ErrAuthRequired
			}
			pc, err := pool.Authenticate(ctx, *req, opts)
			if err == nil {
				mu.Lock()
				identity, chain = pc.Identity(), chainOf(pc.entry)
				mu.Unlock()
			}
			return pc, err
		},
		Recover: func(ctx context.Context) (*PooledClient, error) {
			mu.Lock()
			id, origin := identity, chain
			mu.Unlock()
			recovery := BackgroundDialOptions(opts)
			recovery.CredentialSource = nil // simulate an offline provider
			pc, err := pool.Recover(ctx, id, origin, background, recovery)
			if err == nil {
				mu.Lock()
				chain = chainOf(pc.entry)
				mu.Unlock()
			}
			return pc, err
		},
	}
}

// fixtureCredentials models a provider outside the connection request.
// Respond only to the requested need, with endpoints ordered outermost first.
func fixtureCredentials(opts DialOptions, endpoints ...CredentialResult) DialOptions {
	if len(endpoints) == 0 {
		return opts
	}
	opts.CredentialSource = CredentialSourceFunc(func(ctx context.Context, req CredentialRequest) (CredentialResult, error) {
		if err := ctx.Err(); err != nil {
			return CredentialResult{}, err
		}
		if req.Index < 0 || req.Index >= len(endpoints) {
			return CredentialResult{Status: CredentialMissing}, nil
		}
		data := endpoints[req.Index]
		out := CredentialResult{Status: CredentialAvailable, PromptID: "fixture"}
		switch req.Need {
		case NeedPassword:
			out.Password = data.Password
		case NeedPassphrase:
			out.Passphrase = data.Passphrase
		case NeedPrivateKey:
			out.PrivateKeyPEM = data.PrivateKeyPEM
		case NeedCertificate:
			out.CertificatePEM = data.CertificatePEM
		case NeedExternalCertificates:
			out.ExternalKeyCertificates = data.ExternalKeyCertificates
		}
		if out.Password == "" && out.Passphrase == "" && out.PrivateKeyPEM == "" && out.CertificatePEM == "" && len(out.ExternalKeyCertificates) == 0 {
			return CredentialResult{Status: CredentialMissing}, nil
		}
		return out, nil
	})
	return opts
}

func fixturePassword(password string) CredentialResult { return CredentialResult{Password: password} }
