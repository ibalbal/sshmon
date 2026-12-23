package netd

import "sshmon/mesh/proto"

type controlStatusResponse struct {
	proto.DaemonStatus
	ActivePTYCount int `json:"activePTYCount"`
	// PendingRestart is present only while a replaced executable waits for
	// the PTY sessions to end (P2-11 patch F.2).
	PendingRestart *proto.PendingRestart `json:"pendingRestart,omitempty"`
}

func (d *Daemon) activePTYCount() int {
	if d == nil || d.ptyManager == nil {
		return 0
	}
	return d.ptyManager.ActiveCount()
}

func (d *Daemon) withActivePTYCount(st proto.DaemonStatus) controlStatusResponse {
	return controlStatusResponse{
		DaemonStatus:   st,
		ActivePTYCount: d.activePTYCount(),
		PendingRestart: d.pendingRestart(),
	}
}

func (d *Daemon) buildControlStatus() controlStatusResponse {
	return d.withActivePTYCount(d.BuildStatus())
}
