package openssh

import (
	"path/filepath"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func (m *MasterManager) controlPath(opts Options) string {
	req := opts.Target.ToConnectionRequest(conn.RouteStep{PeerService: opts.Target.PeerService})
	req.JumpAliases = opts.JumpAliases
	return filepath.Join(m.dir, sshcore.ConnectionFingerprint(req)[:controlHashBytes])
}
