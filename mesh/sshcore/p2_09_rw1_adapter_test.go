package sshcore

import "golang.org/x/crypto/ssh"

// P2-09 rework 1 · R1-W adapter. Test bodies are shared between the RED and
// GREEN runs; only this file changes (GREEN: per-candidate immutable signer
// metadata, platform credentialRevision on every endpoint).

// rw1BuildSignerCandidates turns signers into the endpoint's tracked
// authentication candidates, reading their per-signer metadata.
func rw1BuildSignerCandidates(state *endpointAuth, signers []ssh.Signer) {
	_ = state.signerCandidates(signers)
}

// rw1Revise stamps the credential revision of each endpoint in the request.
func rw1Revise(req ConnectionRequest) ConnectionRequest {
	req.CredentialRevision = "5d0c7a2e-1f3b-4c8d-9e6a-7b2c1d0e3f45"
	hops := append([]JumpConfig(nil), req.JumpChain...)
	for i := range hops {
		hops[i].CredentialRevision = "8a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
	}
	req.JumpChain = hops
	return req
}
