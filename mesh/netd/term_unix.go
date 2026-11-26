//go:build !windows

package netd

import (
	"context"
	"os"
	"os/signal"
	"syscall"

	"github.com/creack/pty"
)

func getTerminalSize(f *os.File) (cols, rows uint16, ok bool) {
	if f == nil {
		return 0, 0, false
	}
	ws, err := pty.GetsizeFull(f)
	if err != nil {
		return 0, 0, false
	}
	return ws.Cols, ws.Rows, true
}

func watchTerminalResize(ctx context.Context, _ *os.File) (<-chan struct{}, func()) {
	sigWinch := make(chan os.Signal, 2)
	signal.Notify(sigWinch, syscall.SIGWINCH)

	out := make(chan struct{}, 2)
	done := make(chan struct{})
	go func() {
		defer signal.Stop(sigWinch)
		for {
			select {
			case <-done:
				return
			case <-ctx.Done():
				return
			case <-sigWinch:
				select {
				case out <- struct{}{}:
				default:
				}
			}
		}
	}()
	stop := func() {
		select {
		case <-done:
		default:
			close(done)
		}
	}
	return out, stop
}
