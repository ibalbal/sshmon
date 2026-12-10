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
