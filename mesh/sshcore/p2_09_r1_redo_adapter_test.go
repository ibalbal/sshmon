package sshcore

import "context"

// P2-09-R1 redo adapter (GREEN revision: Authenticate / Borrow / Recover).
//
// Test bodies in p2_09_r1_redo_*_test.go call only these helpers, so the RED and
// GREEN runs use identical scenarios and assertions. Only this file differs
// between the two runs because the redo deletes the old pool API.

type r1Ident = AuthIdentity

// r1Dial performs a fresh authentication.
func r1Dial(ctx context.Context, pool *Pool, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	return pool.Authenticate(ctx, req, opts)
}

// r1IdentityOf returns the identity reference a long-lived holder keeps.
func r1IdentityOf(pc *PooledClient) r1Ident { return pc.Identity() }

// r1Recover re-establishes the original identity for a long-lived holder
// (checkpoint 2: the lost chain is not reused, every endpoint authenticates).
func r1Recover(ctx context.Context, pool *Pool, id r1Ident, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	return pool.Recover(ctx, id, TransportChain{}, req, opts)
}
