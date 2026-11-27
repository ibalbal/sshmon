//go:build ios

package netd

// Mobile client nodes (GOOS=ios) embed sshmon-netd strictly as an outbound Mesh/SSH client
// (AllowHostMetrics is always false) and the iphoneos SDK omits macOS-only <net/route.h>,
// <net/if_var.h>, and public IOKit headers. Provide safe zero-allocation stubs here so
// package netd and mobile/cbridge compile cleanly under both CGO_ENABLED=1 and CGO_ENABLED=0.

func readDarwinMachCPUTicks() ([]string, []uint64, bool) {
	return nil, nil, false
}

func readDarwinLoadAvg() (string, bool) {
	return "", false
}

func readDarwinMemoryAndPressure(_ uint64) ([]string, int, bool) {
	return nil, 0, false
}

func readDarwinNetworkLines() ([]string, bool) {
	return nil, false
}

func readDarwinDiskstatsLines() ([]string, bool) {
	return nil, false
}

func readDarwinTemperatures() ([]SM2RawTemperature, bool) {
	return nil, false
}

func readDarwinGPUStats() (float64, uint64, bool) {
	return 0, 0, false
}
