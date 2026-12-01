//go:build linux

package netd

import (
	"os"
	"strings"

	"sshmon/mesh/proto"
)

func readHardwareMachineID() string {
	candidates := []string{
		"/etc/machine-id",
		"/var/lib/dbus/machine-id",
		"/sys/class/dmi/id/product_uuid",
	}
	for _, path := range candidates {
		raw, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		if s := strings.TrimSpace(string(raw)); s != "" && proto.HashMachineID("linux", s) != "" {
			return s
		}
	}
	return ""
}
