package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"log"
	"unsafe"

	"sshmon/mesh/mobile"
)

//export SMMobile_Init
func SMMobile_Init(stateDir *C.char) *C.char {
	dir := C.GoString(stateDir)
	if err := mobile.GlobalBridge.Init(dir); err != nil {
		raw, _ := json.Marshal(map[string]any{"ok": false, "error": err.Error()})
		return C.CString(string(raw))
	}
	return C.CString(`{"ok":true}`)
}

//export SMMobile_MeshCall
func SMMobile_MeshCall(reqJSON *C.char) *C.char {
	res := mobile.GlobalBridge.MeshCall(C.GoString(reqJSON))
	return C.CString(res)
}

//export SMConn_Connect
func SMConn_Connect() C.int32_t {
	fd, err := mobile.GlobalBridge.Connect()
	if err != nil {
		log.Printf("SMConn_Connect: %v", err)
		return -1
	}
	return C.int32_t(fd)
}

//export SMMobile_FreeString
func SMMobile_FreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
