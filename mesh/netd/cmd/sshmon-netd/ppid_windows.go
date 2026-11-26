//go:build windows

package main

import (
	"errors"

	"golang.org/x/sys/windows"
)

func startParentWatchdog(expectedPPID int, stopCh <-chan struct{}, onParentExit func()) {
	if expectedPPID <= 0 {
		return
	}
	procHandle, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(expectedPPID))
	if err != nil {
		// ERROR_INVALID_PARAMETER means the target PID no longer exists (parent already exited).
		if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
			go onParentExit()
		}
		return
	}

	stopEvent, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		// Fallback to direct WaitForSingleObject if event creation fails.
		go func() {
			defer windows.CloseHandle(procHandle)
			if event, werr := windows.WaitForSingleObject(procHandle, windows.INFINITE); werr == nil && event == windows.WAIT_OBJECT_0 {
				onParentExit()
			}
		}()
		return
	}

	go func() {
		<-stopCh
		_ = windows.SetEvent(stopEvent)
	}()

	go func() {
		defer windows.CloseHandle(procHandle)
		defer windows.CloseHandle(stopEvent)
		handles := []windows.Handle{procHandle, stopEvent}
		event, werr := windows.WaitForMultipleObjects(handles, false, windows.INFINITE)
		if werr == nil && event == windows.WAIT_OBJECT_0 {
			onParentExit()
		}
	}()
}
