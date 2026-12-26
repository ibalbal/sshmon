package ptyhost

type Handle interface {
	Read(p []byte) (int, error)
	Write(p []byte) (int, error)
	Resize(cols, rows uint16) error
	RefreshSize(cols, rows uint16) error
	Wait() int
	Terminate()
	Close() error
}

// AppliedSizeReporter is implemented by handles whose effective terminal size
// can differ from a raw request (for example ConPTY axis clamping or an SSH
// handshake resize).
type AppliedSizeReporter interface {
	AppliedPTYSize() (cols, rows uint16)
}
