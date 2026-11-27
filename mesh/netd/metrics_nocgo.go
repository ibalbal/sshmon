//go:build (!darwin || !cgo) && !ios

package netd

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
