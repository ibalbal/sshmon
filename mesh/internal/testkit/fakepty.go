package testkit

import (
	"bytes"
	"io"
	"sync"
)

type FakePTYHandle struct {
	OutR *io.PipeReader
	OutW *io.PipeWriter

	Mu           sync.Mutex
	Written      bytes.Buffer
	ResizeCalls  [][2]uint16
	RefreshCalls [][2]uint16
	ExitCode     int
	WaitDone     chan struct{}
	closeOnce    sync.Once
}

func NewFakePTYHandle() *FakePTYHandle {
	r, w := io.Pipe()
	return &FakePTYHandle{
		OutR:     r,
		OutW:     w,
		WaitDone: make(chan struct{}),
	}
}

func (f *FakePTYHandle) Read(p []byte) (int, error) {
	return f.OutR.Read(p)
}

func (f *FakePTYHandle) Write(p []byte) (int, error) {
	f.Mu.Lock()
	defer f.Mu.Unlock()
	return f.Written.Write(p)
}

func (f *FakePTYHandle) Resize(cols, rows uint16) error {
	f.Mu.Lock()
	f.ResizeCalls = append(f.ResizeCalls, [2]uint16{cols, rows})
	f.Mu.Unlock()
	return nil
}

func (f *FakePTYHandle) RefreshSize(cols, rows uint16) error {
	f.Mu.Lock()
	f.RefreshCalls = append(f.RefreshCalls, [2]uint16{cols, rows})
	f.Mu.Unlock()
	return nil
}

func (f *FakePTYHandle) Wait() int {
	<-f.WaitDone
	return f.ExitCode
}

func (f *FakePTYHandle) Terminate() {
	f.Finish(0)
}

func (f *FakePTYHandle) Close() error {
	_ = f.OutR.Close()
	return nil
}

func (f *FakePTYHandle) Finish(code int) {
	f.closeOnce.Do(func() {
		f.ExitCode = code
		_ = f.OutW.Close()
		close(f.WaitDone)
	})
}
