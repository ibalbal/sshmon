package sshcore

import "strings"

type authSpec struct {
	pull                           *credentialPull
	ServerID                       string
	JumpHop                        *int
	Host                           string
	Port                           int
	Username                       string
	AuthMethod                     string
	Password                       string
	PrivateKeyPath                 string
	IdentityFiles                  []string
	PrivateKeyPEM                  string
	Passphrase                     string
	CertificatePath                string
	CertificatePEM                 string
	IdentityAgent                  string
	ExternalKeys                   []ExternalKeySpec
	ExternalSign                   ExternalSignFunc
	ExpectedPublicKey              string
	RequireInlinePrivateKey        bool
	RequireInlineCertificate       bool
	ExpectedCertificateFingerprint string
	// IdentityRecord is the endpoint's identity record ID (hop ID, or the
	// target's ServerID / temporary record); it scopes password tags.
	IdentityRecord string
	// Restricted narrows methods and keys to Allowed (Recover of an identity).
	Restricted bool
	Allowed    []authFactor
}

func authSpecFromRequest(req ConnectionRequest, serverID string, jumpHop *int, host string, port int, opts DialOptions) authSpec {
	sid := strings.TrimSpace(serverID)
	hop := cloneIntPtr(jumpHop)
	user := strings.TrimSpace(req.Username)
	extSign := opts.ExternalSign
	if extSign == nil && opts.Broker != nil {
		extSign = brokerExternalSignFuncWithMeta(opts.Broker, opts.PromptSessionID, sid, hop, host, port, user)
	}
	index := len(req.JumpChain)
	if req.Jump != nil && index == 0 {
		index = 1
	}
	record, role := req.ServerID, identityRoleTarget
	if hop != nil {
		index = *hop
		role = identityRoleTransit
	}
	return authSpec{
		pull:                           newPull(opts, CredentialRequest{ServerID: sid, Index: index, Role: role, RecordID: record, Host: host, Port: port, Username: user, CredentialRevision: req.CredentialRevision}),
		ServerID:                       sid,
		JumpHop:                        hop,
		Host:                           host,
		Port:                           port,
		Username:                       user,
		AuthMethod:                     req.AuthMethod,
		PrivateKeyPath:                 req.PrivateKeyPath,
		IdentityFiles:                  req.IdentityFiles,
		CertificatePath:                req.CertificatePath,
		IdentityAgent:                  req.IdentityAgent,
		ExternalKeys:                   req.ExternalKeys,
		ExternalSign:                   extSign,
		ExpectedPublicKey:              req.ExpectedPublicKey,
		RequireInlinePrivateKey:        req.RequireInlinePrivateKey,
		RequireInlineCertificate:       req.RequireInlineCertificate,
		ExpectedCertificateFingerprint: req.ExpectedCertificateFingerprint,
	}
}

func authSpecFromJump(hop JumpConfig, serverID string, jumpHop *int, host string, port int, opts DialOptions) authSpec {
	sid := strings.TrimSpace(serverID)
	hopIdx := cloneIntPtr(jumpHop)
	user := strings.TrimSpace(hop.Username)
	extSign := opts.ExternalSign
	if extSign == nil && opts.Broker != nil {
		extSign = brokerExternalSignFuncWithMeta(opts.Broker, opts.PromptSessionID, sid, hopIdx, host, port, user)
	}
	index := 0
	if hopIdx != nil {
		index = *hopIdx
	}
	return authSpec{
		pull:                           newPull(opts, CredentialRequest{ServerID: sid, Index: index, Role: identityRoleTransit, RecordID: hop.ID, Host: host, Port: port, Username: user, CredentialRevision: hop.CredentialRevision}),
		ServerID:                       sid,
		JumpHop:                        hopIdx,
		Host:                           host,
		Port:                           port,
		Username:                       user,
		AuthMethod:                     hop.AuthMethod,
		PrivateKeyPath:                 hop.PrivateKeyPath,
		IdentityFiles:                  hop.IdentityFiles,
		CertificatePath:                hop.CertificatePath,
		IdentityAgent:                  hop.IdentityAgent,
		ExternalKeys:                   hop.ExternalKeys,
		ExternalSign:                   extSign,
		ExpectedPublicKey:              hop.ExpectedPublicKey,
		RequireInlinePrivateKey:        hop.RequireInlinePrivateKey,
		RequireInlineCertificate:       hop.RequireInlineCertificate,
		ExpectedCertificateFingerprint: hop.ExpectedCertificateFingerprint,
	}
}

func newPull(opts DialOptions, req CredentialRequest) *credentialPull {
	if opts.CredentialSource == nil {
		return nil
	}
	return &credentialPull{source: opts.CredentialSource, endpoint: req}
}
