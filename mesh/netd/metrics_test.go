package netd

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"go/build"
	"io"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestDaemonVersionIs079(t *testing.T) {
	if DaemonVersion != "0.7.9" {
		t.Fatalf("expected DaemonVersion 0.7.9, got %q", DaemonVersion)
	}
}

func TestBuildCommandEnvSinglePathAndOverrides(t *testing.T) {
	if runtime.GOOS == "windows" {
		base := []string{
			`Path=C:\Windows\System32;C:\Windows`,
			"LC_ALL=en_US.UTF-8",
			"USER=tester",
			"DOCKER_HOST=npipe:////./pipe/old",
		}
		env := buildCommandEnvFrom(
			base,
			`C:\Users\tester`,
			`C:\Program Files\Docker\Docker\resources\bin\docker.exe`,
			"DOCKER_HOST=npipe:////./pipe/docker_engine",
			"CUSTOM_FLAG=1",
		)

		var pathVals, lcAllVals, homeVals, dockerHostVals []string
		for _, kv := range env {
			k, v, ok := strings.Cut(kv, "=")
			if !ok {
				continue
			}
			switch strings.ToUpper(k) {
			case "PATH":
				pathVals = append(pathVals, v)
			case "LC_ALL":
				lcAllVals = append(lcAllVals, v)
			case "HOME":
				homeVals = append(homeVals, v)
			case "DOCKER_HOST":
				dockerHostVals = append(dockerHostVals, v)
			}
		}

		if len(pathVals) != 1 {
			t.Fatalf("expected exactly 1 PATH= entry, got %d: %v", len(pathVals), pathVals)
		}
		wantPrefix := `C:\Program Files\Docker\Docker\resources\bin;C:\Windows\System32;C:\Windows`
		if pathVals[0] != wantPrefix {
			t.Fatalf("expected Windows PATH %q, got %q", wantPrefix, pathVals[0])
		}
		if len(lcAllVals) != 1 || lcAllVals[0] != "C" {
			t.Fatalf("expected single LC_ALL=C, got %v", lcAllVals)
		}
		if len(homeVals) != 1 || homeVals[0] != `C:\Users\tester` {
			t.Fatalf("expected fallback HOME=C:\\Users\\tester, got %v", homeVals)
		}
		if len(dockerHostVals) != 1 || dockerHostVals[0] != "npipe:////./pipe/docker_engine" {
			t.Fatalf("expected overridden single DOCKER_HOST, got %v", dockerHostVals)
		}

		out, err := runCmdTimeoutEnv(
			2*time.Second,
			[]string{"SSHMON_TEST_EXTRA=ok-123"},
			"cmd.exe",
			"/c",
			"echo %PATH%^|%SSHMON_TEST_EXTRA%",
		)
		if err != nil {
			t.Fatalf("runCmdTimeoutEnv failed on Windows: %v", err)
		}
		parts := strings.SplitN(strings.TrimSpace(out), "|", 2)
		if len(parts) != 2 || parts[1] != "ok-123" || !strings.Contains(strings.ToLower(parts[0]), `windows\system32`) {
			t.Fatalf("unexpected Windows child env output: %q", out)
		}
		return
	}

	base := []string{
		"PATH=/usr/bin:/bin",
		"LC_ALL=en_US.UTF-8",
		"USER=tester",
		"DOCKER_HOST=unix:///old.sock",
	}
	env := buildCommandEnvFrom(
		base,
		"/Users/tester",
		"/Applications/Docker.app/Contents/Resources/bin/docker",
		"DOCKER_HOST=unix:///Users/tester/.orbstack/run/docker.sock",
		"CUSTOM_FLAG=1",
	)

	var pathVals, lcAllVals, homeVals, dockerHostVals []string
	for _, kv := range env {
		switch {
		case strings.HasPrefix(kv, "PATH="):
			pathVals = append(pathVals, strings.TrimPrefix(kv, "PATH="))
		case strings.HasPrefix(kv, "LC_ALL="):
			lcAllVals = append(lcAllVals, strings.TrimPrefix(kv, "LC_ALL="))
		case strings.HasPrefix(kv, "HOME="):
			homeVals = append(homeVals, strings.TrimPrefix(kv, "HOME="))
		case strings.HasPrefix(kv, "DOCKER_HOST="):
			dockerHostVals = append(dockerHostVals, strings.TrimPrefix(kv, "DOCKER_HOST="))
		}
	}

	if len(pathVals) != 1 {
		t.Fatalf("expected exactly 1 PATH= entry, got %d: %v", len(pathVals), pathVals)
	}
	wantPrefix := "/Applications/Docker.app/Contents/Resources/bin:/opt/homebrew/bin:/usr/local/bin:"
	if !strings.HasPrefix(pathVals[0], wantPrefix) {
		t.Fatalf("expected PATH to start with %q, got %q", wantPrefix, pathVals[0])
	}
	for _, req := range []string{"/usr/bin", "/bin", "/usr/sbin", "/sbin"} {
		if !strings.Contains(":"+pathVals[0]+":", ":"+req+":") {
			t.Fatalf("expected PATH %q to contain %q", pathVals[0], req)
		}
	}

	if len(lcAllVals) != 1 || lcAllVals[0] != "C" {
		t.Fatalf("expected single LC_ALL=C, got %v", lcAllVals)
	}
	if len(homeVals) != 1 || homeVals[0] != "/Users/tester" {
		t.Fatalf("expected fallback HOME=/Users/tester, got %v", homeVals)
	}
	if len(dockerHostVals) != 1 || dockerHostVals[0] != "unix:///Users/tester/.orbstack/run/docker.sock" {
		t.Fatalf("expected overridden single DOCKER_HOST, got %v", dockerHostVals)
	}

	// Verify child process getenv("PATH") and extraEnv actually take effect via runCmdTimeoutEnv
	out, err := runCmdTimeoutEnv(
		2*time.Second,
		[]string{"SSHMON_TEST_EXTRA=ok-123"},
		"/bin/sh",
		"-c",
		`printf '%s|%s' "$PATH" "$SSHMON_TEST_EXTRA"`,
	)
	if err != nil {
		t.Fatalf("runCmdTimeoutEnv failed: %v", err)
	}
	parts := strings.SplitN(out, "|", 2)
	if len(parts) != 2 || parts[1] != "ok-123" || !strings.Contains(parts[0], "/opt/homebrew/bin") {
		t.Fatalf("unexpected child env output: %q", out)
	}
}

func TestContainerSocketFallbackAndReuseForStats(t *testing.T) {
	tmpHome := t.TempDir()
	dockerDesktopSock := filepath.Join(tmpHome, ".docker/run/docker.sock") // does NOT exist
	orbSock := filepath.Join(tmpHome, ".orbstack/run/docker.sock")         // exists, daemon stopped
	colimaSock := filepath.Join(tmpHome, ".colima/default/docker.sock")    // exists, daemon active!

	if err := os.MkdirAll(filepath.Dir(orbSock), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(orbSock, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(colimaSock), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(colimaSock, nil, 0600); err != nil {
		t.Fatal(err)
	}

	candidates := candidateDockerSockets(tmpHome)
	if runtime.GOOS == "windows" {
		candidates = []string{dockerDesktopSock, orbSock, colimaSock}
	}
	statFn := func(p string) bool {
		st, err := os.Stat(p)
		return err == nil && !st.IsDir()
	}

	var seenCalls []string
	var statsEnv []string
	frame := collectContainersFrameWithEnv(
		"boot-mac",
		10,
		120.5,
		"/opt/homebrew/bin/docker",
		"",
		candidates,
		statFn,
		func(_ time.Duration, extraEnv []string, _ string, args ...string) (string, error) {
			envTag := strings.Join(extraEnv, ",")
			seenCalls = append(seenCalls, args[0]+"@"+envTag)
			if envTag == "DOCKER_HOST=unix://"+dockerDesktopSock {
				t.Fatalf("must not probe non-existent socket %s", dockerDesktopSock)
			}
			if args[0] == "ps" {
				if envTag == "DOCKER_HOST=unix://"+colimaSock {
					return `{"ID":"c42","Names":"api-gw","State":"running","Status":"Up 10m"}` + "\n", nil
				}
				return "", fmt.Errorf("cannot connect to docker daemon (%s)", envTag)
			}
			if args[0] == "stats" {
				statsEnv = append([]string(nil), extraEnv...)
				return `{"ID":"c42","Name":"api-gw","CPUPerc":"12.5%","MemUsage":"64MiB / 2GiB","MemPerc":"3.1%"}` + "\n", nil
			}
			return "", fmt.Errorf("unexpected command %v", args)
		},
	)

	if frame.State != "available" || len(frame.ContainerList) != 1 || len(frame.ContainerStats) != 1 {
		t.Fatalf("expected available containers frame via Colima socket, got %+v", frame)
	}
	wantEnv := "DOCKER_HOST=unix://" + colimaSock
	if len(statsEnv) != 1 || statsEnv[0] != wantEnv {
		t.Fatalf("expected stats to reuse %q, got %v (calls=%v)", wantEnv, statsEnv, seenCalls)
	}

	// When DOCKER_HOST is already explicitly set in environment, do NOT override it with fallback sockets
	var explicitProbes int
	unavail := collectContainersFrameWithEnv(
		"boot-mac",
		15,
		125.5,
		"/opt/homebrew/bin/docker",
		"unix:///custom/explicit.sock",
		candidates,
		statFn,
		func(_ time.Duration, extraEnv []string, _ string, _ ...string) (string, error) {
			explicitProbes++
			if len(extraEnv) != 0 {
				t.Fatalf("must not override pre-set DOCKER_HOST, got extraEnv=%v", extraEnv)
			}
			return "", fmt.Errorf("explicit socket down")
		},
	)
	if explicitProbes != 1 || unavail.State != "unavailable" {
		t.Fatalf("expected single probe without fallback when DOCKER_HOST is set, probes=%d state=%s", explicitProbes, unavail.State)
	}
}

func TestParseDarwinANS3NestedTreeAndWholeDiskPreference(t *testing.T) {
	ans3Tree := `+-o Root  <class IORegistryEntry, id 0x100000100>
  +-o AppleANS3NVMeController  <class AppleANS3NVMeController, id 0x100000250, registered, matched, active>
    +-o NS_01@1  <class IOBlockStorageDevice, id 0x100000ae0, registered, matched, active>
      +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7, registered, matched, active, busy 0 (33 ms), retain 8>
        | {
        |   "IOClass" = "IOBlockStorageDriver"
        |   "Statistics" = {"Operations (Write)"=1000,"Bytes (Read)"=10485760,"Total Time (Read)"=25000000,"Total Time (Write)"=50000000,"Bytes (Write)"=20971520,"Operations (Read)"=500}
        | }
        +-o EarlySlice  <class IOMedia, id 0x100000af6>
          | {
          |   "BSD Name" = "disk0s1"
          | }
        +-o APPLE SSD AP1024Z Media  <class IOMedia, id 0x100000af8, registered, matched, active>
          | {
          |   "Whole" = Yes
          |   "BSD Name" = "disk0"
          | }
          +-o IOGUIDPartitionScheme  <class IOGUIDPartitionScheme, id 0x100000afd>
            +-o Container@2  <class IOMedia, id 0x100000b02>
              | {
              |   "BSD Name" = "disk0s2"
              | }
              +-o AppleAPFSContainerScheme  <class AppleAPFSContainerScheme, id 0x100000b09>
                +-o AppleAPFSMedia  <class AppleAPFSMedia, id 0x100000b0b>
                  | {
                  |   "Whole" = Yes
                  |   "BSD Name" = "disk3"
                  | }
  +-o AppleDiskImageDriver  <class AppleDiskImageDriver, id 0x100000d10, registered, matched, active>
    | {
    |   "Statistics" = {"Bytes (Read)"=0,"Bytes (Write)"=0,"Operations (Read)"=0,"Operations (Write)"=0,"Total Time (Read)"=0,"Total Time (Write)"=0}
    | }
    +-o Apple sparseimage Media  <class IOMedia, id 0x100000d18>
      | {
      |   "BSD Name" = "disk4"
      | }
`

	got := parseDarwinIOBlockStorageDiskstats(ans3Tree)
	if len(got) != 1 {
		t.Fatalf("expected 1 active disk (skipping 0-byte AppleDiskImageDriver), got %d: %v", len(got), got)
	}
	want := fmt.Sprintf("1 0 disk0 500 0 %d 25 1000 0 %d 50 0 0 0", 10485760/512, 20971520/512)
	if got[0] != want {
		t.Fatalf("got %q, want %q", got[0], want)
	}

	// Slice-only subtree falls back cleanly to slice BSD Name when no whole-disk node exists
	sliceOnly := `+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000ff0>
  | {
  |   "Statistics" = {"Bytes (Read)"=51200,"Bytes (Write)"=102400,"Operations (Read)"=10,"Operations (Write)"=20,"Total Time (Read)"=2000000,"Total Time (Write)"=4000000}
  | }
  +-o PartitionMedia  <class IOMedia, id 0x100000ff1>
    | {
    |   "BSD Name" = "disk2s1"
    | }
`
	gotSlice := parseDarwinIOBlockStorageDiskstats(sliceOnly)
	if len(gotSlice) != 1 || !strings.HasPrefix(gotSlice[0], "1 0 disk2s1 ") {
		t.Fatalf("expected slice-only fallback to disk2s1, got %v", gotSlice)
	}
}

func TestMachCPUTickDeltaAndLiveDarwinSampling(t *testing.T) {
	// 1. Deterministic delta calculation (runs under both CGO_ENABLED=1 and CGO_ENABLED=0)
	prev := []uint64{1000, 0, 500, 8500} // total = 10000
	cur := []uint64{1150, 10, 590, 9050} // dUser=150, dNice=10, dSys=90, dIdle=550 -> dTotal=800, busy=250 -> 31.25%
	pct, ok := computeDarwinCPUPercentDelta(prev, cur)
	if !ok || math.Abs(pct-31.25) > 1e-6 {
		t.Fatalf("expected 31.25%% CPU delta, got pct=%v ok=%v", pct, ok)
	}

	// Zero-delta and counter wraparound return ok=false
	if _, ok := computeDarwinCPUPercentDelta(prev, prev); ok {
		t.Fatal("expected ok=false when dTotal == 0")
	}
	if _, ok := computeDarwinCPUPercentDelta(cur, prev); ok {
		t.Fatal("expected ok=false on counter regression")
	}

	// 2. Live Mach host_processor_info check when on Darwin
	if runtime.GOOS == "darwin" {
		lines, totals, machOK := readDarwinMachCPUTicks()
		if machOK {
			wantCores := runtime.NumCPU()
			if len(lines) != wantCores+1 {
				t.Fatalf("expected %d /proc/stat CPU lines (1 aggregate + %d cores), got %d", wantCores+1, wantCores, len(lines))
			}
			if !strings.HasPrefix(lines[0], "cpu  ") {
				t.Fatalf("expected aggregate line starting with 'cpu  ', got %q", lines[0])
			}
			if !strings.HasPrefix(lines[1], "cpu0 ") {
				t.Fatalf("expected first core line starting with 'cpu0 ', got %q", lines[1])
			}
			if len(totals) != 4 || (totals[0]+totals[1]+totals[2]+totals[3]) == 0 {
				t.Fatalf("expected non-zero 4-element totals slice, got %v", totals)
			}

			c := newMetricsCollector()
			f0 := c.collectBasicFrame(0)
			if f0.CPUPercent == nil || *f0.CPUPercent < 0 || *f0.CPUPercent > 100 || len(f0.CPU) != wantCores+1 {
				t.Fatalf("unexpected first basic frame on darwin+cgo: cpuPct=%v cpuLines=%d", f0.CPUPercent, len(f0.CPU))
			}
			time.Sleep(40 * time.Millisecond)
			f1 := c.collectBasicFrame(1)
			if f1.CPUPercent == nil || *f1.CPUPercent < 0 || *f1.CPUPercent > 100 || len(f1.CPU) != wantCores+1 {
				t.Fatalf("unexpected second basic frame on darwin+cgo: cpuPct=%v cpuLines=%d", f1.CPUPercent, len(f1.CPU))
			}
		}
	}
}

func TestStreamMetricsSlowCollectorSleep5sDoesNotBlock1sBasicFrames(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	collector := newMetricsCollector()
	collector.slowCollectHook = func(seq int64, uptime float64) []SM2RawFrame {
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(5 * time.Second):
			return []SM2RawFrame{{
				Kind:     "containers",
				Sequence: seq,
				Uptime:   uptime,
				BootID:   collector.bootID,
				State:    "unavailable",
				Message:  "slow-finished",
			}}
		}
	}

	pr, pw := io.Pipe()
	done := make(chan error, 1)
	go func() {
		done <- streamMetricsWithCollector(ctx, pw, time.Second, "all", collector)
		_ = pw.Close()
	}()

	var basicTimes []time.Time
	scanner := bufio.NewScanner(pr)
	scanner.Buffer(make([]byte, 64*1024), 1024*1024)
	for scanner.Scan() {
		line := scanner.Text()
		if !strings.HasPrefix(line, "SM2\t") {
			t.Fatalf("unexpected frame prefix: %q", line)
		}
		var frame SM2RawFrame
		if err := json.Unmarshal([]byte(line[4:]), &frame); err != nil {
			t.Fatalf("unmarshal SM2 frame: %v", err)
		}
		if frame.Kind == "basic" {
			basicTimes = append(basicTimes, time.Now())
			if len(basicTimes) >= 4 {
				cancel()
				break
			}
		}
	}
	_ = pr.Close()
	if err := <-done; err != nil {
		t.Fatalf("streamMetricsWithCollector returned error: %v", err)
	}
	if len(basicTimes) < 4 {
		t.Fatalf("expected at least 4 basic frames while slow collector slept 5s, got %d", len(basicTimes))
	}
	for i := 1; i < len(basicTimes); i++ {
		dt := basicTimes[i].Sub(basicTimes[i-1])
		if dt < 600*time.Millisecond || dt > 1700*time.Millisecond {
			t.Fatalf("expected ~1s basic frame interval while slow collector slept 5s, got delta[%d]=%v", i, dt)
		}
	}
}

func TestContainerSocketCacheAnd30sUnreachableBackoffAndStatsTimeout(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	mc := &metricsCollector{
		bootID:  "boot-cache",
		nowFunc: func() time.Time { return now },
	}
	orbSock := "/tmp/fake-orb.sock"
	deadSock := "/tmp/fake-dead.sock"
	candidates := []string{deadSock, orbSock}
	statFn := func(string) bool { return true }

	var calls []string
	var statsTimeoutSeen time.Duration
	orbHealthy := true
	runner := func(timeout time.Duration, extraEnv []string, _ string, args ...string) (string, error) {
		envTag := strings.Join(extraEnv, ",")
		calls = append(calls, args[0]+"@"+envTag)
		if args[0] == "ps" {
			if orbHealthy && envTag == "DOCKER_HOST=unix://"+orbSock {
				return `{"ID":"c1","Names":"web","State":"running","Status":"Up 1m"}` + "\n", nil
			}
			return "", fmt.Errorf("engine unreachable")
		}
		if args[0] == "stats" {
			statsTimeoutSeen = timeout
			return `{"ID":"c1","Name":"web","CPUPerc":"15.0%","MemUsage":"32MiB / 1GiB","MemPerc":"3.1%"}` + "\n", nil
		}
		return "", fmt.Errorf("unexpected %v", args)
	}

	// 1. First tick probes default -> deadSock -> orbSock, caches orbSock, and uses >=4s stats timeout (#8)
	f1 := mc.collectContainersFrameStateful(0, 10, "/usr/local/bin/docker", "", candidates, statFn, runner)
	if f1.State != "available" || len(f1.ContainerStats) != 1 {
		t.Fatalf("expected available container frame, got %+v", f1)
	}
	if statsTimeoutSeen < 4*time.Second {
		t.Fatalf("expected container stats timeout >= 4s, got %v", statsTimeoutSeen)
	}

	// 2. Second tick reuses cached orbSock directly without probing default or deadSock
	calls = nil
	f2 := mc.collectContainersFrameStateful(5, 15, "/usr/local/bin/docker", "", candidates, statFn, runner)
	if f2.State != "available" || len(calls) != 2 || calls[0] != "ps@DOCKER_HOST=unix://"+orbSock {
		t.Fatalf("expected cached socket direct reuse (2 calls: ps+stats), got calls=%v state=%s", calls, f2.State)
	}

	// 3. Engine goes down -> probes fail -> enters 30s backoff
	orbHealthy = false
	calls = nil
	f3 := mc.collectContainersFrameStateful(10, 20, "/usr/local/bin/docker", "", candidates, statFn, runner)
	if f3.State != "unavailable" || len(calls) == 0 {
		t.Fatalf("expected unavailable after probe failure, got state=%s calls=%v", f3.State, calls)
	}

	// 4. Within 30s backoff window (t + 15s), zero CLI commands are spawned
	now = now.Add(15 * time.Second)
	calls = nil
	f4 := mc.collectContainersFrameStateful(15, 35, "/usr/local/bin/docker", "", candidates, statFn, runner)
	if f4.State != "unavailable" || len(calls) != 0 {
		t.Fatalf("expected 0 calls during 30s unreachable backoff, got calls=%v state=%s", calls, f4.State)
	}

	// 5. After 30s backoff expires (t + 31s), engine recovers and resumes reporting
	now = now.Add(16 * time.Second)
	orbHealthy = true
	calls = nil
	f5 := mc.collectContainersFrameStateful(20, 51, "/usr/local/bin/docker", "", candidates, statFn, runner)
	if f5.State != "available" || len(f5.ContainerList) != 1 {
		t.Fatalf("expected recovery after 30s backoff window, got %+v (calls=%v)", f5, calls)
	}
}

func TestDarwinTemperatureCurationMillidegreesAndBounds(t *testing.T) {
	raw := []darwinRawTempSensor{
		{Product: "PMU tdie1", Celsius: 44.0},
		{Product: "PMU tdie2", Celsius: 46.0},
		{Product: "pACC MTR Temp Sensor0", Celsius: 52.4},
		{Product: "pACC MTR Temp Sensor1", Celsius: 53.6},
		{Product: "eACC MTR Temp Sensor0", Celsius: 39.2},
		{Product: "GPU MTR Temp Sensor1", Celsius: 48.0},
		{Product: "ANE MTR Temp Sensor1", Celsius: 41.5},
		{Product: "NAND CH0 temp", Celsius: 36.25},
		{Product: "gas gauge battery", Celsius: 31.0},
		// Out-of-range / bogus HID readings must be discarded:
		{Product: "Bogus Zero", Celsius: 0.0},
		{Product: "Bogus Cold", Celsius: 5.0},
		{Product: "Bogus Hot", Celsius: 145.0},
		{Product: "Bogus NaN", Celsius: math.NaN()},
	}

	got := curateDarwinTemperatures(raw)
	if len(got) == 0 || len(got) > 8 {
		t.Fatalf("expected 1..8 curated sensors, got %d: %+v", len(got), got)
	}
	if got[0].ID != "soc_avg" || got[0].Device != "apple_silicon" || got[0].Label != "SoC 平均" {
		t.Fatalf("expected primary sensor to be SoC 平均 (apple_silicon), got %+v", got[0])
	}

	byID := make(map[string]SM2RawTemperature, len(got))
	for _, s := range got {
		byID[s.ID] = s
	}
	// pACC mean = (52.4 + 53.6) / 2 = 53.0 °C -> "53000" millidegrees
	if byID["cpu_pcore"].Value != "53000" || byID["cpu_pcore"].Device != "apple_silicon" {
		t.Fatalf("expected cpu_pcore=53000 (apple_silicon), got %+v", byID["cpu_pcore"])
	}
	// NAND = 36.25 °C -> "36250" millidegrees
	if byID["nand_flash"].Value != "36250" {
		t.Fatalf("expected nand_flash=36250, got %+v", byID["nand_flash"])
	}
	// GPU = 48.0 °C -> "48000" millidegrees
	if byID["gpu_core"].Value != "48000" {
		t.Fatalf("expected gpu_core=48000, got %+v", byID["gpu_core"])
	}

	// All-invalid sensors return nil
	if invalid := curateDarwinTemperatures([]darwinRawTempSensor{{Product: "bad", Celsius: -5}, {Product: "hot", Celsius: 200}}); len(invalid) != 0 {
		t.Fatalf("expected nil for out-of-range sensors, got %+v", invalid)
	}
}

func TestDarwinZeroSubprocessCgoBasicMetrics(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only live cgo metrics verification")
	}

	// Verify cgo load, memory+pressure, and network in-process readers when CGO_ENABLED=1
	if _, _, cgoActive := readDarwinMachCPUTicks(); !cgoActive {
		t.Skip("CGO_ENABLED=0; skipping live cgo reader assertions")
	}

	load, ok := readDarwinLoadAvg()
	if !ok || len(strings.Fields(load)) != 3 {
		t.Fatalf("expected 3 loadavg fields from libc getloadavg, got ok=%v load=%q", ok, load)
	}

	memLines, pressure, ok := readDarwinMemoryAndPressure(16384)
	if !ok || len(memLines) != 5 {
		t.Fatalf("expected 5 memory lines from Mach host_statistics64, got ok=%v lines=%v", ok, memLines)
	}
	memPct, memOK := parseMemoryUsedPercent(memLines)
	if !memOK || memPct <= 0 || memPct > 100 {
		t.Fatalf("expected valid memory used percent from Mach VM counters, got ok=%v pct=%v lines=%v", memOK, memPct, memLines)
	}
	if pressure != 1 && pressure != 2 && pressure != 4 {
		t.Fatalf("expected kern.memorystatus_vm_pressure_level in {1,2,4}, got %d", pressure)
	}

	netLines, ok := readDarwinNetworkLines()
	if !ok || len(netLines) == 0 {
		t.Fatalf("expected non-empty active network lines from NET_RT_IFLIST2, got ok=%v lines=%v", ok, netLines)
	}
	for _, nl := range netLines {
		fields := strings.Fields(nl)
		if len(fields) != 17 {
			t.Fatalf("expected 17 tokens (iface: + 16 counters), got %q", nl)
		}
		iface := strings.TrimSuffix(fields[0], ":")
		if strings.HasPrefix(iface, "lo") {
			t.Fatalf("expected loopback interface %q to be excluded, got %v", iface, netLines)
		}
	}

	// Optional IOKit checks (gracefully tolerate Seatbelt/VM environments where IOKit properties are masked)
	if temps, tOK := readDarwinTemperatures(); tOK {
		for _, temp := range temps {
			if temp.Value == "" || temp.Label == "" {
				t.Fatalf("unexpected empty temperature field: %+v", temp)
			}
		}
	}
	if gpuPct, _, gOK := readDarwinGPUStats(); gOK {
		if gpuPct < 0 || gpuPct > 100 {
			t.Fatalf("expected GPU utilization in 0..100, got %v", gpuPct)
		}
	}
}

type parsedDarwinNetStat struct {
	rxBytes   uint64
	rxPackets uint64
	rxErrors  uint64
	txBytes   uint64
	txPackets uint64
	txErrors  uint64
}

func parseDarwinTestNetworkLines(t *testing.T, lines []string) map[string]parsedDarwinNetStat {
	t.Helper()
	out := make(map[string]parsedDarwinNetStat, len(lines))
	for _, nl := range lines {
		fields := strings.Fields(nl)
		if len(fields) != 17 || !strings.HasSuffix(fields[0], ":") {
			t.Fatalf("malformed network counter line: %q", nl)
		}
		name := strings.TrimSuffix(fields[0], ":")
		if name == "" {
			t.Fatalf("empty interface name in %q", nl)
		}
		if strings.HasPrefix(name, "lo") {
			t.Fatalf("loopback interface %q must be excluded from Darwin network lines: %v", name, lines)
		}
		if _, dup := out[name]; dup {
			t.Fatalf("duplicate interface %q in Darwin network lines: %v", name, lines)
		}
		vals := make([]uint64, 16)
		for i := 0; i < 16; i++ {
			v, err := strconv.ParseUint(fields[i+1], 10, 64)
			if err != nil {
				t.Fatalf("invalid uint64 counter %q in %q: %v", fields[i+1], nl, err)
			}
			vals[i] = v
		}
		out[name] = parsedDarwinNetStat{
			rxBytes:   vals[0],
			rxPackets: vals[1],
			rxErrors:  vals[2],
			txBytes:   vals[8],
			txPackets: vals[9],
			txErrors:  vals[10],
		}
	}
	return out
}

func TestDarwinSinglePassNetRTIfList2CountersAndExcludesLoopback(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only NET_RT_IFLIST2 counter verification")
	}
	if _, _, cgoActive := readDarwinMachCPUTicks(); !cgoActive {
		t.Skip("CGO_ENABLED=0; skipping cgo NET_RT_IFLIST2 verification")
	}

	lines1, ok1 := readDarwinNetworkLines()
	if !ok1 || len(lines1) == 0 {
		t.Fatalf("expected non-empty active interfaces from readDarwinNetworkLines, got ok=%v lines=%v", ok1, lines1)
	}
	snap1 := parseDarwinTestNetworkLines(t, lines1)
	if _, hasLo0 := snap1["lo0"]; hasLo0 {
		t.Fatalf("expected lo0 to be excluded, got %v", lines1)
	}

	time.Sleep(25 * time.Millisecond)

	lines2, ok2 := readDarwinNetworkLines()
	if !ok2 || len(lines2) == 0 {
		t.Fatalf("expected non-empty second sample from readDarwinNetworkLines, got ok=%v lines=%v", ok2, lines2)
	}
	snap2 := parseDarwinTestNetworkLines(t, lines2)

	shared := 0
	nonZeroTraffic := false
	for name, s1 := range snap1 {
		if s1.rxBytes > 0 || s1.txBytes > 0 || s1.rxPackets > 0 || s1.txPackets > 0 {
			nonZeroTraffic = true
		}
		s2, exists := snap2[name]
		if !exists {
			continue
		}
		shared++
		if s2.rxBytes < s1.rxBytes || s2.txBytes < s1.txBytes ||
			s2.rxPackets < s1.rxPackets || s2.txPackets < s1.txPackets {
			t.Fatalf("expected monotonic 64-bit counters on %s: s1=%+v s2=%+v", name, s1, s2)
		}
	}
	if shared == 0 {
		t.Fatalf("expected overlapping active interfaces across samples, snap1=%v snap2=%v", lines1, lines2)
	}
	if !nonZeroTraffic {
		t.Logf("note: all active interfaces currently report 0 traffic counters: %v", lines1)
	}
}

func TestDarwinConcurrentNetworkAndHIDThermalCollection(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only concurrent cgo collector verification")
	}
	if _, _, cgoActive := readDarwinMachCPUTicks(); !cgoActive {
		t.Skip("CGO_ENABLED=0; skipping concurrent cgo collector verification")
	}

	const workers = 8
	const iters = 6
	errCh := make(chan error, workers*iters*2)

	var wg sync.WaitGroup
	wg.Add(workers)
	for g := 0; g < workers; g++ {
		go func(workerID int) {
			defer wg.Done()
			for i := 0; i < iters; i++ {
				netLines, netOK := readDarwinNetworkLines()
				if !netOK || len(netLines) == 0 {
					errCh <- fmt.Errorf("worker %d iter %d: empty network lines (ok=%v)", workerID, i, netOK)
					return
				}
				for _, nl := range netLines {
					if strings.HasPrefix(nl, "lo") {
						errCh <- fmt.Errorf("worker %d iter %d: unexpected loopback line %q", workerID, i, nl)
						return
					}
				}

				if temps, tempOK := readDarwinTemperatures(); tempOK {
					for _, temp := range temps {
						if temp.ID == "" || temp.Label == "" || temp.Value == "" {
							errCh <- fmt.Errorf("worker %d iter %d: malformed temperature %+v", workerID, i, temp)
							return
						}
					}
				}
			}
		}(g)
	}
	wg.Wait()
	close(errCh)

	for err := range errCh {
		t.Fatal(err)
	}
}

func TestIOSBuildTagsExcludeMacOSCgoAndSelectIOSStubs(t *testing.T) {
	cases := []struct {
		name        string
		goos        string
		goarch      string
		cgoEnabled  bool
		wantGoFile  string
		wantCgoFile string
		forbidFiles []string
		wantZeroCgo bool
	}{
		{
			name:        "ios_arm64_cgo",
			goos:        "ios",
			goarch:      "arm64",
			cgoEnabled:  true,
			wantGoFile:  "metrics_ios.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_nocgo.go", "tun_bypass_darwin.go"},
			wantZeroCgo: true,
		},
		{
			name:        "ios_amd64_sim_cgo",
			goos:        "ios",
			goarch:      "amd64",
			cgoEnabled:  true,
			wantGoFile:  "metrics_ios.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_nocgo.go", "tun_bypass_darwin.go"},
			wantZeroCgo: true,
		},
		{
			name:        "ios_arm64_nocgo",
			goos:        "ios",
			goarch:      "arm64",
			cgoEnabled:  false,
			wantGoFile:  "metrics_ios.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_nocgo.go", "tun_bypass_darwin.go"},
			wantZeroCgo: true,
		},
		{
			name:        "darwin_arm64_cgo",
			goos:        "darwin",
			goarch:      "arm64",
			cgoEnabled:  true,
			wantCgoFile: "metrics_darwin.go",
			forbidFiles: []string{"metrics_ios.go", "metrics_nocgo.go"},
		},
		{
			name:        "darwin_arm64_nocgo",
			goos:        "darwin",
			goarch:      "arm64",
			cgoEnabled:  false,
			wantGoFile:  "metrics_nocgo.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_ios.go"},
			wantZeroCgo: true,
		},
		{
			name:        "linux_amd64_cgo",
			goos:        "linux",
			goarch:      "amd64",
			cgoEnabled:  true,
			wantGoFile:  "metrics_nocgo.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_ios.go"},
			wantZeroCgo: true,
		},
		{
			name:        "windows_amd64_cgo",
			goos:        "windows",
			goarch:      "amd64",
			cgoEnabled:  true,
			wantGoFile:  "metrics_nocgo.go",
			forbidFiles: []string{"metrics_darwin.go", "metrics_ios.go"},
			wantZeroCgo: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			bctx := build.Default
			bctx.GOOS = tc.goos
			bctx.GOARCH = tc.goarch
			bctx.CgoEnabled = tc.cgoEnabled

			pkg, err := bctx.ImportDir(".", 0)
			if err != nil {
				t.Fatalf("ImportDir(%s/%s cgo=%v) failed: %v", tc.goos, tc.goarch, tc.cgoEnabled, err)
			}
			if tc.wantZeroCgo && len(pkg.CgoFiles) != 0 {
				t.Fatalf("expected 0 CgoFiles on %s/%s (cgo=%v), got %v", tc.goos, tc.goarch, tc.cgoEnabled, pkg.CgoFiles)
			}
			if tc.wantGoFile != "" && !slices.Contains(pkg.GoFiles, tc.wantGoFile) {
				t.Fatalf("expected GoFiles to contain %q on %s/%s (cgo=%v), got %v", tc.wantGoFile, tc.goos, tc.goarch, tc.cgoEnabled, pkg.GoFiles)
			}
			if tc.wantCgoFile != "" && !slices.Contains(pkg.CgoFiles, tc.wantCgoFile) {
				t.Fatalf("expected CgoFiles to contain %q on %s/%s (cgo=%v), got %v", tc.wantCgoFile, tc.goos, tc.goarch, tc.cgoEnabled, pkg.CgoFiles)
			}
			for _, forbid := range tc.forbidFiles {
				if slices.Contains(pkg.GoFiles, forbid) || slices.Contains(pkg.CgoFiles, forbid) {
					t.Fatalf("forbidden file %q matched on %s/%s (cgo=%v): GoFiles=%v CgoFiles=%v", forbid, tc.goos, tc.goarch, tc.cgoEnabled, pkg.GoFiles, pkg.CgoFiles)
				}
			}
		})
	}
}
