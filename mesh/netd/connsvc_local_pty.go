package netd

import (
	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func (d *Daemon) connLocalPTYCaller() (ptyhost.Caller, error) {
	if !d.agentHookAllowed() {
		return ptyhost.Caller{}, conn.APIError{
			Code: conn.ErrCodePolicyDenied, Message: "local PTY hosting is disabled in sandbox mode", Reason: proto.DenyNotPermitted,
		}
	}
	return d.localPTYCallerIdentity(), nil
}

// The PTY host removes a session before terminating its process handle, both
// for explicit removal and for detach/exit expiry. Observe this existing
// teardown path so the daemon need not sample the host on a timer.
type statusObservedPTY struct {
	ptyhost.Handle
	statusChanged func()
}

func (p statusObservedPTY) Terminate() {
	p.statusChanged()
	p.Handle.Terminate()
}

func (d *Daemon) startStatusObservedPTY(cols, rows uint16, spec ptyhost.LaunchSpec) (ptyhost.Handle, error) {
	handle, err := ptyhost.StartWithSpec(cols, rows, spec)
	if err != nil {
		return nil, err
	}
	return statusObservedPTY{Handle: handle, statusChanged: d.noteActivePTYCount}, nil
}

// noteActivePTYCount runs after insertion or removal and reports only changes
// to the status field, including failures that discard an unregistered handle.
func (d *Daemon) noteActivePTYCount() {
	d.ptyStatusMu.Lock()
	count := d.activePTYCount()
	changed := count != d.lastActivePTYCount
	d.lastActivePTYCount = count
	d.ptyStatusMu.Unlock()
	if changed {
		d.publishDaemonStatusChange()
	}
}
