package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn/bypass"

	"sshmon/mesh/proto"
)

// DirectProcess matches Sources/SSHMonCore/LinuxMetrics.swift (LinuxDirectProcess).
type DirectProcess struct {
	PID          int     `json:"pid"`
	Name         string  `json:"name"`
	State        string  `json:"state"`
	CPUPercent   float64 `json:"cpuPercent"`
	RSSKilobytes uint64  `json:"rssKilobytes"`
}

// SM2RawTemperature matches Sources/SSHMonCore/LinuxMetrics.swift (LinuxRawTemperature).
type SM2RawTemperature struct {
	ID     string `json:"id"`
	Device string `json:"device"`
	Label  string `json:"label"`
	Value  string `json:"value"`
}

// SM2RawFrame matches Sources/SSHMonCore/LinuxMetrics.swift (LinuxRawFrame) 1-for-1.
type SM2RawFrame struct {
	Kind            string              `json:"kind"`
	Sequence        int64               `json:"sequence"`
	Uptime          float64             `json:"uptime"`
	BootID          string              `json:"bootID"`
	Hostname        string              `json:"hostname,omitempty"`
	OperatingSystem string              `json:"operatingSystem,omitempty"`
	Kernel          string              `json:"kernel,omitempty"`
	CoreCount       int                 `json:"coreCount,omitempty"`
	ClockTicks      int                 `json:"clockTicks,omitempty"`
	PageSize        int                 `json:"pageSize,omitempty"`
	CPU             []string            `json:"cpu,omitempty"`
	CPUPercent      *float64            `json:"cpuPercent,omitempty"`
	GPUPercent      *float64            `json:"gpuPercent,omitempty"`
	GPUMemoryBytes  *uint64             `json:"gpuMemoryBytes,omitempty"`
	MemoryPressure  *int                `json:"memoryPressure,omitempty"`
	Load            string              `json:"load,omitempty"`
	Memory          []string            `json:"memory,omitempty"`
	Network         []string            `json:"network,omitempty"`
	Diskstats       []string            `json:"diskstats,omitempty"`
	PartitionNames  []string            `json:"partitionNames,omitempty"`
	InterfaceLines  []string            `json:"interfaceLines,omitempty"`
	Temperatures    []SM2RawTemperature `json:"temperatures,omitempty"`
	VolumeLines     []string            `json:"volumeLines,omitempty"`
	DirectProcesses []DirectProcess     `json:"directProcesses,omitempty"`
	ContainerList   []string            `json:"containerList,omitempty"`
	ContainerStats  []string            `json:"containerStats,omitempty"`
	State           string              `json:"state,omitempty"`
	Message         string              `json:"message,omitempty"`
}

type metricsCollector struct {
	bootID                string
	bootEpoch             int64
	baseUptime            float64
	startTime             time.Time
	hostname              string
	operatingSystem       string
	kernel                string
	coreCount             int
	clockTicks            int
	pageSize              int
	prevLinuxCPU          []uint64
	prevDarwinCPU         []uint64
	winState              *windowsMetricsState
	hasCachedContainerEnv bool
	cachedContainerEnv    []string
	containerBackoffUntil time.Time
	nowFunc               func() time.Time
	slowCollectHook       func(seq int64, uptime float64) []SM2RawFrame
}

func newMetricsCollector() *metricsCollector {
	now := time.Now()
	host, _ := os.Hostname()
	if host == "" {
		host = "localhost"
	}
	cores := runtime.NumCPU()
	if cores < 1 {
		cores = 1
	}
	page := os.Getpagesize()
	if page <= 0 {
		page = 4096
	}

	kernel := ""
	if runtime.GOOS != "windows" && runtime.GOOS != "ios" {
		kernel = sanitizeSingleLine(runCmdQuick("uname", "-r"))
	}
	c := &metricsCollector{
		startTime:  now,
		bootEpoch:  now.Unix(),
		hostname:   sanitizeSingleLine(host),
		kernel:     kernel,
		coreCount:  cores,
		clockTicks: 100,
		pageSize:   page,
	}

	switch runtime.GOOS {
	case "windows":
		initWindowsMetricsCollector(c, now)
	case "darwin":
		ver := sanitizeSingleLine(runCmdQuick("sw_vers", "-productVersion"))
		if ver != "" {
			c.operatingSystem = "macOS " + ver
		} else {
			c.operatingSystem = "macOS"
		}
		if bootSec, bootUsec := parseDarwinBootTime(runCmdQuick("sysctl", "-n", "kern.boottime")); bootSec > 0 {
			c.bootEpoch = bootSec
			bootAt := time.Unix(bootSec, bootUsec*1000)
			if d := now.Sub(bootAt).Seconds(); d > 0 {
				c.baseUptime = d
			}
		}
		c.bootID = strconv.FormatInt(c.bootEpoch, 10)
	case "linux":
		c.operatingSystem = readLinuxOSRelease()
		if raw, err := os.ReadFile("/proc/uptime"); err == nil {
			fields := strings.Fields(string(raw))
			if len(fields) > 0 {
				if v, err := strconv.ParseFloat(fields[0], 64); err == nil && v >= 0 {
					c.baseUptime = v
				}
			}
		}
		if bid, err := os.ReadFile("/proc/sys/kernel/random/boot_id"); err == nil {
			s := sanitizeSingleLine(string(bid))
			if s != "" {
				c.bootID = s
			}
		}
		if c.bootID == "" {
			if btime := readLinuxBtime(); btime != "" {
				c.bootID = btime
				if sec, err := strconv.ParseInt(btime, 10, 64); err == nil && sec > 0 && c.baseUptime <= 0 {
					if d := now.Sub(time.Unix(sec, 0)).Seconds(); d > 0 {
						c.baseUptime = d
					}
				}
			} else {
				c.bootID = strconv.FormatInt(c.bootEpoch, 10)
			}
		}
	default:
		c.operatingSystem = runtime.GOOS
		c.bootID = strconv.FormatInt(c.bootEpoch, 10)
	}

	if len(c.bootID) > 128 {
		c.bootID = c.bootID[:128]
	}
	if c.bootID == "" {
		c.bootID = "boot-0"
	}
	return c
}

type syncFrameWriter struct {
	mu     sync.Mutex
	w      io.Writer
	cancel context.CancelFunc
	err    error
}

func (sw *syncFrameWriter) writeFrame(frame SM2RawFrame) error {
	sw.mu.Lock()
	defer sw.mu.Unlock()
	if sw.err != nil {
		return sw.err
	}
	if err := writeSM2Frame(sw.w, frame); err != nil {
		sw.err = err
		if sw.cancel != nil {
			sw.cancel()
		}
		return err
	}
	return nil
}

func (sw *syncFrameWriter) firstErr() error {
	sw.mu.Lock()
	defer sw.mu.Unlock()
	return sw.err
}

const (
	containerUnreachableBackoff = 30 * time.Second
	defaultContainerStatsWait   = 4500 * time.Millisecond
)

// StreamMetrics writes live SM2\t{json}\n frames to w at the configured interval (default 1s) until ctx is canceled or write fails.
// Basic 1s frames and slow 5s/30s frames run in independent goroutines with a synchronized writer so slow collection never stalls basic frames.
func StreamMetrics(ctx context.Context, w io.Writer, interval time.Duration) error {
	return StreamMetricsMode(ctx, w, interval, "all")
}

// StreamMetricsMode streams SM2 frames in "all" (concurrent basic + slow), "basic" (1s basic + 30s volumes), or "slow" (5s slow + 30s volumes/temperatures) mode.
func StreamMetricsMode(ctx context.Context, w io.Writer, interval time.Duration, mode string) error {
	return streamMetricsWithCollector(ctx, w, interval, mode, newMetricsCollector())
}

func streamMetricsWithCollector(ctx context.Context, w io.Writer, interval time.Duration, mode string, collector *metricsCollector) error {
	if interval <= 0 {
		interval = time.Second
	}
	switch mode {
	case "", "all", "basic", "slow":
	default:
		return fmt.Errorf("invalid metrics stream mode %q", mode)
	}

	streamCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	sw := &syncFrameWriter{w: w, cancel: cancel}
	runBasic := mode == "" || mode == "all" || mode == "basic"
	runSlow := mode == "" || mode == "all" || mode == "slow"
	basicIncludesVolumes := mode == "basic"

	var wg sync.WaitGroup

	if runBasic {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var seq int64
			emitBasic := func() bool {
				basic := collector.collectBasicFrame(seq)
				if sw.writeFrame(basic) != nil {
					return false
				}
				if basicIncludesVolumes && seq%30 == 0 {
					vol := collector.collectVolumesFrame(seq, basic.Uptime)
					if sw.writeFrame(vol) != nil {
						return false
					}
				}
				seq++
				return true
			}
			if !emitBasic() {
				return
			}
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-streamCtx.Done():
					return
				case <-ticker.C:
					if !emitBasic() {
						return
					}
				}
			}
		}()
	}

	if runSlow {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var slowTick int64
			emitSlow := func() bool {
				seq := slowTick * 5
				up := collector.currentUptime()
				if collector.slowCollectHook != nil {
					for _, frame := range collector.slowCollectHook(seq, up) {
						if streamCtx.Err() != nil || sw.writeFrame(frame) != nil {
							return false
						}
					}
					slowTick++
					return true
				}
				if slowTick%6 == 0 {
					vol := collector.collectVolumesFrame(seq, up)
					if streamCtx.Err() != nil || sw.writeFrame(vol) != nil {
						return false
					}
					if runtime.GOOS == "darwin" {
						var tempFrame SM2RawFrame
						if temps, ok := readDarwinTemperatures(); ok && len(temps) > 0 {
							tempFrame = SM2RawFrame{
								Kind:         "temperatures",
								Sequence:     seq,
								Uptime:       collector.currentUptime(),
								BootID:       collector.bootID,
								State:        "available",
								Temperatures: temps,
							}
						} else {
							tempFrame = SM2RawFrame{
								Kind:     "temperatures",
								Sequence: seq,
								Uptime:   collector.currentUptime(),
								BootID:   collector.bootID,
								State:    "unavailable",
								Message:  "macOS 未开放免权限温度传感器",
							}
						}
						if streamCtx.Err() != nil || sw.writeFrame(tempFrame) != nil {
							return false
						}
					} else if runtime.GOOS == "windows" {
						tempFrame := SM2RawFrame{
							Kind:     "temperatures",
							Sequence: seq,
							Uptime:   collector.currentUptime(),
							BootID:   collector.bootID,
							State:    "unavailable",
							Message:  "Windows 未开放免权限温度传感器",
						}
						if streamCtx.Err() != nil || sw.writeFrame(tempFrame) != nil {
							return false
						}
					}
				}
				if runtime.GOOS == "darwin" || runtime.GOOS == "linux" || runtime.GOOS == "windows" {
					procFrame := collector.collectProcessesFrame(seq, collector.currentUptime())
					if streamCtx.Err() != nil || sw.writeFrame(procFrame) != nil {
						return false
					}
					contFrame := collector.collectContainersFrame(seq, collector.currentUptime())
					if streamCtx.Err() != nil || sw.writeFrame(contFrame) != nil {
						return false
					}
				}
				slowTick++
				return true
			}
			if !emitSlow() {
				return
			}
			slowInterval := 5 * interval
			ticker := time.NewTicker(slowInterval)
			defer ticker.Stop()
			for {
				select {
				case <-streamCtx.Done():
					return
				case <-ticker.C:
					if !emitSlow() {
						return
					}
				}
			}
		}()
	}

	wg.Wait()
	if err := sw.firstErr(); err != nil && ctx.Err() == nil {
		return err
	}
	return nil
}

func writeSM2Frame(w io.Writer, frame SM2RawFrame) error {
	raw, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	if frame.Kind == "containers" && frame.State == "available" && frame.ContainerList != nil && len(frame.ContainerList) == 0 && len(raw) > 1 {
		var patched bytes.Buffer
		patched.Grow(len(raw) + 20)
		patched.Write(raw[:len(raw)-1])
		patched.WriteString(`,"containerList":[]}`)
		raw = patched.Bytes()
	}
	var buf bytes.Buffer
	buf.Grow(4 + len(raw) + 1)
	buf.WriteString("SM2\t")
	buf.Write(raw)
	buf.WriteByte('\n')
	_, err = w.Write(buf.Bytes())
	return err
}

func (c *metricsCollector) currentUptime() float64 {
	if c.startTime.IsZero() {
		if c.baseUptime > 0 {
			return c.baseUptime
		}
		return 0
	}
	elapsed := time.Since(c.startTime).Seconds()
	if elapsed < 0 {
		elapsed = 0
	}
	up := c.baseUptime + elapsed
	if up < 0 {
		return 0
	}
	return up
}

func (c *metricsCollector) collectBasicFrame(seq int64) SM2RawFrame {
	up := c.currentUptime()
	frame := SM2RawFrame{
		Kind:            "basic",
		Sequence:        seq,
		Uptime:          up,
		BootID:          c.bootID,
		Hostname:        c.hostname,
		OperatingSystem: c.operatingSystem,
		Kernel:          c.kernel,
		CoreCount:       c.coreCount,
		ClockTicks:      c.clockTicks,
		PageSize:        c.pageSize,
	}

	switch runtime.GOOS {
	case "linux":
		c.populateLinuxBasic(&frame)
	case "darwin":
		c.populateDarwinBasic(&frame)
	case "windows":
		c.populateWindowsBasic(&frame)
	default:
		c.populateFallbackBasic(&frame)
	}
	return frame
}

func (c *metricsCollector) populateLinuxBasic(frame *SM2RawFrame) {
	if raw, err := os.ReadFile("/proc/stat"); err == nil {
		var cpuLines []string
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "cpu") {
				fields := strings.Fields(line)
				if len(fields) >= 5 && (fields[0] == "cpu" || isCPUIndex(fields[0])) {
					cpuLines = append(cpuLines, line)
					if fields[0] == "cpu" {
						pct := c.computeLinuxCPUPercent(fields[1:])
						frame.CPUPercent = &pct
					}
				}
			}
		}
		frame.CPU = cpuLines
	}
	if frame.CPUPercent == nil {
		zero := 0.0
		frame.CPUPercent = &zero
	}
	if raw, err := os.ReadFile("/proc/loadavg"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) >= 3 {
			frame.Load = strings.Join(fields[:3], " ")
		}
	}
	if raw, err := os.ReadFile("/proc/meminfo"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.TrimSpace(line) != "" {
				frame.Memory = append(frame.Memory, line)
			}
		}
	}
	if len(frame.Memory) == 0 {
		frame.Memory = fallbackMemoryLines()
	}
	if raw, err := os.ReadFile("/proc/net/dev"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.Contains(line, ":") {
				frame.Network = append(frame.Network, strings.TrimSpace(line))
			}
		}
	}
	if raw, err := os.ReadFile("/proc/diskstats"); err == nil {
		var partNames []string
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			frame.Diskstats = append(frame.Diskstats, line)
			fields := strings.Fields(line)
			if len(fields) >= 3 {
				dev := fields[2]
				if _, err := os.Stat("/sys/class/block/" + dev + "/partition"); err == nil {
					partNames = append(partNames, dev)
				}
			}
		}
		frame.PartitionNames = partNames
	}
}

func (c *metricsCollector) computeLinuxCPUPercent(fields []string) float64 {
	var vals []uint64
	for i := 0; i < len(fields) && i < 8; i++ {
		v, err := strconv.ParseUint(fields[i], 10, 64)
		if err != nil {
			return 0
		}
		vals = append(vals, v)
	}
	if len(vals) < 4 {
		return 0
	}
	prev := c.prevLinuxCPU
	c.prevLinuxCPU = vals
	if len(prev) == len(vals) {
		var total, idle float64
		for i := range vals {
			if vals[i] >= prev[i] {
				d := float64(vals[i] - prev[i])
				total += d
				if i == 3 || i == 4 {
					idle += d
				}
			}
		}
		if total > 0 {
			pct := (total - idle) / total * 100.0
			return clampPercent(pct)
		}
	}
	var total, idle float64
	for i, v := range vals {
		total += float64(v)
		if i == 3 || i == 4 {
			idle += float64(v)
		}
	}
	if total > 0 {
		return clampPercent((total - idle) / total * 100.0)
	}
	return 0
}

func (c *metricsCollector) populateDarwinBasic(frame *SM2RawFrame) {
	if cpuLines, totals, ok := readDarwinMachCPUTicks(); ok {
		frame.CPU = cpuLines
		if len(c.prevDarwinCPU) == 4 {
			if pct, valid := computeDarwinCPUPercentDelta(c.prevDarwinCPU, totals); valid {
				frame.CPUPercent = &pct
				c.prevDarwinCPU = totals
			} else {
				if !darwinCountersUnchanged(c.prevDarwinCPU, totals) {
					c.prevDarwinCPU = totals
				}
				pct := sampleDarwinCPUPercent(c.coreCount)
				frame.CPUPercent = &pct
			}
		} else {
			c.prevDarwinCPU = totals
			pct := sampleDarwinCPUPercent(c.coreCount)
			frame.CPUPercent = &pct
		}
	} else {
		// Fallback when CGO_ENABLED=0: fast unprivileged `ps -A -o %cpu` normalized by logical core count
		pct := sampleDarwinCPUPercent(c.coreCount)
		frame.CPUPercent = &pct
	}

	if load, ok := readDarwinLoadAvg(); ok {
		frame.Load = load
	} else {
		// Fallback when CGO_ENABLED=0: `sysctl -n vm.loadavg` (e.g. "{ 1.52 1.40 1.28 }")
		loadRaw := strings.NewReplacer("{", "", "}", "").Replace(runCmdQuick("sysctl", "-n", "vm.loadavg"))
		loadFields := strings.Fields(loadRaw)
		if len(loadFields) >= 3 {
			frame.Load = strings.Join(loadFields[:3], " ")
		} else {
			frame.Load = "0.00 0.00 0.00"
		}
	}

	if memLines, pressure, ok := readDarwinMemoryAndPressure(uint64(c.pageSize)); ok {
		frame.Memory = memLines
		if pressure > 0 {
			frame.MemoryPressure = &pressure
		}
	} else {
		// Fallback when CGO_ENABLED=0: `sysctl`, `vm_stat`, `vm.swapusage`
		frame.Memory = collectDarwinMemoryLines(uint64(c.pageSize))
		if pressStr := strings.TrimSpace(runCmdQuick("sysctl", "-n", "kern.memorystatus_vm_pressure_level")); pressStr != "" {
			if p, err := strconv.Atoi(pressStr); err == nil && p > 0 {
				frame.MemoryPressure = &p
			}
		}
	}
	if len(frame.Memory) == 0 {
		frame.Memory = fallbackMemoryLines()
	}

	if netLines, ok := readDarwinNetworkLines(); ok {
		frame.Network = netLines
	} else {
		// Fallback when CGO_ENABLED=0: `netstat -ibn`
		frame.Network = collectDarwinNetworkLines()
	}

	if diskLines, ok := readDarwinDiskstatsLines(); ok {
		frame.Diskstats = diskLines
	} else {
		// Fallback when CGO_ENABLED=0: `ioreg -c IOBlockStorageDriver -r -l -w0`
		frame.Diskstats = collectDarwinDiskstatsLines()
	}

	if gpuPct, gpuMem, ok := readDarwinGPUStats(); ok {
		pct := clampPercent(gpuPct)
		frame.GPUPercent = &pct
		if gpuMem > 0 {
			frame.GPUMemoryBytes = &gpuMem
		}
	}
}

func (c *metricsCollector) populateFallbackBasic(frame *SM2RawFrame) {
	zero := 0.0
	frame.CPUPercent = &zero
	frame.Load = "0.00 0.00 0.00"
	frame.Memory = fallbackMemoryLines()
}

func (c *metricsCollector) collectVolumesFrame(seq int64, uptime float64) SM2RawFrame {
	var volLines []string
	if runtime.GOOS == "windows" {
		volLines = collectWindowsVolumeLines()
	} else {
		var dfOut string
		if runtime.GOOS == "darwin" {
			dfOut = runCmdQuick("df", "-Pk", "/", "/System/Volumes/Data")
			if dfOut == "" {
				dfOut = runCmdQuick("df", "-Pk")
			}
		} else {
			dfOut = runCmdQuick("df", "-Pk", "-l")
			if dfOut == "" {
				dfOut = runCmdQuick("df", "-Pk")
			}
		}
		for _, line := range strings.Split(dfOut, "\n") {
			line = strings.TrimSpace(line)
			if line != "" {
				volLines = append(volLines, line)
			}
		}
	}

	return SM2RawFrame{
		Kind:           "volumes",
		Sequence:       seq,
		Uptime:         uptime,
		BootID:         c.bootID,
		VolumeLines:    volLines,
		InterfaceLines: collectGoInterfaceAddressLines(),
	}
}

func sanitizeInterfaceToken(name string) string {
	name = sanitizeSingleLine(name)
	if strings.ContainsAny(name, " \t") {
		name = strings.Join(strings.Fields(name), "_")
	}
	return name
}

func collectGoInterfaceAddressLines() []string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var lines []string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		ifaceName := sanitizeInterfaceToken(iface.Name)
		if ifaceName == "" {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipNet, ok := a.(*net.IPNet)
			if !ok || ipNet.IP == nil {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			ones, _ := ipNet.Mask.Size()
			fam := "inet"
			if addr.Is6() {
				fam = "inet6"
			}
			lines = append(lines, fmt.Sprintf("%d: %s %s %s/%d", iface.Index, ifaceName, fam, addr.String(), ones))
		}
	}
	return lines
}

func sampleDarwinCPUPercent(cores int) float64 {
	out := runCmdQuick("ps", "-A", "-o", "%cpu")
	if out == "" {
		return 0
	}
	var sum float64
	for i, line := range strings.Split(out, "\n") {
		if i == 0 && strings.Contains(strings.ToLower(line), "cpu") {
			continue
		}
		v, err := strconv.ParseFloat(strings.TrimSpace(line), 64)
		if err == nil && v > 0 {
			sum += v
		}
	}
	if cores < 1 {
		cores = 1
	}
	return clampPercent(sum / float64(cores))
}

func computeDarwinCPUPercentDelta(prev, cur []uint64) (float64, bool) {
	if len(prev) != 4 || len(cur) != 4 {
		return 0, false
	}
	var dTotal, dIdle uint64
	for i := 0; i < 4; i++ {
		if cur[i] < prev[i] {
			return 0, false
		}
		d := cur[i] - prev[i]
		dTotal += d
		if i == 3 {
			dIdle = d
		}
	}
	if dTotal == 0 {
		return 0, false
	}
	pct := float64(dTotal-dIdle) / float64(dTotal) * 100.0
	return clampPercent(pct), true
}

func darwinCountersUnchanged(prev, cur []uint64) bool {
	if len(prev) != len(cur) {
		return false
	}
	for i := range prev {
		if prev[i] != cur[i] {
			return false
		}
	}
	return true
}

func collectDarwinMemoryLines(defaultPage uint64) []string {
	totalStr := strings.TrimSpace(runCmdQuick("sysctl", "-n", "hw.memsize"))
	totalBytes, err := strconv.ParseUint(totalStr, 10, 64)
	if err != nil || totalBytes == 0 {
		return fallbackMemoryLines()
	}

	pageBytes := defaultPage
	if psStr := strings.TrimSpace(runCmdQuick("sysctl", "-n", "hw.pagesize")); psStr != "" {
		if ps, err := strconv.ParseUint(psStr, 10, 64); err == nil && ps > 0 {
			pageBytes = ps
		}
	}

	var freePages, inactivePages, specPages, cachedPages uint64
	vmOut := runCmdQuick("vm_stat")
	for _, line := range strings.Split(vmOut, "\n") {
		parts := strings.SplitN(line, ":", 2)
		if len(parts) != 2 {
			continue
		}
		key := strings.TrimSpace(parts[0])
		valStr := strings.TrimRight(strings.TrimSpace(parts[1]), ".")
		v, err := strconv.ParseUint(valStr, 10, 64)
		if err != nil {
			continue
		}
		switch key {
		case "Pages free":
			freePages = v
		case "Pages inactive":
			inactivePages = v
		case "Pages speculative":
			specPages = v
		case "File-backed pages":
			cachedPages = v
		}
	}

	availBytes := (freePages + inactivePages + specPages) * pageBytes
	if availBytes > totalBytes {
		availBytes = totalBytes
	}
	cachedBytes := cachedPages * pageBytes

	swapTotalKB, swapFreeKB := parseDarwinSwapKB(runCmdQuick("sysctl", "-n", "vm.swapusage"))
	return []string{
		fmt.Sprintf("MemTotal: %d kB", totalBytes/1024),
		fmt.Sprintf("MemAvailable: %d kB", availBytes/1024),
		fmt.Sprintf("Cached: %d kB", cachedBytes/1024),
		fmt.Sprintf("SwapTotal: %d kB", swapTotalKB),
		fmt.Sprintf("SwapFree: %d kB", swapFreeKB),
	}
}

func parseDarwinSwapKB(raw string) (totalKB uint64, freeKB uint64) {
	// Example: "total = 2048.00M  used = 1024.00M  free = 1024.00M  (encrypted)"
	tokens := strings.Fields(raw)
	for i := 0; i+2 < len(tokens); i++ {
		if tokens[i+1] == "=" {
			switch tokens[i] {
			case "total":
				totalKB = parseUnitToKB(tokens[i+2])
			case "free":
				freeKB = parseUnitToKB(tokens[i+2])
			}
		}
	}
	return totalKB, freeKB
}

func parseUnitToKB(tok string) uint64 {
	tok = strings.TrimSpace(tok)
	if len(tok) == 0 {
		return 0
	}
	unit := tok[len(tok)-1]
	numPart := tok
	mult := 1.0
	switch unit {
	case 'G', 'g':
		mult = 1048576.0
		numPart = tok[:len(tok)-1]
	case 'M', 'm':
		mult = 1024.0
		numPart = tok[:len(tok)-1]
	case 'K', 'k':
		mult = 1.0
		numPart = tok[:len(tok)-1]
	case 'B', 'b':
		mult = 1.0 / 1024.0
		numPart = tok[:len(tok)-1]
	}
	v, err := strconv.ParseFloat(numPart, 64)
	if err != nil || v <= 0 {
		return 0
	}
	return uint64(v * mult)
}

func collectDarwinNetworkLines() []string {
	out := runCmdQuick("netstat", "-ibn")
	if out == "" {
		return nil
	}
	lines := strings.Split(out, "\n")
	if len(lines) < 2 {
		return nil
	}
	hdr := strings.Fields(lines[0])
	if len(hdr) < 7 {
		return nil
	}

	// Compute right-hand offsets because rows without a MAC address omit the Address column.
	offsetFromEnd := func(colName string) int {
		for idx, h := range hdr {
			if h == colName {
				return len(hdr) - idx
			}
		}
		return -1
	}
	rBytesOff := offsetFromEnd("Ibytes")
	tBytesOff := offsetFromEnd("Obytes")
	rPktsOff := offsetFromEnd("Ipkts")
	tPktsOff := offsetFromEnd("Opkts")
	rErrsOff := offsetFromEnd("Ierrs")
	tErrsOff := offsetFromEnd("Oerrs")
	if rBytesOff <= 0 || tBytesOff <= 0 {
		return nil
	}

	getUint := func(fields []string, off int) uint64 {
		if off <= 0 || len(fields) < off {
			return 0
		}
		v, err := strconv.ParseUint(fields[len(fields)-off], 10, 64)
		if err != nil {
			return 0
		}
		return v
	}

	seen := make(map[string]bool)
	var result []string
	for _, line := range lines[1:] {
		fields := strings.Fields(line)
		if len(fields) < 9 || !strings.HasPrefix(fields[2], "<Link#") {
			continue
		}
		name := strings.TrimSuffix(fields[0], "*")
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		rxB := getUint(fields, rBytesOff)
		rxP := getUint(fields, rPktsOff)
		rxE := getUint(fields, rErrsOff)
		txB := getUint(fields, tBytesOff)
		txP := getUint(fields, tPktsOff)
		txE := getUint(fields, tErrsOff)

		// Format exact 16-counter /proc/net/dev line expected by LinuxMetricsProcessor
		result = append(result, fmt.Sprintf("%s: %d %d %d 0 0 0 0 0 %d %d %d 0 0 0 0 0",
			name, rxB, rxP, rxE, txB, txP, txE))
	}
	return result
}

func fallbackMemoryLines() []string {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	totalKB := ms.Sys / 1024
	if totalKB < 1048576 {
		totalKB = 1048576
	}
	availKB := totalKB / 2
	return []string{
		fmt.Sprintf("MemTotal: %d kB", totalKB),
		fmt.Sprintf("MemAvailable: %d kB", availKB),
		"Cached: 0 kB",
		"SwapTotal: 0 kB",
		"SwapFree: 0 kB",
	}
}

func parseDarwinBootEpoch(raw string) int64 {
	sec, _ := parseDarwinBootTime(raw)
	return sec
}

func parseDarwinBootTime(raw string) (sec int64, usec int64) {
	// Example: "{ sec = 1731900123, usec = 456789 } Mon Nov 18 ..."
	tokens := strings.Fields(strings.ReplaceAll(raw, ",", " "))
	for i := 0; i+2 < len(tokens); i++ {
		if tokens[i+1] == "=" {
			switch tokens[i] {
			case "sec":
				if v, err := strconv.ParseInt(tokens[i+2], 10, 64); err == nil && v > 0 {
					sec = v
				}
			case "usec":
				if v, err := strconv.ParseInt(tokens[i+2], 10, 64); err == nil && v >= 0 {
					usec = v
				}
			}
		}
	}
	return sec, usec
}

func collectDarwinDiskstatsLines() []string {
	out := runCmdQuick("ioreg", "-c", "IOBlockStorageDriver", "-r", "-l", "-w0")
	if out == "" {
		return nil
	}
	return parseDarwinIOBlockStorageDiskstats(out)
}

type darwinDriverStats struct {
	wholeBSDName    string
	fallbackBSDName string
	hasStats        bool
	bytesRead       uint64
	bytesWrite      uint64
	opsRead         uint64
	opsWrite        uint64
	timeReadNs      uint64
	timeWriteNs     uint64
}

func (d darwinDriverStats) resolvedBSDName() string {
	if d.wholeBSDName != "" {
		return d.wholeBSDName
	}
	return d.fallbackBSDName
}

func isDarwinBlockStorageDriverBoundary(line string) bool {
	if strings.HasPrefix(line, "+-o ") {
		return true
	}
	if idx := strings.Index(line, "<class "); idx >= 0 {
		rest := line[idx+len("<class "):]
		if end := strings.IndexAny(rest, ",>"); end >= 0 {
			rest = rest[:end]
		}
		className := strings.TrimSpace(rest)
		if className == "IOBlockStorageDriver" ||
			strings.HasSuffix(className, "BlockStorageDriver") ||
			strings.HasSuffix(className, "DiskImageDriver") {
			return true
		}
	}
	return false
}

func isWholeDiskBSDName(name string) bool {
	if !strings.HasPrefix(name, "disk") || len(name) <= 4 {
		return false
	}
	for i := 4; i < len(name); i++ {
		if name[i] < '0' || name[i] > '9' {
			return false
		}
	}
	return true
}

func parseDarwinIOBlockStorageDiskstats(raw string) []string {
	var drivers []darwinDriverStats
	var cur *darwinDriverStats
	inStats := false

	flush := func() {
		if cur != nil && cur.hasStats {
			drivers = append(drivers, *cur)
		}
		cur = nil
		inStats = false
	}

	for _, line := range strings.Split(raw, "\n") {
		if isDarwinBlockStorageDriverBoundary(line) {
			flush()
			cur = &darwinDriverStats{}
			continue
		}
		if cur == nil {
			continue
		}
		if strings.Contains(line, `"Statistics"`) {
			cur.hasStats = true
			if strings.Contains(line, "{") && !strings.Contains(line, "}") {
				inStats = true
			}
			parseDarwinIOKitStatsLine(line, cur)
			continue
		}
		if inStats {
			parseDarwinIOKitStatsLine(line, cur)
			if strings.Contains(line, "}") {
				inStats = false
			}
			continue
		}
		if cur.wholeBSDName == "" && strings.Contains(line, `"BSD Name"`) {
			if name := extractIOKitString(line, "BSD Name"); name != "" && !strings.ContainsAny(name, " \t/\"") {
				if isWholeDiskBSDName(name) {
					cur.wholeBSDName = name
				} else if cur.fallbackBSDName == "" {
					cur.fallbackBSDName = name
				}
			}
		}
	}
	flush()

	return formatDarwinDriverStats(drivers)
}

func formatDarwinDriverStats(drivers []darwinDriverStats) []string {
	if len(drivers) == 0 {
		return nil
	}

	hasActive := false
	for _, d := range drivers {
		if d.bytesRead > 0 || d.bytesWrite > 0 {
			hasActive = true
			break
		}
	}

	usedNames := make(map[string]bool)
	for _, d := range drivers {
		if hasActive && d.bytesRead == 0 && d.bytesWrite == 0 {
			continue
		}
		if name := d.resolvedBSDName(); name != "" {
			usedNames[name] = true
		}
	}

	nextFallback := 0
	idx := 0
	var out []string
	for _, d := range drivers {
		if hasActive && d.bytesRead == 0 && d.bytesWrite == 0 {
			continue
		}
		name := d.resolvedBSDName()
		if name == "" {
			for {
				cand := fmt.Sprintf("disk%d", nextFallback)
				nextFallback++
				if !usedNames[cand] {
					name = cand
					usedNames[cand] = true
					break
				}
			}
		}
		sectorsRead := d.bytesRead / 512
		sectorsWrite := d.bytesWrite / 512
		readMs := d.timeReadNs / 1_000_000
		writeMs := d.timeWriteNs / 1_000_000
		out = append(out, fmt.Sprintf("1 %d %s %d 0 %d %d %d 0 %d %d 0 0 0",
			idx, name, d.opsRead, sectorsRead, readMs, d.opsWrite, sectorsWrite, writeMs))
		idx++
	}
	return out
}

type darwinRawTempSensor struct {
	Product string
	Celsius float64
}

func formatDarwinMillidegrees(celsius float64) string {
	return fmt.Sprintf("%.0f", math.Round(celsius*1000.0))
}

func meanFloat64(vals []float64) float64 {
	if len(vals) == 0 {
		return 0
	}
	var sum float64
	for _, v := range vals {
		sum += v
	}
	return sum / float64(len(vals))
}

// curateDarwinTemperatures filters valid [10, 130] °C readings and groups Apple Silicon HID
// thermal channels into up to 8 clean, human-readable sensors encoded in millidegrees Celsius.
func curateDarwinTemperatures(raw []darwinRawTempSensor) []SM2RawTemperature {
	var valid []darwinRawTempSensor
	for _, s := range raw {
		if math.IsNaN(s.Celsius) || math.IsInf(s.Celsius, 0) || s.Celsius < 10.0 || s.Celsius > 130.0 {
			continue
		}
		valid = append(valid, s)
	}
	if len(valid) == 0 {
		return nil
	}

	var socVals, pCoreVals, eCoreVals, gpuVals, aneVals, nandVals, battVals []float64
	var uncategorized []darwinRawTempSensor

	for _, s := range valid {
		lower := strings.ToLower(s.Product)
		isBatt := strings.Contains(lower, "gas gauge") || strings.Contains(lower, "battery") || strings.Contains(lower, "bmu")
		isNAND := strings.Contains(lower, "nand") || strings.Contains(lower, "ssd")
		isPCore := strings.Contains(lower, "pacc") || strings.Contains(lower, "p-core") || strings.Contains(lower, "perf")
		isECore := strings.Contains(lower, "eacc") || strings.Contains(lower, "e-core") || strings.Contains(lower, "eff")
		isGPU := strings.Contains(lower, "gpu")
		isANE := strings.Contains(lower, "ane")
		isSoCDie := strings.Contains(lower, "tdie") || strings.Contains(lower, "soc") || strings.Contains(lower, "pmgr") || strings.Contains(lower, "cpu")

		matchedCluster := false
		if isPCore {
			pCoreVals = append(pCoreVals, s.Celsius)
			socVals = append(socVals, s.Celsius)
			matchedCluster = true
		}
		if isECore {
			eCoreVals = append(eCoreVals, s.Celsius)
			socVals = append(socVals, s.Celsius)
			matchedCluster = true
		}
		if isGPU {
			gpuVals = append(gpuVals, s.Celsius)
			socVals = append(socVals, s.Celsius)
			matchedCluster = true
		}
		if isANE {
			aneVals = append(aneVals, s.Celsius)
			matchedCluster = true
		}
		if isNAND {
			nandVals = append(nandVals, s.Celsius)
			matchedCluster = true
		}
		if isBatt {
			battVals = append(battVals, s.Celsius)
			matchedCluster = true
		}
		if isSoCDie {
			socVals = append(socVals, s.Celsius)
			matchedCluster = true
		}
		if !matchedCluster {
			uncategorized = append(uncategorized, s)
		}
	}

	if len(socVals) == 0 {
		for _, s := range uncategorized {
			socVals = append(socVals, s.Celsius)
		}
	}
	if len(socVals) == 0 {
		for _, s := range valid {
			socVals = append(socVals, s.Celsius)
		}
	}

	out := make([]SM2RawTemperature, 0, 8)
	if len(socVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "soc_avg",
			Device: "apple_silicon",
			Label:  "SoC 平均",
			Value:  formatDarwinMillidegrees(meanFloat64(socVals)),
		})
	}
	if len(pCoreVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "cpu_pcore",
			Device: "apple_silicon",
			Label:  "CPU 性能核",
			Value:  formatDarwinMillidegrees(meanFloat64(pCoreVals)),
		})
	}
	if len(eCoreVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "cpu_ecore",
			Device: "apple_silicon",
			Label:  "CPU 能效核",
			Value:  formatDarwinMillidegrees(meanFloat64(eCoreVals)),
		})
	}
	if len(gpuVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "gpu_core",
			Device: "darwin_gpu",
			Label:  "GPU 核心",
			Value:  formatDarwinMillidegrees(meanFloat64(gpuVals)),
		})
	}
	if len(aneVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "ane_core",
			Device: "darwin_ane",
			Label:  "神经网络引擎",
			Value:  formatDarwinMillidegrees(meanFloat64(aneVals)),
		})
	}
	if len(nandVals) > 0 {
		out = append(out, SM2RawTemperature{
			ID:     "nand_flash",
			Device: "darwin_nand",
			Label:  "NAND 闪存",
			Value:  formatDarwinMillidegrees(meanFloat64(nandVals)),
		})
	}
	if len(battVals) > 0 && len(out) < 8 {
		out = append(out, SM2RawTemperature{
			ID:     "battery",
			Device: "darwin_battery",
			Label:  "电池",
			Value:  formatDarwinMillidegrees(meanFloat64(battVals)),
		})
	}

	seenLabel := make(map[string]bool, len(out)+len(uncategorized))
	for _, t := range out {
		seenLabel[strings.ToLower(t.Label)] = true
	}
	for idx, s := range uncategorized {
		if len(out) >= 8 {
			break
		}
		lbl := sanitizeSingleLine(s.Product)
		if lbl == "" {
			lbl = fmt.Sprintf("Sensor %d", idx+1)
		}
		key := strings.ToLower(lbl)
		if seenLabel[key] {
			continue
		}
		seenLabel[key] = true
		out = append(out, SM2RawTemperature{
			ID:     fmt.Sprintf("hid_%d", idx+1),
			Device: "darwin_hid",
			Label:  lbl,
			Value:  formatDarwinMillidegrees(s.Celsius),
		})
	}

	if len(out) > 8 {
		out = out[:8]
	}
	return out
}

func parseDarwinIOKitStatsLine(line string, dst *darwinDriverStats) {
	if v, ok := extractIOKitUint(line, "Bytes (Read)"); ok {
		dst.bytesRead = v
	}
	if v, ok := extractIOKitUint(line, "Bytes (Write)"); ok {
		dst.bytesWrite = v
	}
	if v, ok := extractIOKitUint(line, "Operations (Read)"); ok {
		dst.opsRead = v
	}
	if v, ok := extractIOKitUint(line, "Operations (Write)"); ok {
		dst.opsWrite = v
	}
	if v, ok := extractIOKitUint(line, "Total Time (Read)"); ok {
		dst.timeReadNs = v
	}
	if v, ok := extractIOKitUint(line, "Total Time (Write)"); ok {
		dst.timeWriteNs = v
	}
}

func extractIOKitUint(line, key string) (uint64, bool) {
	target := `"` + key + `"`
	idx := strings.Index(line, target)
	if idx < 0 {
		return 0, false
	}
	rest := strings.TrimSpace(line[idx+len(target):])
	if !strings.HasPrefix(rest, "=") {
		return 0, false
	}
	rest = strings.TrimSpace(rest[1:])
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end++
	}
	if end == 0 {
		return 0, false
	}
	v, err := strconv.ParseUint(rest[:end], 10, 64)
	if err != nil {
		return 0, false
	}
	return v, true
}

func extractIOKitString(line, key string) string {
	target := `"` + key + `"`
	idx := strings.Index(line, target)
	if idx < 0 {
		return ""
	}
	rest := strings.TrimSpace(line[idx+len(target):])
	if !strings.HasPrefix(rest, "=") {
		return ""
	}
	rest = strings.TrimSpace(rest[1:])
	if !strings.HasPrefix(rest, `"`) {
		return ""
	}
	rest = rest[1:]
	end := strings.IndexByte(rest, '"')
	if end <= 0 {
		return ""
	}
	return sanitizeSingleLine(rest[:end])
}

func (c *metricsCollector) collectProcessesFrame(seq int64, uptime float64) SM2RawFrame {
	if runtime.GOOS == "windows" {
		return c.collectWindowsProcessesFrame(seq, uptime)
	}
	out, err := runCmdTimeout(2*time.Second, "ps", "-axo", "pid=,stat=,%cpu=,rss=,comm=")
	if err != nil {
		return SM2RawFrame{
			Kind:     "processes",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "unavailable",
			Message:  "无法读取进程列表",
		}
	}
	procs := parsePSDirectProcesses(out)
	return SM2RawFrame{
		Kind:            "processes",
		Sequence:        seq,
		Uptime:          uptime,
		BootID:          c.bootID,
		State:           "available",
		DirectProcesses: procs,
	}
}

func parsePSDirectProcesses(raw string) []DirectProcess {
	var procs []DirectProcess
	seenPID := make(map[int]bool)
	for _, line := range strings.Split(raw, "\n") {
		fields, comm, ok := splitFirstNFields(line, 4)
		if !ok {
			continue
		}
		pid, err := strconv.Atoi(fields[0])
		if err != nil || pid <= 0 || seenPID[pid] {
			continue
		}
		cpu, err := strconv.ParseFloat(fields[2], 64)
		if err != nil || math.IsNaN(cpu) || math.IsInf(cpu, 0) || cpu < 0 {
			cpu = 0
		}
		rss, err := strconv.ParseUint(fields[3], 10, 64)
		if err != nil {
			continue
		}
		name := cleanCommandBasename(comm)
		if name == "" {
			continue
		}
		seenPID[pid] = true
		procs = append(procs, DirectProcess{
			PID:          pid,
			Name:         sanitizeSingleLine(name),
			State:        sanitizeSingleLine(fields[1]),
			CPUPercent:   cpu,
			RSSKilobytes: rss,
		})
	}
	sort.Slice(procs, func(i, j int) bool {
		if procs[i].CPUPercent != procs[j].CPUPercent {
			return procs[i].CPUPercent > procs[j].CPUPercent
		}
		if procs[i].RSSKilobytes != procs[j].RSSKilobytes {
			return procs[i].RSSKilobytes > procs[j].RSSKilobytes
		}
		return procs[i].PID < procs[j].PID
	})
	if len(procs) > 64 {
		procs = procs[:64]
	}
	return procs
}

func splitFirstNFields(s string, n int) ([]string, string, bool) {
	fields := make([]string, 0, n)
	i := 0
	for len(fields) < n {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i++
		}
		if i >= len(s) {
			return nil, "", false
		}
		start := i
		for i < len(s) && s[i] != ' ' && s[i] != '\t' {
			i++
		}
		fields = append(fields, s[start:i])
	}
	rest := strings.TrimSpace(s[i:])
	if rest == "" {
		return nil, "", false
	}
	return fields, rest, true
}

func cleanCommandBasename(comm string) string {
	comm = strings.TrimSpace(comm)
	if comm == "" {
		return ""
	}
	if strings.HasPrefix(comm, "[") || strings.HasPrefix(comm, "kworker/") {
		return comm
	}
	trimmed := strings.TrimRight(comm, "/")
	if trimmed == "" {
		return comm
	}
	if slash := strings.LastIndexByte(trimmed, '/'); slash >= 0 {
		trimmed = trimmed[slash+1:]
	}
	return filepath.Base(trimmed)
}

func findContainerCLI() string {
	if p, err := exec.LookPath("docker"); err == nil && p != "" {
		return p
	}
	if p, err := exec.LookPath("podman"); err == nil && p != "" {
		return p
	}
	if runtime.GOOS == "windows" {
		var candidates []string
		for _, base := range []string{os.Getenv("ProgramFiles"), os.Getenv("ProgramFiles(x86)")} {
			base = strings.TrimSpace(base)
			if base == "" {
				continue
			}
			candidates = append(candidates,
				filepath.Join(base, "Docker", "Docker", "resources", "bin", "docker.exe"),
				filepath.Join(base, "RedHat", "Podman", "podman.exe"),
			)
		}
		if localApp := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); localApp != "" {
			candidates = append(candidates,
				filepath.Join(localApp, "Programs", "Docker", "Docker", "resources", "bin", "docker.exe"),
				filepath.Join(localApp, "Programs", "Rancher Desktop", "resources", "resources", "win32", "bin", "docker.exe"),
			)
		}
		for _, cand := range candidates {
			if st, err := os.Stat(cand); err == nil && !st.IsDir() {
				return cand
			}
		}
		return ""
	}
	home, _ := os.UserHomeDir()
	candidates := []string{
		"/usr/local/bin/docker",
		"/opt/homebrew/bin/docker",
	}
	if home != "" {
		candidates = append(candidates,
			filepath.Join(home, ".orbstack/bin/docker"),
			filepath.Join(home, ".docker/bin/docker"),
			filepath.Join(home, ".rd/bin/docker"),
		)
	}
	candidates = append(candidates,
		"/Applications/Docker.app/Contents/Resources/bin/docker",
		"/usr/local/bin/podman",
		"/opt/homebrew/bin/podman",
	)
	for _, cand := range candidates {
		if st, err := os.Stat(cand); err == nil && !st.IsDir() && st.Mode()&0111 != 0 {
			return cand
		}
	}
	return ""
}

func candidateDockerSockets(home string) []string {
	if runtime.GOOS == "windows" {
		return []string{
			"npipe:////./pipe/docker_engine",
			"npipe:////./pipe/dockerDesktopLinuxEngine",
		}
	}
	var socks []string
	if home != "" {
		socks = append(socks,
			filepath.Join(home, ".docker/run/docker.sock"),
			filepath.Join(home, ".orbstack/run/docker.sock"),
			filepath.Join(home, ".colima/default/docker.sock"),
			filepath.Join(home, ".config/colima/default/docker.sock"),
			filepath.Join(home, ".rd/docker.sock"),
		)
	}
	socks = append(socks, "/var/run/docker.sock")
	return socks
}

func statDockerSocketPath(sockPath string) bool {
	if strings.HasPrefix(sockPath, "npipe://") {
		pipePath := strings.ReplaceAll(strings.TrimPrefix(sockPath, "npipe://"), "/", `\`)
		_, err := os.Stat(pipePath)
		return err == nil
	}
	st, err := os.Stat(sockPath)
	return err == nil && !st.IsDir()
}

func formatDockerHostEnv(sockPath string) string {
	if strings.Contains(sockPath, "://") {
		return "DOCKER_HOST=" + sockPath
	}
	return "DOCKER_HOST=unix://" + sockPath
}

func (c *metricsCollector) currentTime() time.Time {
	if c != nil && c.nowFunc != nil {
		return c.nowFunc()
	}
	return time.Now()
}

func (c *metricsCollector) collectContainersFrame(seq int64, uptime float64) SM2RawFrame {
	home, _ := os.UserHomeDir()
	return c.collectContainersFrameStateful(
		seq,
		uptime,
		findContainerCLI(),
		os.Getenv("DOCKER_HOST"),
		candidateDockerSockets(home),
		statDockerSocketPath,
		runCmdTimeoutEnv,
	)
}

func (c *metricsCollector) collectContainersFrameStateful(
	seq int64,
	uptime float64,
	cli string,
	existingDockerHost string,
	candidateSockets []string,
	statSocket func(string) bool,
	runner func(timeout time.Duration, extraEnv []string, name string, args ...string) (string, error),
) SM2RawFrame {
	if cli == "" {
		return SM2RawFrame{
			Kind:     "containers",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "notInstalled",
			Message:  "未安装 Docker / OrbStack",
		}
	}
	now := c.currentTime()
	if !c.containerBackoffUntil.IsZero() && now.Before(c.containerBackoffUntil) {
		return SM2RawFrame{
			Kind:     "containers",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "unavailable",
			Message:  "容器引擎未运行",
		}
	}

	var psOut string
	var activeEnv []string
	var err error
	triedDefault := false

	if c.hasCachedContainerEnv {
		if len(c.cachedContainerEnv) == 0 {
			triedDefault = true
		}
		psOut, err = runner(2*time.Second, c.cachedContainerEnv, cli, "ps", "-a", "--no-trunc", "--format", "{{json .}}")
		if err == nil {
			activeEnv = append([]string(nil), c.cachedContainerEnv...)
		} else {
			c.hasCachedContainerEnv = false
			c.cachedContainerEnv = nil
		}
	}

	if !c.hasCachedContainerEnv {
		if !triedDefault {
			psOut, err = runner(2*time.Second, nil, cli, "ps", "-a", "--no-trunc", "--format", "{{json .}}")
		}
		if err == nil {
			activeEnv = nil
			c.hasCachedContainerEnv = true
			c.cachedContainerEnv = nil
		} else if existingDockerHost == "" && !strings.Contains(strings.ToLower(filepath.Base(cli)), "podman") {
			for _, sockPath := range candidateSockets {
				if sockPath == "" || (statSocket != nil && !statSocket(sockPath)) {
					continue
				}
				tryEnv := []string{formatDockerHostEnv(sockPath)}
				if retryOut, retryErr := runner(2*time.Second, tryEnv, cli, "ps", "-a", "--no-trunc", "--format", "{{json .}}"); retryErr == nil {
					psOut = retryOut
					err = nil
					activeEnv = tryEnv
					c.hasCachedContainerEnv = true
					c.cachedContainerEnv = append([]string(nil), tryEnv...)
					break
				}
			}
		}
	}

	if err != nil {
		c.containerBackoffUntil = now.Add(containerUnreachableBackoff)
		return SM2RawFrame{
			Kind:     "containers",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "unavailable",
			Message:  "容器引擎未运行",
		}
	}

	c.containerBackoffUntil = time.Time{}
	listLines := splitNonEmptyLines(psOut)
	var statsLines []string
	if len(listLines) > 0 {
		if statsOut, serr := runner(defaultContainerStatsWait, activeEnv, cli, "stats", "--no-stream", "--no-trunc", "--format", "{{json .}}"); serr == nil {
			statsLines = splitNonEmptyLines(statsOut)
		}
	}
	if listLines == nil {
		listLines = []string{}
	}
	return SM2RawFrame{
		Kind:           "containers",
		Sequence:       seq,
		Uptime:         uptime,
		BootID:         c.bootID,
		State:          "available",
		ContainerList:  listLines,
		ContainerStats: statsLines,
	}
}

func collectContainersFrameWith(
	bootID string,
	seq int64,
	uptime float64,
	cli string,
	runner func(timeout time.Duration, name string, args ...string) (string, error),
) SM2RawFrame {
	return collectContainersFrameWithEnv(
		bootID,
		seq,
		uptime,
		cli,
		"",
		nil,
		nil,
		func(timeout time.Duration, _ []string, name string, args ...string) (string, error) {
			return runner(timeout, name, args...)
		},
	)
}

func collectContainersFrameWithEnv(
	bootID string,
	seq int64,
	uptime float64,
	cli string,
	existingDockerHost string,
	candidateSockets []string,
	statSocket func(string) bool,
	runner func(timeout time.Duration, extraEnv []string, name string, args ...string) (string, error),
) SM2RawFrame {
	mc := &metricsCollector{bootID: bootID}
	return mc.collectContainersFrameStateful(seq, uptime, cli, existingDockerHost, candidateSockets, statSocket, runner)
}

func splitNonEmptyLines(raw string) []string {
	var out []string
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line != "" {
			out = append(out, line)
		}
	}
	return out
}

func readLinuxOSRelease() string {
	raw, err := os.ReadFile("/etc/os-release")
	if err != nil {
		return "Linux"
	}
	for _, line := range strings.Split(string(raw), "\n") {
		if strings.HasPrefix(line, "PRETTY_NAME=") {
			v := strings.TrimPrefix(line, "PRETTY_NAME=")
			v = strings.Trim(v, `"' `)
			if v != "" {
				return sanitizeSingleLine(v)
			}
		}
	}
	return "Linux"
}

func readLinuxBtime() string {
	raw, err := os.ReadFile("/proc/stat")
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == "btime" {
			return fields[1]
		}
	}
	return ""
}

func isCPUIndex(s string) bool {
	if !strings.HasPrefix(s, "cpu") || len(s) <= 3 {
		return false
	}
	_, err := strconv.Atoi(s[3:])
	return err == nil
}

func clampPercent(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

func sanitizeSingleLine(s string) string {
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "\t", " ")
	return strings.TrimSpace(s)
}

func runCmdQuick(name string, args ...string) string {
	out, err := runCmdTimeout(1500*time.Millisecond, name, args...)
	if err != nil {
		return ""
	}
	return out
}

func runCmdTimeout(timeout time.Duration, name string, args ...string) (string, error) {
	return runCmdTimeoutEnv(timeout, nil, name, args...)
}

func runCmdTimeoutEnv(timeout time.Duration, extraEnv []string, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = buildCommandEnv(name, extraEnv...)
	out, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func buildCommandEnv(name string, extraVars ...string) []string {
	home, _ := os.UserHomeDir()
	return buildCommandEnvFrom(os.Environ(), home, name, extraVars...)
}

func buildCommandEnvFrom(baseEnv []string, fallbackHome string, name string, extraVars ...string) []string {
	isWin := runtime.GOOS == "windows"
	normKey := func(k string) string {
		if isWin {
			return strings.ToUpper(k)
		}
		return k
	}

	overridden := make(map[string]bool, len(extraVars)+2)
	var cleanExtra []string
	for _, kv := range extraVars {
		k, _, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		overridden[normKey(k)] = true
		cleanExtra = append(cleanExtra, kv)
	}

	var existingPath string
	hasHome := overridden[normKey("HOME")]
	filtered := make([]string, 0, len(baseEnv)+len(cleanExtra)+3)

	for _, kv := range baseEnv {
		k, v, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		nk := normKey(k)
		if nk == "PATH" {
			if existingPath == "" {
				existingPath = v
			}
			continue
		}
		if nk == "LC_ALL" || overridden[nk] {
			continue
		}
		if nk == "HOME" {
			if v == "" {
				continue
			}
			hasHome = true
		}
		filtered = append(filtered, kv)
	}

	if !hasHome && fallbackHome != "" {
		filtered = append(filtered, "HOME="+fallbackHome)
	}

	if !overridden[normKey("PATH")] {
		sep := string(os.PathListSeparator)
		var segs []string
		seenSeg := make(map[string]bool, 12)
		addSeg := func(p string) {
			p = strings.TrimSpace(p)
			if p == "" || p == "." {
				return
			}
			key := p
			if isWin {
				key = strings.ToLower(p)
			}
			if seenSeg[key] {
				return
			}
			seenSeg[key] = true
			segs = append(segs, p)
		}
		if filepath.IsAbs(name) {
			addSeg(filepath.Dir(name))
		}
		if !isWin {
			addSeg("/opt/homebrew/bin")
			addSeg("/usr/local/bin")
		}
		for _, p := range strings.Split(existingPath, sep) {
			addSeg(p)
		}
		if !isWin {
			addSeg("/usr/bin")
			addSeg("/bin")
			addSeg("/usr/sbin")
			addSeg("/sbin")
		}
		filtered = append(filtered, "PATH="+strings.Join(segs, sep))
	}

	if !overridden[normKey("LC_ALL")] {
		filtered = append(filtered, "LC_ALL=C")
	}

	filtered = append(filtered, cleanExtra...)
	return filtered
}

// ============================================================================
// Compact Scalar Metrics Sampler for /ws/signal Piggyback (~100 bytes)
// ============================================================================

type scalarMetricsSampler struct {
	collector *metricsCollector
	seq       int64
	prevNetAt time.Time
	prevRx    uint64
	prevTx    uint64
}

func newScalarMetricsSampler() *scalarMetricsSampler {
	return &scalarMetricsSampler{
		collector: newMetricsCollector(),
	}
}

func (s *scalarMetricsSampler) Sample(now time.Time) proto.NodeMetricsPayload {
	basic := s.collector.collectBasicFrame(s.seq)
	vol := s.collector.collectVolumesFrame(s.seq, basic.Uptime)
	s.seq++

	var out proto.NodeMetricsPayload
	out.SampledAt = now.UTC().UnixMilli()

	if basic.CPUPercent != nil && !math.IsNaN(*basic.CPUPercent) && !math.IsInf(*basic.CPUPercent, 0) {
		v := roundOneDecimal(clampPercent(*basic.CPUPercent))
		out.CPUPercent = &v
	}

	if memPct, ok := parseMemoryUsedPercent(basic.Memory); ok {
		v := roundOneDecimal(memPct)
		out.MemoryPercent = &v
	}

	if diskPct, ok := parseRootDiskUsedPercent(vol.VolumeLines); ok {
		v := roundOneDecimal(diskPct)
		out.DiskPercent = &v
	}

	rxBytes, txBytes, hasNet := sumNonLoopbackNetworkBytes(basic.Network)
	if hasNet {
		if !s.prevNetAt.IsZero() {
			dt := now.Sub(s.prevNetAt).Seconds()
			if dt >= 0.05 && rxBytes >= s.prevRx && txBytes >= s.prevTx {
				rxRate := math.Round(float64(rxBytes-s.prevRx) / dt)
				txRate := math.Round(float64(txBytes-s.prevTx) / dt)
				out.ReceiveBytesPerSecond = &rxRate
				out.SendBytesPerSecond = &txRate
			}
		} else {
			zero := 0.0
			out.ReceiveBytesPerSecond = &zero
			out.SendBytesPerSecond = &zero
		}
		s.prevNetAt = now
		s.prevRx = rxBytes
		s.prevTx = txBytes
	}

	if runtime.GOOS == "linux" {
		if tempC, ok := sampleLinuxTemperatureCelsius(); ok {
			v := roundOneDecimal(tempC)
			out.TemperatureCelsius = &v
		}
	}

	return out
}

func roundOneDecimal(v float64) float64 {
	return math.Round(v*10.0) / 10.0
}

func parseMemoryUsedPercent(lines []string) (float64, bool) {
	var totalKB, availKB, freeKB, buffersKB, cachedKB uint64
	var hasAvail bool
	for _, line := range lines {
		parts := strings.SplitN(line, ":", 2)
		if len(parts) != 2 {
			continue
		}
		key := strings.TrimSpace(parts[0])
		fields := strings.Fields(parts[1])
		if len(fields) == 0 {
			continue
		}
		val, err := strconv.ParseUint(fields[0], 10, 64)
		if err != nil {
			continue
		}
		switch key {
		case "MemTotal":
			totalKB = val
		case "MemAvailable":
			availKB = val
			hasAvail = true
		case "MemFree":
			freeKB = val
		case "Buffers":
			buffersKB = val
		case "Cached":
			cachedKB = val
		}
	}
	if totalKB == 0 {
		return 0, false
	}
	if !hasAvail {
		availKB = freeKB + buffersKB + cachedKB
	}
	if availKB > totalKB {
		availKB = totalKB
	}
	usedPct := float64(totalKB-availKB) / float64(totalKB) * 100.0
	return clampPercent(usedPct), true
}

func sumNonLoopbackNetworkBytes(lines []string) (rxTotal uint64, txTotal uint64, ok bool) {
	for _, line := range lines {
		colon := strings.IndexByte(line, ':')
		if colon <= 0 {
			continue
		}
		iface := strings.TrimSpace(line[:colon])
		lower := strings.ToLower(iface)
		if lower == "lo" || strings.HasPrefix(lower, "lo0") || strings.HasPrefix(lower, "utun") ||
			strings.HasPrefix(lower, "awdl") || strings.HasPrefix(lower, "llw") || strings.HasPrefix(lower, "anpi") ||
			strings.HasPrefix(lower, "gif") || strings.HasPrefix(lower, "stf") || strings.HasPrefix(lower, "pktap") ||
			strings.HasPrefix(lower, "ipsec") || strings.HasPrefix(lower, "feth") || strings.HasPrefix(lower, "xhc") ||
			bypass.IsVirtualInterfaceName(iface) {
			continue
		}
		fields := strings.Fields(line[colon+1:])
		if len(fields) < 9 {
			continue
		}
		rx, err1 := strconv.ParseUint(fields[0], 10, 64)
		tx, err2 := strconv.ParseUint(fields[8], 10, 64)
		if err1 != nil || err2 != nil {
			continue
		}
		rxTotal += rx
		txTotal += tx
		ok = true
	}
	return rxTotal, txTotal, ok
}

func parseRootDiskUsedPercent(lines []string) (float64, bool) {
	type diskRow struct {
		mount string
		pct   float64
	}
	var rows []diskRow
	for i, line := range lines {
		if i == 0 && strings.HasPrefix(strings.ToLower(strings.TrimSpace(line)), "filesystem") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 6 {
			continue
		}
		mount := fields[len(fields)-1]
		usedKB, err1 := strconv.ParseUint(fields[len(fields)-4], 10, 64)
		availKB, err2 := strconv.ParseUint(fields[len(fields)-3], 10, 64)
		if err1 == nil && err2 == nil && (usedKB+availKB) > 0 {
			pct := float64(usedKB) / float64(usedKB+availKB) * 100.0
			rows = append(rows, diskRow{mount: mount, pct: clampPercent(pct)})
			continue
		}
		capStr := strings.TrimSuffix(fields[len(fields)-2], "%")
		if pctVal, err := strconv.ParseFloat(capStr, 64); err == nil && pctVal >= 0 && pctVal <= 100 {
			rows = append(rows, diskRow{mount: mount, pct: pctVal})
		}
	}
	for _, r := range rows {
		if r.mount == "/System/Volumes/Data" {
			return r.pct, true
		}
	}
	for _, r := range rows {
		if r.mount == "/" {
			return r.pct, true
		}
	}
	if sysDrive := strings.TrimSpace(os.Getenv("SystemDrive")); sysDrive != "" {
		want := strings.ToUpper(sysDrive) + `\`
		for _, r := range rows {
			if strings.EqualFold(r.mount, want) {
				return r.pct, true
			}
		}
	}
	for _, r := range rows {
		if strings.EqualFold(r.mount, `C:\`) {
			return r.pct, true
		}
	}
	if len(rows) > 0 {
		return rows[0].pct, true
	}
	return 0, false
}

func sampleLinuxTemperatureCelsius() (float64, bool) {
	paths, _ := filepath.Glob("/sys/class/thermal/thermal_zone*/temp")
	best := -1000.0
	found := false
	for _, p := range paths {
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		v, err := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64)
		if err != nil {
			continue
		}
		if v > 250 {
			v = v / 1000.0
		}
		if v > -40 && v < 150 {
			if !found || v > best {
				best = v
				found = true
			}
		}
	}
	return best, found
}
