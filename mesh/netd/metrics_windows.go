//go:build windows

package netd

import (
	"fmt"
	"math"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"
	"unsafe"

	"sshmon/mesh/conn/bypass"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

var (
	modKernel32Metrics       = windows.NewLazySystemDLL("kernel32.dll")
	modNtdllMetrics          = windows.NewLazySystemDLL("ntdll.dll")
	modIphlpapiMetrics       = windows.NewLazySystemDLL("iphlpapi.dll")
	procGetTickCount64       = modKernel32Metrics.NewProc("GetTickCount64")
	procGlobalMemoryStatusEx = modKernel32Metrics.NewProc("GlobalMemoryStatusEx")
	procGetSystemTimes       = modKernel32Metrics.NewProc("GetSystemTimes")
	procGetLogicalDriveStrW  = modKernel32Metrics.NewProc("GetLogicalDriveStringsW")
	procK32GetProcMemInfo    = modKernel32Metrics.NewProc("K32GetProcessMemoryInfo")
	procNtQuerySystemInfo    = modNtdllMetrics.NewProc("NtQuerySystemInformation")
	procGetIfTable2          = modIphlpapiMetrics.NewProc("GetIfTable2")
	procFreeMibTable         = modIphlpapiMetrics.NewProc("FreeMibTable")
)

const (
	systemProcessorPerformanceInformation = 8
	statusInfoLengthMismatch              = 0xC0000004

	ifOperStatusUp         = 1
	ifTypeSoftwareLoopback = 24
	ifTypeTunnel           = 131
	ifFlagFilterInterface  = 0x02

	ioctlDiskPerformance = 0x00070020
)

type winProcKey struct {
	pid          uint32
	creationTime uint64
}

type windowsMetricsState struct {
	hasPrevSysCPU bool
	prevIdle      uint64
	prevKernel    uint64
	prevUser      uint64

	prevProcSampleAt time.Time
	prevProcTimes    map[winProcKey]uint64
}

type systemProcessorPerformanceInfo struct {
	IdleTime       int64
	KernelTime     int64
	UserTime       int64
	DpcTime        int64
	InterruptTime  int64
	InterruptCount uint32
	_              uint32
}

type memoryStatusEx struct {
	Length               uint32
	MemoryLoad           uint32
	TotalPhys            uint64
	AvailPhys            uint64
	TotalPageFile        uint64
	AvailPageFile        uint64
	TotalVirtual         uint64
	AvailVirtual         uint64
	AvailExtendedVirtual uint64
}

// mibIfRow2 matches Windows SDK MIB_IF_ROW2 (1352 bytes).
type mibIfRow2 struct {
	InterfaceLuid               uint64
	InterfaceIndex              uint32
	InterfaceGuid               windows.GUID
	Alias                       [257]uint16
	Description                 [257]uint16
	PhysicalAddressLength       uint32
	PhysicalAddress             [32]byte
	PermanentPhysicalAddress    [32]byte
	Mtu                         uint32
	Type                        uint32
	TunnelType                  int32
	MediaType                   int32
	PhysicalMediumType          int32
	AccessType                  int32
	DirectionType               int32
	InterfaceAndOperStatusFlags byte
	_                           [3]byte
	OperStatus                  int32
	AdminStatus                 int32
	MediaConnectState           int32
	NetworkGuid                 windows.GUID
	ConnectionType              int32
	_                           uint32
	TransmitLinkSpeed           uint64
	ReceiveLinkSpeed            uint64
	InOctets                    uint64
	InUcastPkts                 uint64
	InNUcastPkts                uint64
	InDiscards                  uint64
	InErrors                    uint64
	InUnknownProtos             uint64
	InUcastOctets               uint64
	InMulticastOctets           uint64
	InBroadcastOctets           uint64
	OutOctets                   uint64
	OutUcastPkts                uint64
	OutNUcastPkts               uint64
	OutDiscards                 uint64
	OutErrors                   uint64
	OutUcastOctets              uint64
	OutMulticastOctets          uint64
	OutBroadcastOctets          uint64
	OutQLen                     uint64
}

type mibIfTable2 struct {
	NumEntries uint32
	_          uint32
	Table      [1]mibIfRow2
}

// diskPerformance matches Windows SDK DISK_PERFORMANCE (88 bytes).
type diskPerformance struct {
	BytesRead           int64
	BytesWritten        int64
	ReadTime            int64
	WriteTime           int64
	IdleTime            int64
	ReadCount           uint32
	WriteCount          uint32
	QueueDepth          uint32
	SplitCount          uint32
	QueryTime           int64
	StorageDeviceNumber uint32
	StorageManagerName  [8]uint16
	_                   uint32
}

type processMemoryCounters struct {
	CB                         uint32
	PageFaultCount             uint32
	PeakWorkingSetSize         uintptr
	WorkingSetSize             uintptr
	QuotaPeakPagedPoolUsage    uintptr
	QuotaPagedPoolUsage        uintptr
	QuotaPeakNonPagedPoolUsage uintptr
	QuotaNonPagedPoolUsage     uintptr
	PagefileUsage              uintptr
	PeakPagefileUsage          uintptr
}

func initWindowsMetricsCollector(c *metricsCollector, now time.Time) {
	c.winState = &windowsMetricsState{
		prevProcTimes: make(map[winProcKey]uint64),
	}

	ver := windows.RtlGetVersion()
	if ver != nil && ver.MajorVersion > 0 {
		c.kernel = fmt.Sprintf("%d.%d.%d", ver.MajorVersion, ver.MinorVersion, ver.BuildNumber)
		c.operatingSystem = formatWindowsOSName(ver)
	} else {
		c.kernel = "10.0"
		c.operatingSystem = "Windows"
	}

	tickMs := getWindowsTickCount64()
	if tickMs > 0 {
		c.baseUptime = float64(tickMs) / 1000.0
		c.bootEpoch = now.Unix() - int64(tickMs/1000)
		if c.bootEpoch <= 0 {
			c.bootEpoch = now.Unix()
		}
	}
	c.bootID = strconv.FormatInt(c.bootEpoch, 10)

	// Capture initial GetSystemTimes baseline so the very first basic frame can compute a real delta.
	if idle, kernel, user, ok := readWindowsSystemTimes(); ok {
		c.winState.hasPrevSysCPU = true
		c.winState.prevIdle = idle
		c.winState.prevKernel = kernel
		c.winState.prevUser = user
	}
}

func formatWindowsOSName(ver *windows.OsVersionInfoEx) string {
	var productName, displayVersion, releaseID string
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SOFTWARE\Microsoft\Windows NT\CurrentVersion`, registry.QUERY_VALUE); err == nil {
		productName, _, _ = k.GetStringValue("ProductName")
		displayVersion, _, _ = k.GetStringValue("DisplayVersion")
		releaseID, _, _ = k.GetStringValue("ReleaseId")
		_ = k.Close()
	}

	verTag := strings.TrimSpace(displayVersion)
	if verTag == "" {
		verTag = strings.TrimSpace(releaseID)
	}

	isServer := ver.ProductType != 1 || strings.Contains(strings.ToLower(productName), "server")
	var base string
	switch {
	case isServer && strings.TrimSpace(productName) != "":
		base = strings.TrimSpace(productName)
	case ver.MajorVersion == 10 && ver.BuildNumber >= 22000:
		base = "Windows 11"
	case ver.MajorVersion == 10:
		base = "Windows 10"
	case strings.TrimSpace(productName) != "":
		base = strings.TrimSpace(productName)
	default:
		base = fmt.Sprintf("Windows %d.%d", ver.MajorVersion, ver.MinorVersion)
	}

	if verTag != "" && !strings.Contains(base, verTag) {
		return sanitizeSingleLine(fmt.Sprintf("%s %s (Build %d)", base, verTag, ver.BuildNumber))
	}
	if ver.BuildNumber > 0 {
		return sanitizeSingleLine(fmt.Sprintf("%s (Build %d)", base, ver.BuildNumber))
	}
	return sanitizeSingleLine(base)
}

func getWindowsTickCount64() uint64 {
	r1, r2, _ := procGetTickCount64.Call()
	if unsafe.Sizeof(uintptr(0)) == 4 {
		return uint64(uint32(r1)) | (uint64(uint32(r2)) << 32)
	}
	return uint64(r1)
}

func filetimeToUint64(ft windows.Filetime) uint64 {
	return (uint64(ft.HighDateTime) << 32) | uint64(ft.LowDateTime)
}

func readWindowsSystemTimes() (idle, kernel, user uint64, ok bool) {
	var idleFT, kernelFT, userFT windows.Filetime
	r1, _, _ := procGetSystemTimes.Call(
		uintptr(unsafe.Pointer(&idleFT)),
		uintptr(unsafe.Pointer(&kernelFT)),
		uintptr(unsafe.Pointer(&userFT)),
	)
	if r1 == 0 {
		return 0, 0, 0, false
	}
	return filetimeToUint64(idleFT), filetimeToUint64(kernelFT), filetimeToUint64(userFT), true
}

func readWindowsPerCoreCPULines() ([]string, bool) {
	count := runtime.NumCPU()
	if count < 1 {
		count = 1
	}
	elemSize := unsafe.Sizeof(systemProcessorPerformanceInfo{})
	for attempt := 0; attempt < 2; attempt++ {
		buf := make([]systemProcessorPerformanceInfo, count)
		var retLen uint32
		st, _, _ := procNtQuerySystemInfo.Call(
			uintptr(systemProcessorPerformanceInformation),
			uintptr(unsafe.Pointer(&buf[0])),
			uintptr(len(buf))*elemSize,
			uintptr(unsafe.Pointer(&retLen)),
		)
		if uint32(st) == statusInfoLengthMismatch && retLen >= uint32(elemSize) {
			count = int(uintptr(retLen) / elemSize)
			continue
		}
		if st != 0 {
			return nil, false
		}
		n := int(uintptr(retLen) / elemSize)
		if n <= 0 {
			n = len(buf)
		}
		if n > len(buf) {
			n = len(buf)
		}

		// Convert 100ns ticks to 0.1ms (divide by 1000) for high precision without overflow.
		const scale uint64 = 1000
		var sumUser, sumSys, sumIdle, sumIrq, sumSoftirq uint64
		coreLines := make([]string, 0, n)
		for i := 0; i < n; i++ {
			info := buf[i]
			idleRaw := uint64(max(0, info.IdleTime))
			kernelRaw := uint64(max(0, info.KernelTime))
			userRaw := uint64(max(0, info.UserTime))
			irqRaw := uint64(max(0, info.InterruptTime))
			dpcRaw := uint64(max(0, info.DpcTime))

			// Windows KernelTime includes IdleTime, InterruptTime, and DpcTime.
			var sysRaw uint64
			if kernelRaw >= idleRaw {
				busyKernel := kernelRaw - idleRaw
				if busyKernel >= irqRaw+dpcRaw {
					sysRaw = busyKernel - irqRaw - dpcRaw
				} else {
					sysRaw = busyKernel
					irqRaw = 0
					dpcRaw = 0
				}
			} else {
				irqRaw = 0
				dpcRaw = 0
			}

			u := userRaw / scale
			s := sysRaw / scale
			id := idleRaw / scale
			iq := irqRaw / scale
			si := dpcRaw / scale

			sumUser += u
			sumSys += s
			sumIdle += id
			sumIrq += iq
			sumSoftirq += si

			coreLines = append(coreLines, fmt.Sprintf("cpu%d %d 0 %d %d 0 %d %d 0", i, u, s, id, iq, si))
		}

		lines := make([]string, 0, n+1)
		lines = append(lines, fmt.Sprintf("cpu  %d 0 %d %d 0 %d %d 0", sumUser, sumSys, sumIdle, sumIrq, sumSoftirq))
		lines = append(lines, coreLines...)
		return lines, true
	}
	return nil, false
}

func (c *metricsCollector) populateWindowsBasic(frame *SM2RawFrame) {
	if c.winState == nil {
		c.winState = &windowsMetricsState{prevProcTimes: make(map[winProcKey]uint64)}
	}

	// 1. CPU per-core & overall lines via NtQuerySystemInformation + overall percent via GetSystemTimes
	if cpuLines, ok := readWindowsPerCoreCPULines(); ok {
		frame.CPU = cpuLines
	}
	if idle, kernel, user, ok := readWindowsSystemTimes(); ok {
		pct := 0.0
		if c.winState.hasPrevSysCPU &&
			idle >= c.winState.prevIdle &&
			kernel >= c.winState.prevKernel &&
			user >= c.winState.prevUser {
			dIdle := idle - c.winState.prevIdle
			dKernel := kernel - c.winState.prevKernel
			dUser := user - c.winState.prevUser
			dTotal := dKernel + dUser
			if dTotal > 0 && dTotal >= dIdle {
				pct = clampPercent(float64(dTotal-dIdle) / float64(dTotal) * 100.0)
			}
		} else if len(frame.CPU) == 0 {
			const scale uint64 = 1000
			sys := uint64(0)
			if kernel >= idle {
				sys = kernel - idle
			}
			frame.CPU = []string{fmt.Sprintf("cpu  %d 0 %d %d 0 0 0 0", user/scale, sys/scale, idle/scale)}
		}
		c.winState.hasPrevSysCPU = true
		c.winState.prevIdle = idle
		c.winState.prevKernel = kernel
		c.winState.prevUser = user
		frame.CPUPercent = &pct
	}
	if frame.CPUPercent == nil {
		zero := 0.0
		frame.CPUPercent = &zero
	}

	frame.Load = "0.00 0.00 0.00"

	// 2. Physical memory & pagefile via GlobalMemoryStatusEx
	frame.Memory = collectWindowsMemoryLines()

	// 3. Network interface counters via iphlpapi.dll GetIfTable2
	frame.Network = collectWindowsNetworkLines()

	// 4. Disk I/O counters via DeviceIoControl(IOCTL_DISK_PERFORMANCE)
	frame.Diskstats = collectWindowsDiskstatsLines()
}

func collectWindowsMemoryLines() []string {
	var ms memoryStatusEx
	ms.Length = uint32(unsafe.Sizeof(ms))
	r1, _, _ := procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&ms)))
	if r1 == 0 || ms.TotalPhys == 0 {
		return fallbackMemoryLines()
	}

	totalKB := ms.TotalPhys / 1024
	availKB := ms.AvailPhys / 1024
	if availKB > totalKB {
		availKB = totalKB
	}

	// On Windows, TotalPageFile is commit limit (RAM + pagefile).
	var swapTotalBytes, swapFreeBytes uint64
	if ms.TotalPageFile > ms.TotalPhys {
		swapTotalBytes = ms.TotalPageFile - ms.TotalPhys
		commitUsed := uint64(0)
		if ms.TotalPageFile > ms.AvailPageFile {
			commitUsed = ms.TotalPageFile - ms.AvailPageFile
		}
		physUsed := ms.TotalPhys - ms.AvailPhys
		swapUsed := uint64(0)
		if commitUsed > physUsed {
			swapUsed = commitUsed - physUsed
		}
		if swapUsed > swapTotalBytes {
			swapUsed = swapTotalBytes
		}
		swapFreeBytes = swapTotalBytes - swapUsed
	}

	return []string{
		fmt.Sprintf("MemTotal: %d kB", totalKB),
		fmt.Sprintf("MemAvailable: %d kB", availKB),
		fmt.Sprintf("SwapTotal: %d kB", swapTotalBytes/1024),
		fmt.Sprintf("SwapFree: %d kB", swapFreeBytes/1024),
	}
}

func collectWindowsNetworkLines() []string {
	var tblPtr *mibIfTable2
	r1, _, _ := procGetIfTable2.Call(uintptr(unsafe.Pointer(&tblPtr)))
	if r1 != 0 || tblPtr == nil {
		return nil
	}
	defer procFreeMibTable.Call(uintptr(unsafe.Pointer(tblPtr)))

	n := int(tblPtr.NumEntries)
	if n <= 0 {
		return nil
	}
	rows := unsafe.Slice(&tblPtr.Table[0], n)
	seen := make(map[string]bool)
	var out []string
	for i := range rows {
		row := &rows[i]
		if row.OperStatus != ifOperStatusUp {
			continue
		}
		if row.Type == ifTypeSoftwareLoopback || row.Type == ifTypeTunnel {
			continue
		}
		// Skip WFP / QoS / lightweight filter pseudo-interfaces that duplicate physical NIC counters.
		if row.InterfaceAndOperStatusFlags&ifFlagFilterInterface != 0 {
			continue
		}
		alias := strings.TrimSpace(windows.UTF16ToString(row.Alias[:]))
		desc := strings.TrimSpace(windows.UTF16ToString(row.Description[:]))
		if alias == "" {
			continue
		}
		if bypass.IsVirtualInterfaceName(alias) || bypass.IsVirtualInterfaceName(desc) {
			continue
		}
		name := sanitizeInterfaceToken(alias)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true

		rxBytes := row.InOctets
		rxPkts := row.InUcastPkts + row.InNUcastPkts
		rxErrs := row.InErrors
		rxDrops := row.InDiscards
		txBytes := row.OutOctets
		txPkts := row.OutUcastPkts + row.OutNUcastPkts
		txErrs := row.OutErrors
		txDrops := row.OutDiscards

		out = append(out, fmt.Sprintf("%s: %d %d %d %d 0 0 0 0 %d %d %d %d 0 0 0 0",
			name, rxBytes, rxPkts, rxErrs, rxDrops, txBytes, txPkts, txErrs, txDrops))
	}
	return out
}

func queryDiskPerformance(devicePath string) (diskPerformance, bool) {
	pathPtr, err := windows.UTF16PtrFromString(devicePath)
	if err != nil {
		return diskPerformance{}, false
	}
	// dwDesiredAccess = 0 allows querying IOCTL_DISK_PERFORMANCE without Administrator privileges.
	h, err := windows.CreateFile(
		pathPtr,
		0,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE,
		nil,
		windows.OPEN_EXISTING,
		0,
		0,
	)
	if err != nil || h == windows.InvalidHandle {
		return diskPerformance{}, false
	}
	defer windows.CloseHandle(h)

	var dp diskPerformance
	var bytesReturned uint32
	err = windows.DeviceIoControl(
		h,
		ioctlDiskPerformance,
		nil,
		0,
		(*byte)(unsafe.Pointer(&dp)),
		uint32(unsafe.Sizeof(dp)),
		&bytesReturned,
		nil,
	)
	if err != nil || bytesReturned < 64 {
		return diskPerformance{}, false
	}
	return dp, true
}

func collectWindowsDiskstatsLines() []string {
	var out []string

	// Prefer physical whole-disk counters (\\.\PhysicalDrive0..15) so partitions don't double-count.
	for idx := 0; idx < 16; idx++ {
		dp, ok := queryDiskPerformance(fmt.Sprintf(`\\.\PhysicalDrive%d`, idx))
		if !ok {
			continue
		}
		out = append(out, formatWindowsDiskstatsLine(idx, fmt.Sprintf("disk%d", idx), dp))
	}
	if len(out) > 0 {
		return out
	}

	// Fallback: query fixed logical volumes (\\.\C:, \\.\D:, ...) if PhysicalDrive handles are restricted.
	roots := listFixedWindowsDriveRoots()
	for idx, root := range roots {
		letter := strings.TrimRight(root, `\`)
		dp, ok := queryDiskPerformance(`\\.\` + letter)
		if !ok {
			continue
		}
		out = append(out, formatWindowsDiskstatsLine(idx, letter, dp))
	}
	return out
}

func formatWindowsDiskstatsLine(minor int, name string, dp diskPerformance) string {
	readBytes := uint64(max(0, dp.BytesRead))
	writeBytes := uint64(max(0, dp.BytesWritten))
	sectorsRead := readBytes / 512
	sectorsWrite := writeBytes / 512
	readMs := uint64(max(0, dp.ReadTime)) / 10000
	writeMs := uint64(max(0, dp.WriteTime)) / 10000
	return fmt.Sprintf("8 %d %s %d 0 %d %d %d 0 %d %d 0 0 0",
		minor, name, dp.ReadCount, sectorsRead, readMs, dp.WriteCount, sectorsWrite, writeMs)
}

func listFixedWindowsDriveRoots() []string {
	buf := make([]uint16, 256)
	r1, _, _ := procGetLogicalDriveStrW.Call(
		uintptr(len(buf)-1),
		uintptr(unsafe.Pointer(&buf[0])),
	)
	n := int(r1)
	if n <= 0 {
		return nil
	}
	if n >= len(buf) {
		buf = make([]uint16, n+2)
		r1, _, _ = procGetLogicalDriveStrW.Call(
			uintptr(len(buf)-1),
			uintptr(unsafe.Pointer(&buf[0])),
		)
		n = int(r1)
		if n <= 0 || n >= len(buf) {
			return nil
		}
	}

	var roots []string
	start := 0
	for i := 0; i < n; i++ {
		if buf[i] == 0 {
			if i > start {
				root := windows.UTF16ToString(buf[start:i])
				if rootPtr, err := windows.UTF16PtrFromString(root); err == nil {
					if windows.GetDriveType(rootPtr) == windows.DRIVE_FIXED {
						roots = append(roots, root)
					}
				}
			}
			start = i + 1
		}
	}
	sort.Strings(roots)
	return roots
}

func collectWindowsVolumeLines() []string {
	roots := listFixedWindowsDriveRoots()
	if len(roots) == 0 {
		return nil
	}
	out := make([]string, 0, len(roots))
	for _, root := range roots {
		rootPtr, err := windows.UTF16PtrFromString(root)
		if err != nil {
			continue
		}
		var freeAvail, totalBytes, totalFree uint64
		if err := windows.GetDiskFreeSpaceEx(rootPtr, &freeAvail, &totalBytes, &totalFree); err != nil || totalBytes == 0 {
			continue
		}
		totalKB := totalBytes / 1024
		availKB := freeAvail / 1024
		usedBytes := uint64(0)
		if totalBytes > totalFree {
			usedBytes = totalBytes - totalFree
		}
		usedKB := usedBytes / 1024
		if usedKB > totalKB {
			usedKB = totalKB
		}
		pct := int(math.Round(float64(usedKB) / float64(totalKB) * 100.0))
		if pct < 0 {
			pct = 0
		} else if pct > 100 {
			pct = 100
		}
		fsName := strings.TrimRight(root, `\`)
		out = append(out, fmt.Sprintf("%s %d %d %d %d%% %s", fsName, totalKB, usedKB, availKB, pct, root))
	}
	return out
}

func (c *metricsCollector) collectWindowsProcessesFrame(seq int64, uptime float64) SM2RawFrame {
	if c.winState == nil {
		c.winState = &windowsMetricsState{prevProcTimes: make(map[winProcKey]uint64)}
	}
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil || snap == windows.InvalidHandle {
		return SM2RawFrame{
			Kind:     "processes",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "unavailable",
			Message:  "无法读取进程列表",
		}
	}
	defer windows.CloseHandle(snap)

	var pe windows.ProcessEntry32
	pe.Size = uint32(unsafe.Sizeof(pe))
	if err := windows.Process32First(snap, &pe); err != nil {
		return SM2RawFrame{
			Kind:     "processes",
			Sequence: seq,
			Uptime:   uptime,
			BootID:   c.bootID,
			State:    "unavailable",
			Message:  "无法读取进程列表",
		}
	}

	now := time.Now()
	var dtWall100ns float64
	if !c.winState.prevProcSampleAt.IsZero() {
		dt := now.Sub(c.winState.prevProcSampleAt)
		if dt > 0 {
			dtWall100ns = float64(dt.Nanoseconds()) / 100.0
		}
	}
	maxCPU := float64(max(1, c.coreCount)) * 100.0
	nextTimes := make(map[winProcKey]uint64, 128)
	var procs []DirectProcess

	for {
		pid := pe.ProcessID
		if pid > 0 {
			name := sanitizeSingleLine(windows.UTF16ToString(pe.ExeFile[:]))
			if name != "" {
				var cpuPct float64
				var rssKB uint64
				if h, herr := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid); herr == nil {
					var createFT, exitFT, kernelFT, userFT windows.Filetime
					if windows.GetProcessTimes(h, &createFT, &exitFT, &kernelFT, &userFT) == nil {
						totalCPU := filetimeToUint64(kernelFT) + filetimeToUint64(userFT)
						key := winProcKey{pid: pid, creationTime: filetimeToUint64(createFT)}
						nextTimes[key] = totalCPU
						if dtWall100ns > 0 {
							if prevCPU, ok := c.winState.prevProcTimes[key]; ok && totalCPU >= prevCPU {
								// Express CPU% using Unix `ps -axo %cpu` semantics (100% = 1 full core)
								// because LinuxMetricsProcessor divides DirectProcess.CPUPercent by coreCount.
								cpuPct = float64(totalCPU-prevCPU) / dtWall100ns * 100.0
								if cpuPct < 0 {
									cpuPct = 0
								} else if cpuPct > maxCPU {
									cpuPct = maxCPU
								}
							}
						}
					}

					var pmc processMemoryCounters
					pmc.CB = uint32(unsafe.Sizeof(pmc))
					if r1, _, _ := procK32GetProcMemInfo.Call(
						uintptr(h),
						uintptr(unsafe.Pointer(&pmc)),
						uintptr(pmc.CB),
					); r1 != 0 {
						rssKB = uint64(pmc.WorkingSetSize) / 1024
					}
					_ = windows.CloseHandle(h)
				}

				state := "S"
				if cpuPct > 0.05 {
					state = "R"
				}
				procs = append(procs, DirectProcess{
					PID:          int(pid),
					Name:         name,
					State:        state,
					CPUPercent:   math.Round(cpuPct*10.0) / 10.0,
					RSSKilobytes: rssKB,
				})
			}
		}

		pe.Size = uint32(unsafe.Sizeof(pe))
		if err := windows.Process32Next(snap, &pe); err != nil {
			break
		}
	}

	c.winState.prevProcSampleAt = now
	c.winState.prevProcTimes = nextTimes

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

	return SM2RawFrame{
		Kind:            "processes",
		Sequence:        seq,
		Uptime:          uptime,
		BootID:          c.bootID,
		State:           "available",
		DirectProcesses: procs,
	}
}
