package mobile

import (
	"net"
	"sync"
)

// An unbuffered handoff gives each server connection a single owner. A failed
// handoff leaves it with Connect, and a successful one transfers it to Serve.
type connListener struct {
	incoming chan net.Conn
	closed   chan struct{}
	once     sync.Once
}

func newConnListener() *connListener {
	return &connListener{incoming: make(chan net.Conn), closed: make(chan struct{})}
}

func (l *connListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.incoming:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *connListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *connListener) Addr() net.Addr { return &net.UnixAddr{Name: "in-process", Net: "unix"} }

// Connect transfers the client socket to the caller, who must close its fd.
func (r *Runtime) Connect() (int, error) {
	if r.closing.Load() {
		return -1, errRuntimeClosed
	}
	fd, server, err := openConnSocketpair()
	if err != nil {
		return -1, err
	}
	select {
	case r.listener.incoming <- server:
		return fd, nil
	case <-r.listener.closed:
		_ = server.Close()
		closeConnFD(fd)
		return -1, errRuntimeClosed
	}
}
