//go:build !windows

package netd

import "syscall"

var (
	testBypassBlockedErr     error = syscall.EACCES
	testBypassUnreachableErr error = syscall.EHOSTUNREACH
	testBypassNetUnreachErr  error = syscall.ENETUNREACH
)
