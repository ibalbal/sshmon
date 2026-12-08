//go:build windows

package netd

import (
	"os"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
	"unsafe"

	"sshmon/mesh/conn/bypass"
)

func TestWindowsMetricsStructLayouts(t *testing.T) {
	if got := unsafe.Sizeof(mibIfRow2{}); got != 1352 {
		t.Fatalf("sizeof(mibIfRow2) = %d, want 1352", got)
	}
	if got := unsafe.Sizeof(diskPerformance{}); got != 88 {
		t.Fatalf("sizeof(diskPerformance) = %d, want 88", got)
	}
	if got := unsafe.Sizeof(systemProcessorPerformanceInfo{}); got != 48 {
		t.Fatalf("sizeof(systemProcessorPerformanceInfo) = %d, want 48", got)
	}
	if got := unsafe.Sizeof(memoryStatusEx{}); got != 64 {
		t.Fatalf("sizeof(memoryStatusEx) = %d, want 64", got)
	}
}

func TestWindowsNativeMetricsCollection(t *testing.T) {
	c := newMetricsCollector()
	if !strings.HasPrefix(c.operatingSystem, "Windows") {
		t.Fatalf("expected Windows OS name, got %q", c.operatingSystem)
	}
	if c.kernel == "" || !strings.Contains(c.kernel, ".") {
		t.Fatalf("expected Windows kernel version (major.minor.build), got %q", c.kernel)
	}
	if c.baseUptime <= 0 {
		t.Fatalf("expected positive Windows uptime from GetTickCount64, got %f", c.baseUptime)
	}

	// Sleep briefly so GetSystemTimes delta is non-zero
	time.Sleep(60 * time.Millisecond)
	basic := c.collectBasicFrame(1)

	if basic.CPUPercent == nil || *basic.CPUPercent < 0 || *basic.CPUPercent > 100 {
		t.Fatalf("invalid Windows CPUPercent: %v", basic.CPUPercent)
	}
	wantCores := runtime.NumCPU()
	if len(basic.CPU) < wantCores+1 {
		t.Fatalf("expected at least %d CPU lines (aggregate + %d cores), got %d: %v", wantCores+1, wantCores, len(basic.CPU), basic.CPU)
	}
	if !strings.HasPrefix(basic.CPU[0], "cpu  ") {
		t.Fatalf("expected aggregate line starting with 'cpu  ', got %q", basic.CPU[0])
	}
	if !strings.HasPrefix(basic.CPU[1], "cpu0 ") {
		t.Fatalf("expected first core line starting with 'cpu0 ', got %q", basic.CPU[1])
	}

	memPct, ok := parseMemoryUsedPercent(basic.Memory)
	if !ok || memPct <= 0 || memPct > 100 {
		t.Fatalf("expected valid Windows memory usage percent, got ok=%v pct=%v lines=%v", ok, memPct, basic.Memory)
	}
	hasSwapTotal := false
	for _, line := range basic.Memory {
		if strings.HasPrefix(line, "SwapTotal:") {
			hasSwapTotal = true
		}
	}
	if !hasSwapTotal {
		t.Fatalf("expected SwapTotal line in Windows memory metrics: %v", basic.Memory)
	}

	for _, line := range basic.Network {
		colon := strings.LastIndexByte(line, ':')
		if colon <= 0 {
			t.Fatalf("invalid /proc/net/dev line: %q", line)
		}
		fields := strings.Fields(line[colon+1:])
		if len(fields) != 16 {
			t.Fatalf("expected 16 network counters in %q, got %d", line, len(fields))
		}
		for _, f := range fields {
			if _, err := strconv.ParseUint(f, 10, 64); err != nil {
				t.Fatalf("non-uint64 field %q in %q", f, line)
			}
		}
	}

	for _, line := range basic.Diskstats {
		fields := strings.Fields(line)
		if len(fields) < 14 {
			t.Fatalf("expected >=14 diskstats fields in %q, got %d", line, len(fields))
		}
	}

	// Volumes frame (df -Pk compatible)
	vol := c.collectVolumesFrame(1, basic.Uptime)
	if len(vol.VolumeLines) == 0 {
		t.Fatal("expected at least one fixed Windows volume line")
	}
	volRe := regexp.MustCompile(`^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%\s+(.+)$`)
	for _, line := range vol.VolumeLines {
		if !volRe.MatchString(line) {
			t.Fatalf("Windows volume line %q does not match LinuxMetricsProcessor regex", line)
		}
	}
	if diskPct, ok := parseRootDiskUsedPercent(vol.VolumeLines); !ok || diskPct < 0 || diskPct > 100 {
		t.Fatalf("parseRootDiskUsedPercent failed on Windows volumes %v: ok=%v pct=%v", vol.VolumeLines, ok, diskPct)
	}

	// Processes slow frame (2 samples to exercise delta CPU% path)
	p1 := c.collectProcessesFrame(0, c.currentUptime())
	if p1.State != "available" || len(p1.DirectProcesses) == 0 {
		t.Fatalf("expected available Windows processes frame, got state=%q count=%d", p1.State, len(p1.DirectProcesses))
	}
	time.Sleep(50 * time.Millisecond)
	p2 := c.collectProcessesFrame(5, c.currentUptime())
	if p2.State != "available" || len(p2.DirectProcesses) == 0 {
		t.Fatalf("expected available second Windows processes frame, got state=%q count=%d", p2.State, len(p2.DirectProcesses))
	}
	selfPID := os.Getpid()
	foundPositiveRSS := false
	for _, p := range p2.DirectProcesses {
		if p.RSSKilobytes > 0 {
			foundPositiveRSS = true
		}
		if p.PID == selfPID && p.RSSKilobytes == 0 {
			t.Fatalf("expected positive RSS for self PID %d", selfPID)
		}
	}
	if !foundPositiveRSS {
		t.Fatal("expected at least one Windows process with positive RSSKilobytes")
	}
}

func TestWindowsVirtualInterfaceFilterAndDockerNamedPipe(t *testing.T) {
	shouldFilter := []string{
		"vEthernet (WSL)",
		"vEthernet (Default Switch)",
		"vEthernet (DockerNAT)",
		"Loopback Pseudo-Interface 1",
		"Npcap Loopback Adapter",
		"VMware Network Adapter VMnet8",
		"VirtualBox Host-Only Network",
		"Tailscale",
		"ZeroTier One [abc123]",
		"Hyper-V Virtual Ethernet Adapter",
	}
	for _, name := range shouldFilter {
		if !bypass.IsVirtualInterfaceName(name) {
			t.Fatalf("expected Windows virtual NIC %q to be filtered", name)
		}
	}

	shouldKeep := []string{
		"Ethernet",
		"Ethernet 2",
		"Wi-Fi",
		"WLAN",
		"Intel(R) Ethernet Controller (3) I225-V",
	}
	for _, name := range shouldKeep {
		if bypass.IsVirtualInterfaceName(name) {
			t.Fatalf("expected physical Windows NIC %q NOT to be filtered", name)
		}
	}

	// Verify Windows Docker named pipe fallback passes DOCKER_HOST=npipe://... without prepending unix://
	socks := candidateDockerSockets("")
	if len(socks) == 0 || !strings.HasPrefix(socks[0], "npipe://") {
		t.Fatalf("expected npipe:// candidate on Windows, got %v", socks)
	}
	var seenEnv string
	frame := collectContainersFrameWithEnv(
		"boot-win",
		0,
		10.0,
		`C:\Program Files\Docker\Docker\resources\bin\docker.exe`,
		"",
		socks,
		func(string) bool { return true },
		func(_ time.Duration, extraEnv []string, _ string, args ...string) (string, error) {
			if len(extraEnv) > 0 {
				seenEnv = extraEnv[0]
			}
			if args[0] == "ps" {
				if len(extraEnv) == 0 {
					return "", os.ErrNotExist
				}
				return `{"ID":"w1","Names":"redis","State":"running","Status":"Up 2m"}` + "\n", nil
			}
			return `{"ID":"w1","Name":"redis","CPUPerc":"1.5%","MemUsage":"16MiB / 4GiB","MemPerc":"0.4%"}` + "\n", nil
		},
	)
	if frame.State != "available" || seenEnv != "DOCKER_HOST=npipe:////./pipe/docker_engine" {
		t.Fatalf("unexpected Windows Docker named pipe fallback: state=%q seenEnv=%q", frame.State, seenEnv)
	}
}
