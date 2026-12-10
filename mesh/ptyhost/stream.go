package ptyhost

import "time"

// AbortableStream is implemented by attachment streams backed by a transport with independent
// read/write halves (netd's QUIC streams). Host uses it to unblock an attachment promptly:
// a clean abort keeps the send side able to FIN after a final control or exit frame.
// Streams that do not implement it are simply closed.
type AbortableStream interface {
	// AbortRead stops the receive half; code 0 is a clean stop.
	AbortRead(code uint64)
	SetWriteDeadline(t time.Time) error
}

// abortClean unblocks both halves without resetting the send side.
func abortClean(s AbortableStream, outDone <-chan struct{}) {
	s.AbortRead(0)
	if outDone != nil {
		select {
		case <-outDone:
			return
		default:
		}
	}
	_ = s.SetWriteDeadline(time.Unix(1, 0))
}
