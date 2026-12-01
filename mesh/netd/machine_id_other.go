//go:build (!darwin && !linux && !windows) || ios || (darwin && !cgo)

package netd

func readHardwareMachineID() string {
	return ""
}
