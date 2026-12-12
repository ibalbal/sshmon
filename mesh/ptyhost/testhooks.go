package ptyhost

import (
	"context"
	"crypto/ed25519"
	"io"

	"sshmon/mesh/proto"
)

// InjectSpec describes a session registered by InjectForTest.
type InjectSpec struct {
	ID       string
	Owner    ed25519.PublicKey
	GrantID  string
	ShareID  string
	Handle   Handle
	RingCap  int
	Stream   io.ReadWriteCloser // optional pre-attached controller (no open handshake)
	OnCancel context.CancelFunc // cancel func of that attachment
}

// InjectForTest registers a running session without the create/attach handshake so tests in
// other packages (netd) can exercise revoke, close and status paths. Not for production use.
func (m *Host) InjectForTest(spec InjectSpec) *Session {
	sess := &Session{
		id:           spec.ID,
		ownerPub:     spec.Owner,
		grantID:      spec.GrantID,
		shareID:      spec.ShareID,
		manager:      m,
		pty:          spec.Handle,
		ringCap:      spec.RingCap,
		ring:         make([]byte, spec.RingCap),
		readLoopDone: make(chan struct{}),
		writeMode:    proto.PTYWriteModeExclusive,
		attachments:  make(map[uint64]*ptyAttachment),
	}
	if spec.Stream != nil {
		sess.controllerID = 1
		sess.attachments[1] = &ptyAttachment{
			gen:    1,
			role:   proto.PTYRoleController,
			cancel: spec.OnCancel,
			stream: spec.Stream,
			wakeCh: make(chan struct{}, 1),
		}
	}
	m.updateSessions(func() { m.registerSessionLocked(sess, false) })
	go sess.readPTYLoop()
	return sess
}
