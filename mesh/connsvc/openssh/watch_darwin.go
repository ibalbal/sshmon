//go:build !ios

package openssh

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

type kqueueControlWatch struct {
	kq, dir    int
	read, done *os.File
}

func watchControlDirectory(path string) (_ controlDirectoryWatch, err error) {
	dir, err := unix.Open(path, unix.O_EVTONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	kq, err := unix.Kqueue()
	if err != nil {
		_ = unix.Close(dir)
		return nil, err
	}
	unix.CloseOnExec(kq)
	watch := &kqueueControlWatch{kq: kq, dir: dir}
	defer func() {
		if err != nil {
			watch.stop()
			watch.close()
		}
	}()
	watch.read, watch.done, err = os.Pipe()
	if err != nil {
		return nil, err
	}
	changes := []unix.Kevent_t{
		{Ident: uint64(dir), Filter: unix.EVFILT_VNODE, Flags: unix.EV_ADD | unix.EV_CLEAR,
			Fflags: unix.NOTE_WRITE | unix.NOTE_DELETE | unix.NOTE_RENAME | unix.NOTE_REVOKE},
		{Ident: uint64(watch.read.Fd()), Filter: unix.EVFILT_READ, Flags: unix.EV_ADD},
	}
	if _, err = unix.Kevent(kq, changes, nil, nil); err != nil {
		return nil, err
	}
	return watch, nil
}

func (w *kqueueControlWatch) wait() error {
	var event [1]unix.Kevent_t
	for {
		_, err := unix.Kevent(w.kq, nil, event[:], nil)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if event[0].Filter == unix.EVFILT_VNODE && event[0].Fflags&(unix.NOTE_DELETE|unix.NOTE_RENAME|unix.NOTE_REVOKE) != 0 {
			return errors.New("OpenSSH control directory is unavailable")
		}
		return nil
	}
}

func (w *kqueueControlWatch) stop() { closeFiles([]*os.File{w.done}) }

func (w *kqueueControlWatch) close() {
	_ = unix.Close(w.kq)
	_ = unix.Close(w.dir)
	closeFiles([]*os.File{w.read})
}
