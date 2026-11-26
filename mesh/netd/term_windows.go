//go:build windows

package netd

import (
	"context"
	"os"
	"sync"
	"time"

	"golang.org/x/sys/windows"
)

func getTerminalSize(f *os.File) (cols, rows uint16, ok bool) {
	if f == nil {
		return 0, 0, false
	}
	// Verify the input handle is actually attached to a Windows Console (not a pipe/file).
	var inMode uint32
	if err := windows.GetConsoleMode(windows.Handle(f.Fd()), &inMode); err != nil {
		return 0, 0, false
	}
	// Console window dimensions live on the stdout screen buffer handle.
	hOut, err := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
	if err != nil || hOut == 0 || hOut == windows.InvalidHandle {
		return 80, 24, true
	}
	var csbi windows.ConsoleScreenBufferInfo
	if err := windows.GetConsoleScreenBufferInfo(hOut, &csbi); err != nil {
		return 80, 24, true
	}
	w := int(csbi.Window.Right-csbi.Window.Left) + 1
	h := int(csbi.Window.Bottom-csbi.Window.Top) + 1
	if w <= 0 {
		w = 80
	}
	if h <= 0 {
		h = 24
	}
	if w > 65535 {
		w = 65535
	}
	if h > 65535 {
		h = 65535
	}
	return uint16(w), uint16(h), true
}

func makeTerminalRaw(f *os.File) (func(), error) {
	if f == nil {
		return func() {}, nil
	}
	hIn := windows.Handle(f.Fd())
	var origIn uint32
	if err := windows.GetConsoleMode(hIn, &origIn); err != nil {
		return nil, err
	}

	rawIn := origIn
	rawIn &^= windows.ENABLE_ECHO_INPUT | windows.ENABLE_LINE_INPUT | windows.ENABLE_PROCESSED_INPUT
	rawIn |= windows.ENABLE_VIRTUAL_TERMINAL_INPUT | windows.ENABLE_WINDOW_INPUT
	if err := windows.SetConsoleMode(hIn, rawIn); err != nil {
		// Fallback for older consoles that don't support ENABLE_VIRTUAL_TERMINAL_INPUT
		rawIn &^= windows.ENABLE_VIRTUAL_TERMINAL_INPUT
		if err2 := windows.SetConsoleMode(hIn, rawIn); err2 != nil {
			return nil, err2
		}
	}

	// Enable VT100/ANSI escape processing on stdout if it is a console so remote shells render cleanly.
	var hOut windows.Handle
	var origOut uint32
	var restoreOut bool
	if outH, err := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE); err == nil && outH != 0 && outH != windows.InvalidHandle {
		if err := windows.GetConsoleMode(outH, &origOut); err == nil {
			hOut = outH
			newOut := origOut | windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING | windows.DISABLE_NEWLINE_AUTO_RETURN
			if err := windows.SetConsoleMode(outH, newOut); err == nil {
				restoreOut = true
			} else if err := windows.SetConsoleMode(outH, origOut|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING); err == nil {
				restoreOut = true
			}
		}
	}

	var once sync.Once
	return func() {
		once.Do(func() {
			_ = windows.SetConsoleMode(hIn, origIn)
			if restoreOut {
				_ = windows.SetConsoleMode(hOut, origOut)
			}
		})
	}, nil
}

func watchTerminalResize(ctx context.Context, f *os.File) (<-chan struct{}, func()) {
	out := make(chan struct{}, 2)
	done := make(chan struct{})
	var stopOnce sync.Once
	stop := func() {
		stopOnce.Do(func() { close(done) })
	}

	lastCols, lastRows, ok := getTerminalSize(f)
	if !ok {
		return out, stop
	}

	go func() {
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ctx.Done():
				return
			case <-ticker.C:
				c, r, ok := getTerminalSize(f)
				if ok && (c != lastCols || r != lastRows) {
					lastCols, lastRows = c, r
					select {
					case out <- struct{}{}:
					default:
					}
				}
			}
		}
	}()
	return out, stop
}
