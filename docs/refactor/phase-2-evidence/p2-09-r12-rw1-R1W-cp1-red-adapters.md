# P2-09 rework 1 · R1-W · checkpoint 1 — RED adapters (the only files that differ between RED and GREEN runs)

RED runs used a copy of the pre-change mesh/ tree (snapshot taken before any R1-W edit) plus the same rw1 test bodies and these adapters.

## mesh/sshcore/p2_09_rw1_adapter_test.go (RED)
```go
package sshcore

import "golang.org/x/crypto/ssh"

// P2-09 rework 1 · R1-W adapter. Test bodies are shared between the RED and
// GREEN runs; only this file changes (RED: the pre-rework signer tracking).

// rw1BuildSignerCandidates turns signers into the endpoint's tracked
// authentication candidates, reading their per-signer metadata.
func rw1BuildSignerCandidates(state *endpointAuth, signers []ssh.Signer) {
	_ = state.trackSigners(signers)
}

// rw1Revise stamps platform authorization-source revisions on the target and
// every hop, as the client registry does for every proof request.
func rw1Revise(req ConnectionRequest) ConnectionRequest { return req }
```

## mesh/connsvc/p2_09_rw1_adapter_test.go (RED)
```go
package connsvc

import (
	"testing"

	"sshmon/mesh/conn"
)

// P2-09 rework 1 · R1-W adapter. Test bodies are shared between the RED and
// GREEN runs; only this file changes (RED: the pre-rework target digest).

// rw1Constraint returns the request constraint a Handle is bound to for plan,
// and an equality on it.
func rw1Constraint(t *testing.T, s *Service, plan conn.RoutePlan) any {
	t.Helper()
	return s.grants.targetConstraint(plan.Target)
}

func rw1ConstraintEqual(a, b any) bool { return a.([32]byte) == b.([32]byte) }
```
