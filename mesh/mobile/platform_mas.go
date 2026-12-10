//go:build darwin && !ios

package mobile

import (
	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/ptyhost"
)

func platformHooks() connsvc.Hooks {
	return connsvc.Hooks{
		Caps:    conn.PlatformCaps{BypassTUN: true},
		PTYHost: ptyhost.NewHost(),
	}
}
