package sshcore

import (
	"encoding/hex"
	"strings"
)

// OpenSSHMasterKey derives the ControlMaster key of an OpenSSH transport from
// the same declaration logic as AuthIdentity (P2-11 B.11, B.15). OpenSSH
// chooses its factors itself. The key binds only public declarations.
// It names a ControlPath only; it never authorizes sshcore pool reuse.
func OpenSSHMasterKey(req ConnectionRequest, ictx IdentityContext) (string, error) {
	// A ControlPath must be reproducible for a resume that carries no
	// revision: an unnamed target without one keeps the empty record instead
	// of DeclareAuth's never-matching temporary record.
	record := ""
	if strings.TrimSpace(req.ServerID) != "" || canonicalRevision(req.CredentialRevision) != "" {
		record = targetRecordID(req)
	}
	declaration, err := declareAuth(req, ictx, record)
	if err != nil {
		return "", err
	}
	w := &identityWriter{}
	w.str("airtty/openssh/master/v1")
	declaration.header.encode(w)
	w.str(ictx.ReuseDomain)
	w.str(ictx.EffectiveEngine)
	w.str(ictx.EffectiveRoutePolicy)
	w.str(ictx.QuickConnectActionID)
	for _, ep := range declaration.endpoints {
		ep.encode(w)
	}
	key := identityTag("airtty/openssh/master-key/v1", string(w.buf))
	clear(w.buf)
	return hex.EncodeToString(key[:]), nil
}
