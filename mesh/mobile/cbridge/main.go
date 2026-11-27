package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"os/signal"
	"syscall"
	"unsafe"

	"sshmon/mesh/mobile"
)

func init() {
	signal.Ignore(syscall.SIGPIPE)
}

func makeCString(s string) *C.char {
	return C.CString(s)
}

//export SMMobile_Init
func SMMobile_Init(stateDir *C.char) *C.char {
	dir := C.GoString(stateDir)
	if err := mobile.GlobalBridge.Init(dir); err != nil {
		raw, _ := json.Marshal(map[string]any{"ok": false, "error": err.Error()})
		return makeCString(string(raw))
	}
	return makeCString(`{"ok":true}`)
}

//export SMMobile_MeshCall
func SMMobile_MeshCall(reqJSON *C.char) *C.char {
	res := mobile.GlobalBridge.MeshCall(C.GoString(reqJSON))
	return makeCString(res)
}

//export SMMobile_RespondPrompt
func SMMobile_RespondPrompt(promptID *C.char, approved C.int32_t) C.int32_t {
	if mobile.GlobalBridge.RespondPrompt(C.GoString(promptID), approved != 0) {
		return 1
	}
	return 0
}

//export SMMobile_StartCollector
func SMMobile_StartCollector(reqJSON *C.char) C.int64_t {
	id := mobile.GlobalBridge.StartCollector(C.GoString(reqJSON))
	return C.int64_t(id)
}

//export SMMobile_PollCollector
func SMMobile_PollCollector(handle C.int64_t, timeoutMs C.int32_t) *C.char {
	res := mobile.GlobalBridge.PollCollector(int64(handle), int(timeoutMs))
	return makeCString(res)
}

//export SMMobile_SetCollectorDetail
func SMMobile_SetCollectorDetail(handle C.int64_t, detailActive C.int32_t) C.int32_t {
	if mobile.GlobalBridge.SetCollectorDetail(int64(handle), detailActive != 0) {
		return 1
	}
	return 0
}

//export SMMobile_StopCollector
func SMMobile_StopCollector(handle C.int64_t) {
	mobile.GlobalBridge.StopCollector(int64(handle))
}

//export SMMobile_ExecScript
func SMMobile_ExecScript(reqJSON *C.char) *C.char {
	res := mobile.GlobalBridge.ExecScript(C.GoString(reqJSON))
	return makeCString(res)
}

//export SMMobile_OpenSFTPFD
func SMMobile_OpenSFTPFD(reqJSON *C.char, outErrJSON **C.char) C.int32_t {
	if outErrJSON != nil {
		*outErrJSON = nil
	}
	fd, err := mobile.GlobalBridge.OpenSFTPFD(C.GoString(reqJSON))
	if err != nil {
		if outErrJSON != nil {
			raw, _ := json.Marshal(map[string]string{"error": err.Error()})
			*outErrJSON = makeCString(string(raw))
		}
		return -1
	}
	return C.int32_t(fd)
}

//export SMMobile_OpenTerminal
func SMMobile_OpenTerminal(reqJSON *C.char) C.int64_t {
	id := mobile.GlobalBridge.OpenTerminal(C.GoString(reqJSON))
	return C.int64_t(id)
}

//export SMMobile_ReadTerminal
func SMMobile_ReadTerminal(
	handle C.int64_t,
	timeoutMs C.int32_t,
	outBytes **C.uint8_t,
	outLen *C.int32_t,
	outMetaJSON **C.char,
) C.int32_t {
	if outBytes != nil {
		*outBytes = nil
	}
	if outLen != nil {
		*outLen = 0
	}
	if outMetaJSON != nil {
		*outMetaJSON = nil
	}

	kind, data, meta := mobile.GlobalBridge.ReadTerminal(int64(handle), int(timeoutMs))
	switch kind {
	case 1:
		if len(data) > 0 && outBytes != nil && outLen != nil {
			cbuf := C.CBytes(data)
			*outBytes = (*C.uint8_t)(cbuf)
			*outLen = C.int32_t(len(data))
		}
		return 1
	case 2:
		if outMetaJSON != nil {
			*outMetaJSON = C.CString(meta)
		}
		return 2
	default:
		return 0
	}
}

//export SMMobile_WriteTerminal
func SMMobile_WriteTerminal(handle C.int64_t, data *C.uint8_t, length C.int32_t) C.int32_t {
	if data == nil || length <= 0 {
		return 0
	}
	slice := C.GoBytes(unsafe.Pointer(data), C.int(length))
	if err := mobile.GlobalBridge.WriteTerminal(int64(handle), slice); err != nil {
		return -1
	}
	return length
}

//export SMMobile_ResizeTerminal
func SMMobile_ResizeTerminal(handle C.int64_t, cols C.int32_t, rows C.int32_t) C.int32_t {
	if err := mobile.GlobalBridge.ResizeTerminal(int64(handle), int(cols), int(rows)); err != nil {
		return -1
	}
	return 0
}

//export SMMobile_CloseTerminal
func SMMobile_CloseTerminal(handle C.int64_t) {
	mobile.GlobalBridge.CloseTerminal(int64(handle))
}

//export SMMobile_FreeString
func SMMobile_FreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

//export SMMobile_FreeBytes
func SMMobile_FreeBytes(ptr unsafe.Pointer) {
	if ptr != nil {
		C.free(ptr)
	}
}

func main() {}
