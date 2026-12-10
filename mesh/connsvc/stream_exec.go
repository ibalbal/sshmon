package connsvc

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

const (
	maxSSHExecOutputBytes = 4 * 1024 * 1024
	// execExitWriteBudget bounds the output still being written, and the exit
	// frame, once the command deadline passes or the stream is cancelled.
	execExitWriteBudget = 2 * time.Second
)

func (s *Service) streamExec(st *activeStream) (*int, error) {
	options := st.ticket.request.Exec
	ctx, cancel := context.WithTimeout(st.ctx, time.Duration(options.TimeoutSeconds)*time.Second)
	defer cancel()
	leg, route, err := st.openRemote(ctx, false)
	if err != nil {
		return remoteExecResult(ctx.Err(), nil, -1, err)
	}
	defer leg.close()
	leg.connect(st, route, conn.SessionHooks{})
	fw := frame.NewWriter(st.wire)
	startRoute := func() (func(), error) {
		if err := writeExecRoute(fw, route); err != nil {
			return nil, err
		}
		return st.watchSSHRoute(ctx, leg.pc, route, func(route proto.RouteInfo) error {
			return writeExecRoute(fw, route)
		}), nil
	}
	return runRemoteExec(ctx, leg.process, options.Command, fw, st.output, st.limitExecWrites, startRoute)
}

func writeExecRoute(fw *frame.Writer, route proto.RouteInfo) error {
	raw, err := json.Marshal(route)
	if err != nil {
		return err
	}
	return fw.WriteFrame(conn.ExecFrameRoute, raw)
}

func runRemoteExec(ctx context.Context, proc remoteProcess, command string, fw *frame.Writer, onOutput, limitWrites func(), startRoute func() (func(), error)) (*int, error) {
	// The output pumps and exit frame share one write budget after stopping
	// the command, including when the client is stalled on the initial route.
	abort := sync.OnceFunc(func() {
		limitWrites()
		_ = proc.Close()
	})
	stop := context.AfterFunc(ctx, abort)
	defer stop()
	var stopRoute func()
	if startRoute != nil {
		var err error
		stopRoute, err = startRoute()
		if err != nil {
			return remoteExecResult(ctx.Err(), nil, -1, err)
		}
	}
	stdinDone := writeRemoteInput(proc.Stdin(), command)
	var total atomic.Int64
	results := make(chan error, 2)
	pump := func(ft byte, data io.Reader) {
		err := pumpExecOutput(fw, ft, data, &total, onOutput)
		if err != nil {
			abort()
		}
		results <- err
	}
	go pump(conn.ExecFrameStdout, proc.Stdout())
	go pump(conn.ExecFrameStderr, proc.Stderr())
	outputErr := errors.Join(<-results, <-results)
	code, waitErr := proc.Wait()
	<-stdinDone
	exitCode, exitErr := remoteExecResult(ctx.Err(), outputErr, code, waitErr)
	if stopRoute != nil {
		limitWrites()
		stopRoute()
	}
	return exitCode, exitErr
}

var errSSHExecOutputLimit = conn.APIError{
	Code: conn.ErrCodeOutputLimitExceeded, Message: "command output exceeded limit", Stage: conn.StageChannel,
}

func pumpExecOutput(fw *frame.Writer, ft byte, data io.Reader, total *atomic.Int64, onOutput func()) error {
	buf := make([]byte, frame.DataChunk)
	for {
		n, err := data.Read(buf)
		if n > 0 {
			if total.Add(int64(n)) > maxSSHExecOutputBytes {
				return errSSHExecOutputLimit
			}
			if onOutput != nil {
				onOutput()
			}
			if err := fw.WriteFrame(ft, buf[:n]); err != nil {
				return err
			}
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

func remoteExecResult(ctxErr, outputErr error, code int, waitErr error) (*int, error) {
	switch {
	case errors.Is(outputErr, errSSHExecOutputLimit):
		return remoteExitCode(1), errSSHExecOutputLimit
	case errors.Is(ctxErr, context.DeadlineExceeded):
		return remoteExitCode(124), ctxErr
	case ctxErr != nil:
		return nil, ctxErr
	case outputErr != nil:
		return remoteExitCode(1), outputErr
	case code < 0 && waitErr == nil:
		return nil, io.ErrUnexpectedEOF
	}
	return remoteExitCode(code), waitErr
}

func (st *activeStream) limitExecWrites() {
	st.execWriteOnce.Do(func() { _ = st.wire.SetWriteDeadline(time.Now().Add(execExitWriteBudget)) })
}

func (st *activeStream) writeExecExit(exitCode *int, err error) {
	payload := conn.ExecExitPayload{ExitCode: exitCode}
	if err != nil {
		apiError := st.apiError(err)
		payload.Error = &apiError
		// Process status remains visible in SSE. Only the two defined command
		// interruptions carry an exit code alongside an error on the wire.
		isCommandTimeout := exitCode != nil && *exitCode == 124 && errors.Is(err, context.DeadlineExceeded)
		if !isCommandTimeout && !errors.Is(err, errSSHExecOutputLimit) {
			payload.ExitCode = nil
		}
	}
	raw, marshalErr := json.Marshal(payload)
	if marshalErr == nil {
		st.limitExecWrites()
		_ = frame.NewWriter(st.wire).WriteFrame(conn.ExecFrameExit, raw)
	}
}
