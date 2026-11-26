//go:build !windows

package netd

import "time"

type windowsMetricsState struct{}

func initWindowsMetricsCollector(_ *metricsCollector, _ time.Time) {}

func (c *metricsCollector) populateWindowsBasic(frame *SM2RawFrame) {
	c.populateFallbackBasic(frame)
}

func collectWindowsVolumeLines() []string {
	return nil
}

func (c *metricsCollector) collectWindowsProcessesFrame(seq int64, uptime float64) SM2RawFrame {
	return SM2RawFrame{
		Kind:     "processes",
		Sequence: seq,
		Uptime:   uptime,
		BootID:   c.bootID,
		State:    "unavailable",
		Message:  "无法读取进程列表",
	}
}
