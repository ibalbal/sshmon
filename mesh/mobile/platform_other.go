//go:build !darwin || ios

package mobile

import "sshmon/mesh/connsvc"

func platformHooks() connsvc.Hooks { return connsvc.Hooks{} }
