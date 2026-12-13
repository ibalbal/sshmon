package connsvc

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

const peerPTYMigrationDrain = 250 * time.Millisecond

// ErrPeerPTYInputStopped allows a peer transport to stop further input while
// keeping the output half available for a final control frame.
var ErrPeerPTYInputStopped = errors.New("peer PTY stopped reading input")

type peerPTYFrameReader interface {
	ReadPTYFrame(scratch []byte) (byte, []byte, []byte, error)
}

func readPeerPTYInput(r io.Reader, forward func(byte, []byte) (bool, error)) error {
	buffered := bufio.NewReaderSize(r, 32*1024)
	scratch := make([]byte, 0, 4096)
	for {
		kind, payload, nextScratch, err := frame.ReadInto(buffered, scratch)
		if err != nil {
			return err
		}
		scratch = nextScratch
		keepReading, err := forward(kind, payload)
		if err != nil || !keepReading {
			return err
		}
	}
}

func relayPeerPTYOutput(fw *frame.Writer, peer io.Reader, beforeWrite, output func(byte, []byte), writeFailed func(error)) (*int, error) {
	readFrame := func(scratch []byte) (byte, []byte, []byte, error) { return frame.ReadInto(peer, scratch) }
	if reader, ok := peer.(peerPTYFrameReader); ok {
		readFrame = reader.ReadPTYFrame
	}
	scratch := make([]byte, 0, 16*1024)
	for {
		kind, payload, nextScratch, err := readFrame(scratch)
		if err != nil {
			return nil, err
		}
		scratch = nextScratch
		switch kind {
		case proto.PTYFrameExit:
			var exit struct{ ExitCode *int }
			if err := json.Unmarshal(payload, &exit); err != nil || exit.ExitCode == nil {
				return nil, invalidRequest("invalid peer PTY exit frame")
			}
			return exit.ExitCode, nil
		case proto.PTYFrameControl:
			var header struct{ Type string }
			if json.Unmarshal(payload, &header) == nil {
				switch header.Type {
				case proto.PTYControlTypeDenied:
					var denied proto.PTYDenialControl
					if err := json.Unmarshal(payload, &denied); err != nil {
						return nil, invalidRequest("invalid peer PTY denial frame")
					}
					return nil, denied.PeerDenial
				case conn.PTYControlTypeError:
					var terminal conn.PTYErrorControlMessage
					if json.Unmarshal(payload, &terminal) == nil && terminal.Error.Code == conn.ErrCodeInvalidRequest &&
						terminal.Error.Message == ptyhost.ErrCloseVerdictCapacity.Error() {
						return nil, invalidRequest(ptyhost.ErrCloseVerdictCapacity.Error())
					}
					return nil, invalidRequest("unexpected peer PTY error control frame")
				case proto.PTYControlCloseDenied:
					var denied proto.PTYCloseDeniedPayload
					if err := json.Unmarshal(payload, &denied); err != nil {
						return nil, invalidRequest("invalid peer PTY closeDenied frame")
					}
				}
			}
		}
		if beforeWrite != nil {
			beforeWrite(kind, payload)
		}
		if err := fw.WriteFrame(kind, payload); err != nil {
			if writeFailed != nil {
				writeFailed(err)
			}
			return nil, err
		}
		if output != nil {
			output(kind, payload)
		}
	}
}

func watchPeerPTYUpgrade(peer io.ReadWriteCloser, upgrade <-chan struct{}, triggered *atomic.Bool) func() {
	if upgrade == nil {
		return func() {}
	}
	done := make(chan struct{})
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		select {
		case <-upgrade:
			if triggered != nil {
				triggered.Store(true)
			}
			// Keep the write half open for any input frame in progress.
			interruptPeerPTYRead(peer)
		case <-done:
		}
	}()
	return func() {
		close(done)
		<-stopped
	}
}

func interruptPeerPTYRead(peer io.ReadWriteCloser) {
	if interrupt, ok := peer.(interface{ InterruptRead() }); ok {
		interrupt.InterruptRead()
	} else if deadline, ok := peer.(interface{ SetReadDeadline(time.Time) error }); ok {
		_ = deadline.SetReadDeadline(time.Now())
	} else {
		_ = peer.Close()
	}
}

func setPTYWriteDeadline(peer io.Writer, deadline time.Time) {
	if conn, ok := peer.(interface{ SetWriteDeadline(time.Time) error }); ok {
		_ = conn.SetWriteDeadline(deadline)
	}
}

func writePeerPTYDetach(leg *peerPTYLeg) error {
	setPTYWriteDeadline(leg.stream, time.Now().Add(peerPTYMigrationDrain))
	if err := leg.writer.WriteDetach(); err != nil {
		return err
	}
	if writer, ok := leg.stream.(interface{ CloseWrite() error }); ok {
		return writer.CloseWrite()
	}
	return nil
}
