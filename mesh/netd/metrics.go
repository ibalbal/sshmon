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
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// SM2RawFrame matches Sources/SSHMonCore/LinuxMetrics.swift (LinuxRawFrame) 1-for-1.
type SM2RawFrame struct {
	Kind            string   `json:"kind"`
	Sequence        int64    `json:"sequence"`
	Uptime          float64  `json:"uptime"`
	BootID          string   `json:"bootID"`
	Hostname        string   `json:"hostname,omitempty"`
	OperatingSystem string   `json:"operatingSystem,omitempty"`
	Kernel          string   `json:"kernel,omitempty"`
	CoreCount       int      `json:"coreCount,omitempty"`
	ClockTicks      int      `json:"clockTicks,omitempty"`
	PageSize        int      `json:"pageSize,omitempty"`
	CPU             []string `json:"cpu,omitempty"`
	CPUPercent      *float64 `json:"cpuPercent,omitempty"`
	Load            string   `json:"load,omitempty"`
	Memory          []string `json:"memory,omitempty"`
	Network         []string `json:"network,omitempty"`
	Diskstats       []string `json:"diskstats,omitempty"`
	PartitionNames  []string `json:"partitionNames,omitempty"`
	InterfaceLines  []string `json:"interfaceLines,omitempty"`
	VolumeLines     []string `json:"volumeLines,omitempty"`
	State           string   `json:"state,omitempty"`
	Message         string   `json:"message,omitempty"`
}

type metricsCollector struct {
	bootID          string
	bootEpoch       int64
	startTime       time.Time
	hostname        string
	operatingSystem string
	kernel          string
	coreCount       int
	clockTicks      int
	pageSize        int
	prevLinuxCPU    []uint64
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

	c := &metricsCollector{
		startTime:  now,
		bootEpoch:  now.Unix(),
		hostname:   sanitizeSingleLine(host),
		kernel:     sanitizeSingleLine(runCmdQuick("uname", "-r")),
		coreCount:  cores,
		clockTicks: 100,
		pageSize:   page,
	}

	switch runtime.GOOS {
	case "darwin":
		ver := sanitizeSingleLine(runCmdQuick("sw_vers", "-productVersion"))
		if ver != "" {
			c.operatingSystem = "macOS " + ver
		} else {
			c.operatingSystem = "macOS"
		}
		if bootSec := parseDarwinBootEpoch(runCmdQuick("sysctl", "-n", "kern.boottime")); bootSec > 0 {
			c.bootEpoch = bootSec
		}
		c.bootID = strconv.FormatInt(c.bootEpoch, 10)
	case "linux":
		c.operatingSystem = readLinuxOSRelease()
		if bid, err := os.ReadFile("/proc/sys/kernel/random/boot_id"); err == nil {
			s := sanitizeSingleLine(string(bid))
			if s != "" {
				c.bootID = s
			}
		}
		if c.bootID == "" {
			if btime := readLinuxBtime(); btime != "" {
				c.bootID = btime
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

// StreamMetrics writes live SM2\t{json}\n frames to w at the configured interval (default 1s) until ctx is canceled or write fails.
func StreamMetrics(ctx context.Context, w io.Writer, interval time.Duration) error {
	if interval <= 0 {
		interval = time.Second
	}
	collector := newMetricsCollector()
	var seq int64

	emitTick := func() error {
		basic := collector.collectBasicFrame(seq)
		if err := writeSM2Frame(w, basic); err != nil {
			return err
		}
		if seq%30 == 0 {
			vol := collector.collectVolumesFrame(seq, basic.Uptime)
			if err := writeSM2Frame(w, vol); err != nil {
				return err
			}
			if runtime.GOOS == "darwin" && seq == 0 {
				for _, mod := range []string{"temperatures", "processes", "containers"} {
					unavail := SM2RawFrame{
						Kind:     mod,
						Sequence: seq,
						Uptime:   basic.Uptime,
						BootID:   collector.bootID,
						State:    "unavailable",
						Message:  "macOS 暂不支持此项采集",
					}
					if err := writeSM2Frame(w, unavail); err != nil {
						return err
					}
				}
			}
		}
		seq++
		return nil
	}

	if err := emitTick(); err != nil {
		return err
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := emitTick(); err != nil {
				return err
			}
		}
	}
}

func writeSM2Frame(w io.Writer, frame SM2RawFrame) error {
	raw, err := json.Marshal(frame)
	if err != nil {
		return err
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
	if runtime.GOOS == "linux" {
		if raw, err := os.ReadFile("/proc/uptime"); err == nil {
			fields := strings.Fields(string(raw))
			if len(fields) > 0 {
				if v, err := strconv.ParseFloat(fields[0], 64); err == nil && v >= 0 {
					return v
				}
			}
		}
	}
	up := float64(time.Now().Unix() - c.bootEpoch)
	if up < 0 {
		up = time.Since(c.startTime).Seconds()
	}
	if up < 0 {
		up = 0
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
	// CPU percentage via fast unprivileged `ps -A -o %cpu` normalized by logical core count
	pct := sampleDarwinCPUPercent(c.coreCount)
	frame.CPUPercent = &pct

	// Load averages via `sysctl -n vm.loadavg` (e.g. "{ 1.52 1.40 1.28 }")
	loadRaw := strings.NewReplacer("{", "", "}", "").Replace(runCmdQuick("sysctl", "-n", "vm.loadavg"))
	loadFields := strings.Fields(loadRaw)
	if len(loadFields) >= 3 {
		frame.Load = strings.Join(loadFields[:3], " ")
	} else {
		frame.Load = "0.00 0.00 0.00"
	}

	// Memory via `sysctl -n hw.memsize`, `vm_stat`, and `sysctl -n vm.swapusage`
	frame.Memory = collectDarwinMemoryLines(uint64(c.pageSize))
	if len(frame.Memory) == 0 {
		frame.Memory = fallbackMemoryLines()
	}

	// Network counters via `netstat -ibn`
	frame.Network = collectDarwinNetworkLines()
}

func (c *metricsCollector) populateFallbackBasic(frame *SM2RawFrame) {
	zero := 0.0
	frame.CPUPercent = &zero
	frame.Load = "0.00 0.00 0.00"
	frame.Memory = fallbackMemoryLines()
}

func (c *metricsCollector) collectVolumesFrame(seq int64, uptime float64) SM2RawFrame {
	var volLines []string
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

	return SM2RawFrame{
		Kind:           "volumes",
		Sequence:       seq,
		Uptime:         uptime,
		BootID:         c.bootID,
		VolumeLines:    volLines,
		InterfaceLines: collectGoInterfaceAddressLines(),
	}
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
			lines = append(lines, fmt.Sprintf("%d: %s %s %s/%d", iface.Index, iface.Name, fam, addr.String(), ones))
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
	// Example: "{ sec = 1731900123, usec = 456789 } Mon Nov 18 ..."
	tokens := strings.Fields(strings.ReplaceAll(raw, ",", " "))
	for i := 0; i+2 < len(tokens); i++ {
		if tokens[i] == "sec" && tokens[i+1] == "=" {
			if v, err := strconv.ParseInt(tokens[i+2], 10, 64); err == nil && v > 0 {
				return v
			}
		}
	}
	return 0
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
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return string(out)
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
		if lower == "lo" || strings.HasPrefix(lower, "lo0") || strings.HasPrefix(lower, "utun") || strings.HasPrefix(lower, "awdl") || strings.HasPrefix(lower, "llw") {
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
