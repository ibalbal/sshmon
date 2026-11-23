//go:build !darwin || !cgo

package netd

func readDarwinMachCPUTicks() ([]string, []uint64, bool) {
	return nil, nil, false
}
