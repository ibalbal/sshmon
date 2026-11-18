package probe

import (
	"context"
	"errors"
	"strings"

	"golang.org/x/sys/unix"
)

// Prompt uses the controlling terminal, never stdout. Hidden inputs are not
// echoed, inherited in environment variables or passed as process arguments.
// Polling permits cancellation while restoring terminal echo on every return.
func Prompt(ctx context.Context, label string, hidden bool) (string, error) {
	fd, err := unix.Open("/dev/tty", unix.O_RDWR|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return "", errors.New("interactive input requires a local terminal")
	}
	defer unix.Close(fd)
	if hidden {
		original, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
		if err != nil {
			return "", errors.New("cannot protect terminal input")
		}
		protected := *original
		protected.Lflag &^= unix.ECHO | unix.ECHONL
		if err := unix.IoctlSetTermios(fd, unix.TIOCSETA, &protected); err != nil {
			return "", errors.New("cannot disable terminal echo")
		}
		defer func() { _ = unix.IoctlSetTermios(fd, unix.TIOCSETAF, original); _, _ = unix.Write(fd, []byte("\n")) }()
	}
	if _, err := unix.Write(fd, []byte(label)); err != nil {
		return "", errors.New("cannot display input prompt")
	}
	input := make([]byte, 0, 256)
	defer func() { clear(input) }()
	scratch := make([]byte, 512)
	defer clear(scratch)
	for {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		descriptors := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
		n, err := unix.Poll(descriptors, 100)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return "", errors.New("terminal input failed")
		}
		if n == 0 {
			continue
		}
		n, err = unix.Read(fd, scratch)
		if err == unix.EAGAIN || err == unix.EINTR {
			continue
		}
		if err != nil || n == 0 {
			return "", errors.New("terminal input closed")
		}
		for _, b := range scratch[:n] {
			if b == '\n' {
				return strings.TrimSuffix(string(input), "\r"), nil
			}
			input = append(input, b)
			if len(input) > 4096 {
				return "", errors.New("input exceeds 4096 bytes")
			}
		}
	}
}
