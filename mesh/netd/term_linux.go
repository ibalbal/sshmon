//go:build linux

package netd

import (
	"os"
	"syscall"
	"unsafe"
)

const (
	ioctlTCGETS = 0x5401
	ioctlTCSETS = 0x5402
)

func makeTerminalRaw(f *os.File) (func(), error) {
	if f == nil {
		return func() {}, nil
	}
	fd := f.Fd()
	var orig syscall.Termios
	if _, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, fd, ioctlTCGETS, uintptr(unsafe.Pointer(&orig)), 0, 0, 0); errno != 0 {
		return nil, errno
	}
	raw := orig
	raw.Iflag &^= syscall.IGNBRK | syscall.BRKINT | syscall.PARMRK | syscall.ISTRIP | syscall.INLCR | syscall.IGNCR | syscall.ICRNL | syscall.IXON
	raw.Oflag &^= syscall.OPOST
	raw.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON | syscall.ISIG | syscall.IEXTEN
	raw.Cflag &^= syscall.CSIZE | syscall.PARENB
	raw.Cflag |= syscall.CS8
	raw.Cc[syscall.VMIN] = 1
	raw.Cc[syscall.VTIME] = 0

	if _, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, fd, ioctlTCSETS, uintptr(unsafe.Pointer(&raw)), 0, 0, 0); errno != 0 {
		return nil, errno
	}
	return func() {
		_, _, _ = syscall.Syscall6(syscall.SYS_IOCTL, fd, ioctlTCSETS, uintptr(unsafe.Pointer(&orig)), 0, 0, 0)
	}, nil
}
