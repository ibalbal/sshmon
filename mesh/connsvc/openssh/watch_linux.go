package openssh

import (
	"encoding/binary"
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

type inotifyControlWatch struct {
	fd         int
	read, done *os.File
}

func watchControlDirectory(path string) (_ controlDirectoryWatch, err error) {
	fd, err := unix.InotifyInit1(unix.IN_CLOEXEC)
	if err != nil {
		return nil, err
	}
	watch := &inotifyControlWatch{fd: fd}
	defer func() {
		if err != nil {
			watch.close()
		}
	}()
	const mask = unix.IN_CREATE | unix.IN_MOVED_TO | unix.IN_DELETE | unix.IN_MOVED_FROM | unix.IN_DELETE_SELF | unix.IN_MOVE_SELF | unix.IN_ONLYDIR
	if _, err = unix.InotifyAddWatch(fd, path, mask); err != nil {
		return nil, err
	}
	watch.read, watch.done, err = os.Pipe()
	if err != nil {
		return nil, err
	}
	return watch, nil
}

func (w *inotifyControlWatch) wait() error {
	poll := []unix.PollFd{{Fd: int32(w.fd), Events: unix.POLLIN}, {Fd: int32(w.read.Fd()), Events: unix.POLLIN}}
	for {
		_, err := unix.Poll(poll, -1)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if poll[1].Revents != 0 {
			return nil
		}
		if poll[0].Revents&unix.POLLIN == 0 {
			return errors.New("OpenSSH control directory watch ended")
		}
		var events [4096]byte
		n, err := unix.Read(w.fd, events[:])
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		for head := 0; head+unix.SizeofInotifyEvent <= n; {
			mask := binary.NativeEndian.Uint32(events[head+4:])
			if mask&(unix.IN_IGNORED|unix.IN_DELETE_SELF|unix.IN_MOVE_SELF) != 0 {
				return errors.New("OpenSSH control directory is unavailable")
			}
			length := binary.NativeEndian.Uint32(events[head+12:])
			head += unix.SizeofInotifyEvent + int(length)
		}
		return nil
	}
}

func (w *inotifyControlWatch) stop() { closeFiles([]*os.File{w.done}) }

func (w *inotifyControlWatch) close() {
	_ = unix.Close(w.fd)
	closeFiles([]*os.File{w.read})
}
