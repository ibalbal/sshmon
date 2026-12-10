package connsvc

import (
	"cmp"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

func (s *Service) streamSFTP(st *activeStream) (*int, error) {
	leg, route, err := st.openRemote(st.ctx, true)
	if err != nil {
		return nil, err
	}
	defer leg.close()
	var probeFailed atomic.Bool
	leg.connect(st, route, conn.SessionHooks{
		OnNeedReconnect: func(err error) {
			probeFailed.Store(true)
			_ = leg.process.Close()
			invalidateProbedSSH(err)
		},
	})
	stopRoute := st.watchSSHRoute(st.ctx, leg.pc, route, nil)
	defer stopRoute()
	// A dead subsystem cannot be reopened in place because requests and
	// server file handles may still be pending.
	proc := leg.process
	stdin := proc.Stdin()
	backend := sftpEndpoint{proc.Stdout(), stdin, func() error {
		// An SSH subsystem may close stdin first while still returning data.
		_ = stdin.Close()
		return nil
	}, proc.Close}
	diagnostics := drainDiagnostics(proc)
	var exit *int
	err = relaySFTP(st.ctx, st.wire, st.output, backend, func() error {
		kill := time.AfterFunc(openssh.MuxClientExitGrace, func() { _ = proc.Close() })
		defer kill.Stop()
		<-diagnostics
		code, err := proc.Wait()
		exit = remoteExitCode(code)
		return err
	})
	if probeFailed.Load() || (leg.pc != nil && !leg.pc.IsAlive()) {
		err = cmp.Or(err, io.ErrUnexpectedEOF)
	}
	return exit, err
}

func (s *Service) streamPeerSFTP(st *activeStream) (*int, error) {
	if s.hooks.OpenPeerStream == nil {
		return nil, conn.ErrRouteUnavailable
	}
	peerID := st.ticket.session.target.PeerNodeID
	peer, response, err := s.hooks.OpenPeerStream(st.ctx, peerID, proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP})
	if err != nil {
		return nil, err
	}
	writeSide, ok := peer.(interface{ CloseWrite() error })
	if !ok {
		_ = peer.Close()
		return nil, errors.New("peer SFTP transport does not support half-close")
	}
	st.connected(nil, s.peerRoute(peerID, peer, response), conn.SessionHooks{})
	// netd resumes the same SFTP byte stream, keeping server handles alive.
	backend := sftpEndpoint{peer, peer, writeSide.CloseWrite, peer.Close}
	return nil, relaySFTP(st.ctx, st.wire, st.output, backend, nil)
}

type sftpEndpoint struct {
	reader     io.Reader
	writer     io.Writer
	closeWrite func() error
	close      func() error
}

func relaySFTP(ctx context.Context, wire net.Conn, onOutput func(), backend sftpEndpoint, wait func() error) error {
	var stopping atomic.Bool
	stopRelay := sync.OnceFunc(func() {
		stopping.Store(true)
		// Wake the copy pumps without sending FIN. The HTTP handler publishes
		// the session's terminal event before it closes the App's descriptor.
		_ = wire.SetDeadline(time.Now())
		_ = backend.close()
	})
	stop := context.AfterFunc(ctx, stopRelay)
	defer stop()
	inDone := make(chan error, 1)
	go func() {
		err := copySFTPInput(backend, wire)
		if sftpInputStopped(err, stopping.Load()) {
			err = nil
		}
		if err != nil {
			stopRelay()
		}
		inDone <- err
	}()
	_, outputErr := io.CopyBuffer(streamOutputWriter{wire, onOutput}, backend.reader, make([]byte, 64*1024))
	if outputErr != nil {
		stopRelay()
	}
	var waitErr error
	if wait != nil {
		waitErr = wait()
	}
	stopRelay()
	inputErr := <-inDone
	// Closing either direction can interrupt the other. Keep a terminal peer
	// error even if the other pump also reported a transport failure.
	for _, err := range []error{outputErr, inputErr} {
		var apiErr conn.APIError
		if errors.As(err, &apiErr) && !apiErr.Retryable {
			return err
		}
	}
	return cmp.Or(waitErr, errors.Join(outputErr, inputErr))
}

func copySFTPInput(dst sftpEndpoint, src io.Reader) error {
	_, err := io.CopyBuffer(dst.writer, src, make([]byte, 64*1024))
	if err != nil {
		return err
	}
	return dst.closeWrite()
}

func sftpInputStopped(err error, stopping bool) bool {
	return errors.Is(err, io.ErrClosedPipe) || errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, os.ErrClosed) || errors.Is(err, net.ErrClosed) ||
		stopping && errors.Is(err, os.ErrDeadlineExceeded)
}

type streamOutputWriter struct {
	io.Writer
	onOutput func()
}

func (w streamOutputWriter) Write(p []byte) (int, error) {
	w.onOutput()
	return w.Writer.Write(p)
}
