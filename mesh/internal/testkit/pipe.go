package testkit

import (
	"io"
	"sync"
)

// DuplexPipeConn implements io.ReadWriteCloser purely over in-memory io.Pipe pairs
// (no loopback sockets required).
type DuplexPipeConn struct {
	r         *io.PipeReader
	w         *io.PipeWriter
	closeOnce sync.Once
}

func NewDuplexPipePair() (*DuplexPipeConn, *DuplexPipeConn) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	client := &DuplexPipeConn{r: s2cR, w: c2sW}
	server := &DuplexPipeConn{r: c2sR, w: s2cW}
	return client, server
}

func (p *DuplexPipeConn) Read(b []byte) (int, error) { return p.r.Read(b) }

func (p *DuplexPipeConn) Write(b []byte) (int, error) { return p.w.Write(b) }

func (p *DuplexPipeConn) Close() error {
	p.closeOnce.Do(func() {
		_ = p.w.Close()
		_ = p.r.Close()
	})
	return nil
}

// NewDuplexPipeConn wraps an existing pipe pair as one end of a duplex connection.
func NewDuplexPipeConn(r *io.PipeReader, w *io.PipeWriter) *DuplexPipeConn {
	return &DuplexPipeConn{r: r, w: w}
}

// CloseSend closes only the write half (the peer reads EOF); it deliberately is not named
// CloseWrite so plain DuplexPipeConn does not advertise half-close support.
func (p *DuplexPipeConn) CloseSend() error { return p.w.Close() }

// HalfCloseDuplexPipe advertises CloseWrite (half-close) on top of DuplexPipeConn.
type HalfCloseDuplexPipe struct {
	*DuplexPipeConn
}

func (p *HalfCloseDuplexPipe) CloseWrite() error {
	return p.w.Close()
}
