package netd

import (
	"sshmon/mesh/conn"
	"sshmon/mesh/ptyhost"
)

func (d *Daemon) connLocalPTYCaller() (ptyhost.Caller, error) {
	if !d.agentHookAllowed() {
		return ptyhost.Caller{}, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: "local PTY hosting is disabled in sandbox mode"}
	}
	caller := d.localPTYCallerIdentity()
	caller.Local = true
	return caller, nil
}
