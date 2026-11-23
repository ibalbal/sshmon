//go:build darwin && cgo

package netd

/*
#include <mach/mach_init.h>
#include <mach/mach_host.h>
#include <mach/mach_port.h>
#include <mach/processor_info.h>
#include <mach/vm_map.h>
*/
import "C"

import (
	"fmt"
	"unsafe"
)

func readDarwinMachCPUTicks() ([]string, []uint64, bool) {
	var cpuCount C.natural_t
	var cpuInfo C.processor_info_array_t
	var infoCount C.mach_msg_type_number_t

	host := C.mach_host_self()
	kr := C.host_processor_info(host, C.PROCESSOR_CPU_LOAD_INFO, &cpuCount, &cpuInfo, &infoCount)
	C.mach_port_deallocate(C.mach_task_self_, host)
	if kr != C.KERN_SUCCESS {
		return nil, nil, false
	}
	if cpuInfo != nil && infoCount > 0 {
		defer C.vm_deallocate(
			C.mach_task_self_,
			C.vm_address_t(uintptr(unsafe.Pointer(cpuInfo))),
			C.vm_size_t(infoCount)*C.vm_size_t(C.sizeof_integer_t),
		)
	}

	cores := int(cpuCount)
	stride := int(C.CPU_STATE_MAX)
	if cores <= 0 || stride < 4 || cpuInfo == nil || int(infoCount) < cores*stride {
		return nil, nil, false
	}

	raw := unsafe.Slice((*C.integer_t)(unsafe.Pointer(cpuInfo)), int(infoCount))
	var sumUser, sumNice, sumSys, sumIdle uint64
	coreLines := make([]string, 0, cores)

	for i := 0; i < cores; i++ {
		base := i * stride
		u := uint64(uint32(raw[base+int(C.CPU_STATE_USER)]))
		n := uint64(uint32(raw[base+int(C.CPU_STATE_NICE)]))
		s := uint64(uint32(raw[base+int(C.CPU_STATE_SYSTEM)]))
		id := uint64(uint32(raw[base+int(C.CPU_STATE_IDLE)]))

		sumUser += u
		sumNice += n
		sumSys += s
		sumIdle += id

		coreLines = append(coreLines, fmt.Sprintf("cpu%d %d %d %d %d 0 0 0 0", i, u, n, s, id))
	}

	cpuLines := make([]string, 0, cores+1)
	cpuLines = append(cpuLines, fmt.Sprintf("cpu  %d %d %d %d 0 0 0 0", sumUser, sumNice, sumSys, sumIdle))
	cpuLines = append(cpuLines, coreLines...)

	return cpuLines, []uint64{sumUser, sumNice, sumSys, sumIdle}, true
}
