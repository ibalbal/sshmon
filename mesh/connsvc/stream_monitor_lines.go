package connsvc

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
)

const (
	monitorPrefix          = "SM2\t"
	maxMonitorLineBytes    = 2 * 1024 * 1024
	maxMonitorControlBytes = 64 * 1024
)

func writeMonitorRoute(w io.Writer, route conn.RouteInfo) error {
	raw, err := json.Marshal(conn.MonitorRouteMessage{Kind: conn.MonitorKindRoute, Route: route})
	if err != nil {
		return err
	}
	return emitMonitorLine(w, monitorPrefix+string(raw), nil)
}

type monitorWriteError struct{ error }

func (err monitorWriteError) Unwrap() error { return err.error }

func emitMonitorLine(w io.Writer, line string, onOutput func()) error {
	if onOutput != nil {
		onOutput()
	}
	if _, err := io.WriteString(w, line+"\n"); err != nil {
		return monitorWriteError{err}
	}
	return nil
}

type monitorControls struct {
	ctx     context.Context
	cancel  context.CancelCauseFunc
	changed chan struct{}
	detail  atomic.Bool
}

func readMonitorControls(ctx context.Context, wire net.Conn, detail bool) *monitorControls {
	ctx, cancel := context.WithCancelCause(ctx)
	ctrl := &monitorControls{ctx: ctx, cancel: cancel, changed: make(chan struct{}, 1)}
	ctrl.detail.Store(detail)
	go ctrl.read(wire)
	return ctrl
}

func (ctrl *monitorControls) read(wire net.Conn) {
	forLines := func(line string) error {
		switch strings.ToLower(strings.TrimSpace(line)) {
		case "detail":
			ctrl.detail.Store(true)
		case "basic":
			ctrl.detail.Store(false)
		default:
			return nil
		}
		select {
		case ctrl.changed <- struct{}{}:
		default:
		}
		return nil
	}
	err := scanBoundedStreamLines(wire, maxMonitorControlBytes, forLines)
	if errors.Is(err, errMonitorLineLimit) {
		err = invalidRequest("monitor control line exceeded maximum size")
	} else if err == nil {
		err = context.Canceled
	}
	ctrl.cancel(err)
	_ = wire.SetWriteDeadline(time.Now())
}

type monitorLine struct {
	text     string
	exit     *int
	err      error
	finished bool
}

func collectorLines(ctx context.Context, proc remoteProcess, script string) (<-chan monitorLine, func()) {
	ctx, cancel := context.WithCancel(ctx)
	lines := make(chan monitorLine, 1)
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer proc.Close()
		stop := context.AfterFunc(ctx, func() { _ = proc.Close() })
		defer stop()
		stdinDone := writeRemoteInput(proc.Stdin(), script)
		diagnostics := drainDiagnostics(proc)
		err := scanBoundedStreamLines(proc.Stdout(), maxMonitorLineBytes, func(line string) error {
			if !strings.HasPrefix(line, monitorPrefix) {
				return nil
			}
			select {
			case lines <- monitorLine{text: line}:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
		code := -1
		if err != nil {
			_ = proc.Close()
		}
		<-stdinDone
		<-diagnostics
		if err == nil {
			code, err = proc.Wait()
			if err == nil && code > 0 {
				err = fmt.Errorf("remote collector exited with status %d", code)
			}
		}
		select {
		case lines <- monitorLine{exit: remoteExitCode(code), err: err, finished: true}:
		case <-ctx.Done():
		}
	}()
	return lines, func() {
		cancel()
		<-done
	}
}

var errMonitorLineLimit = conn.APIError{
	Code: conn.ErrCodeOutputLimitExceeded, Message: "stream line exceeded maximum size", Stage: conn.StageChannel,
}

func scanBoundedStreamLines(r io.Reader, maxLineBytes int, onLine func(string) error) error {
	br := bufio.NewReaderSize(r, 32*1024)
	var buf []byte
	for {
		frag, err := br.ReadSlice('\n')
		buf = append(buf, frag...)
		if len(buf) > maxLineBytes {
			return errMonitorLineLimit
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		line := strings.TrimRight(string(buf), "\r\n")
		buf = buf[:0]
		if line != "" {
			if cbErr := onLine(line); cbErr != nil {
				return cbErr
			}
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
	}
}
