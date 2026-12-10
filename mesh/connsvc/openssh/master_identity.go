package openssh

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"path/filepath"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func (m *MasterManager) controlPath(opts Options) string {
	req := opts.Target.ToConnectionRequest(conn.RouteStep{PeerService: opts.Target.PeerService})
	req.JumpAliases = opts.JumpAliases
	// Keep a stable, keyed socket name that cannot be used to verify guesses
	// about credentials in the shared SSH identity.
	mac := hmac.New(sha256.New, m.controlKey[:])
	_, _ = mac.Write([]byte(sshcore.ConnectionFingerprint(req)))
	return filepath.Join(m.dir, hex.EncodeToString(mac.Sum(nil)[:controlHashBytes/2]))
}
