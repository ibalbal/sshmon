package sshcore

import (
	"slices"
	"sync"
)

// PooledClientMeta retains only non-secret session metadata for an active PooledClient.
// It never stores ConnectionRequest or any authentication material (P2-11-interface B.1).
type PooledClientMeta struct {
	ServerID              string
	Host                  string
	Port                  int
	Username              string
	PreferredLocale       string
	PersistentSessionMode string
	PersistentSessionName string
}

// MetaFromRequest extracts the non-secret session metadata of req.
func MetaFromRequest(req ConnectionRequest) PooledClientMeta { return pooledClientMetaFromRequest(req) }

func pooledClientMetaFromRequest(req ConnectionRequest) PooledClientMeta {
	return PooledClientMeta{
		ServerID:              req.ServerID,
		Host:                  req.Host,
		Port:                  req.Port,
		Username:              req.Username,
		PreferredLocale:       req.PreferredLocale,
		PersistentSessionMode: req.PersistentSessionMode,
		PersistentSessionName: req.PersistentSessionName,
	}
}

// PooledClient is a ref-counted handle to a shared multiplexed *ssh.Client.
type PooledClient struct {
	pool        *Pool
	entry       *poolEntry
	meta        PooledClientMeta // this lease's own session parameters (K8-4)
	owner       *BusinessOwner
	ownsOwner   bool
	fresh       bool
	auth        []EndpointAuthResult
	releaseOnce sync.Once
}

// EndpointAuthResult records the accepted candidate of a newly authenticated
// endpoint. Reused and recovered transports produce no confirmations.
type EndpointAuthResult struct {
	Index            int
	PromptID         string
	PasswordAccepted bool
}

func (pc *PooledClient) AuthenticationResults() []EndpointAuthResult {
	if pc == nil {
		return nil
	}
	return slices.Clone(pc.auth)
}

// Meta returns the non-secret interactive session metadata associated with this handle.
func (pc *PooledClient) Meta() PooledClientMeta {
	if pc == nil {
		return PooledClientMeta{}
	}
	return pc.meta
}

// Identity returns the immutable authentication identity of this transport.
// It never leaves the Go process.
func (pc *PooledClient) Identity() AuthIdentity {
	if pc == nil || pc.entry == nil {
		return AuthIdentity{}
	}
	return pc.entry.identity
}

// Client opens channels owned by this business operation.
func (pc *PooledClient) Client() SSHChannels {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil || pc.entry.dialed.client == nil {
		return nil
	}
	return gatedChannels{pc: pc, client: pc.entry.dialed.client}
}

// IsAlive reports whether the underlying pooled SSH transport is still open and un-evicted.
func (pc *PooledClient) IsAlive() bool {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil || pc.entry.dialed.client == nil {
		return false
	}
	return !pc.entry.isClosed()
}

// Done returns a channel that closes immediately when the underlying SSH transport terminates or is evicted.
func (pc *PooledClient) Done() <-chan struct{} {
	if pc == nil || pc.entry == nil || pc.entry.closedCh == nil {
		return closedSignalChan
	}
	return pc.entry.closedCh
}

// ServerVersion returns the SSH server version banner observed during handshake.
func (pc *PooledClient) ServerVersion() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.serverVersion
}

// HostKeyAlgorithm returns the verified host key algorithm.
func (pc *PooledClient) HostKeyAlgorithm() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.hostKeyAlgorithm
}

// HostKeyFingerprint returns the verified SHA256 host key fingerprint.
func (pc *PooledClient) HostKeyFingerprint() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.hostKeyFingerprint
}

// HandshakeRTTms returns the measured TCP+SSH handshake duration in milliseconds, or -1 if unknown.
func (pc *PooledClient) HandshakeRTTms() int {
	if pc == nil || pc.entry == nil || !pc.entry.hasHandshakeRTT || pc.entry.handshakeRTTMs < 0 {
		return -1
	}
	return pc.entry.handshakeRTTMs
}

// Release decrements the ref count for this pooled connection.
func (pc *PooledClient) Release() {
	if pc == nil || pc.pool == nil || pc.entry == nil {
		return
	}
	pc.releaseOnce.Do(func() {
		if pc.ownsOwner {
			pc.owner.Close()
		}
		pc.pool.releaseEntry(pc.entry)
	})
}

// Invalidate closes and evicts this pooled connection so the next Acquire dials fresh.
func (pc *PooledClient) Invalidate() {
	if pc == nil || pc.pool == nil || pc.entry == nil {
		return
	}
	pc.pool.evictEntry(pc.entry)
	pc.Release()
}
