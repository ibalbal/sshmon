//go:build !windows

package main

import (
	"os"
	"time"
)

func startParentWatchdog(expectedPPID int, stopCh <-chan struct{}, onParentExit func()) {
	if expectedPPID <= 1 {
		return
	}
	go func() {
		ticker := time.NewTicker(1500 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-stopCh:
				return
			case <-ticker.C:
				if os.Getppid() != expectedPPID {
					onParentExit()
					return
				}
			}
		}
	}()
}
