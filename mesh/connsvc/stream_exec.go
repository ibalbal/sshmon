package connsvc

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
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
		return nil, err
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
	secrets := targetSecrets(st.ticket.session.target)
	return runRemoteExec(ctx, leg.process, options.Command, st.wire, fw, st.output, secrets, startRoute)
}

func writeExecRoute(fw *frame.Writer, route proto.RouteInfo) error {
	raw, err := json.Marshal(route)
	if err != nil {
		return err
	}
	return fw.WriteFrame(conn.ExecFrameRoute, raw)
}

func runRemoteExec(ctx context.Context, proc remoteProcess, command string, wire net.Conn, fw *frame.Writer, onOutput func(), secrets []string, startRoute func() (func(), error)) (*int, error) {
	// The output pumps and exit frame share one write budget after stopping
	// the command, including when the client is stalled on the initial route.
	abort := sync.OnceFunc(func() {
		_ = wire.SetWriteDeadline(time.Now().Add(execExitWriteBudget))
		_ = proc.Close()
	})
	stop := context.AfterFunc(ctx, abort)
	defer stop()
	var stopRoute func()
	if startRoute != nil {
		var err error
		stopRoute, err = startRoute()
		if err != nil {
			return nil, cmp.Or(ctx.Err(), err)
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
	payload, exitErr := remoteExecResult(ctx.Err(), outputErr, code, waitErr)
	if stopRoute != nil {
		stopRoute()
	}
	payload.Error = conn.SanitizeErrorMessage(payload.Error, secrets...)
	raw, _ := json.Marshal(payload)
	if err := fw.WriteFrame(conn.ExecFrameExit, raw); err != nil {
		// Report why the command ended (for example its deadline) rather than
		// the write failure it caused.
		return &payload.ExitCode, cmp.Or(exitErr, err)
	}
	return &payload.ExitCode, exitErr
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

func remoteExecResult(ctxErr, outputErr error, code int, waitErr error) (conn.ExecExitPayload, error) {
	switch {
	case errors.Is(outputErr, errSSHExecOutputLimit):
		return conn.ExecExitPayload{ExitCode: 1, Error: errSSHExecOutputLimit.Message}, errSSHExecOutputLimit
	case ctxErr != nil:
		return conn.ExecExitPayload{ExitCode: 124, Error: ctxErr.Error()}, ctxErr
	case outputErr != nil:
		return conn.ExecExitPayload{ExitCode: 1, Error: outputErr.Error()}, outputErr
	case waitErr != nil:
		return conn.ExecExitPayload{ExitCode: code, Error: waitErr.Error()}, waitErr
	default:
		return conn.ExecExitPayload{ExitCode: code}, nil
	}
}
