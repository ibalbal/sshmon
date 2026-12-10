package netd

import (
	"encoding/binary"
	"errors"
	"io"
	"sync"
)

// pkg/sftp can stop its asynchronous reply queue as soon as Serve sees EOF.
// Deliver EOF after the replies to complete requests have reached the pipe.
// Packet accounting leaves the SFTP data untouched and works across partial
// reads and writes. Closing either pipe end interrupts the wait.
type sftpReplyDrain struct {
	pipe     io.ReadWriteCloser
	updated  *sync.Cond
	stopped  bool
	requests sftpPacketCounter
	replies  sftpPacketCounter
}

func newSFTPReplyDrain(pipe io.ReadWriteCloser) *sftpReplyDrain {
	return &sftpReplyDrain{pipe: pipe, updated: sync.NewCond(&sync.Mutex{})}
}

func (d *sftpReplyDrain) Read(p []byte) (int, error) {
	n, err := d.pipe.Read(p)
	d.updated.L.Lock()
	defer d.updated.L.Unlock()
	d.requests.add(p[:n])
	if errors.Is(err, io.EOF) {
		if n != 0 {
			return n, nil // Let the server consume final packet bytes first.
		}
		for !d.stopped && d.replies.total < d.requests.total {
			d.updated.Wait()
		}
	}
	return n, err
}

func (d *sftpReplyDrain) Write(p []byte) (int, error) {
	n, err := d.pipe.Write(p)
	d.updated.L.Lock()
	d.replies.add(p[:n])
	d.updated.Broadcast()
	d.updated.L.Unlock()
	return n, err
}

func (d *sftpReplyDrain) stop() {
	d.updated.L.Lock()
	d.stopped = true
	d.updated.Broadcast()
	d.updated.L.Unlock()
}

func (d *sftpReplyDrain) Close() error {
	d.stop()
	return d.pipe.Close()
}

type sftpPacketCounter struct {
	header    [4]byte
	headerLen int
	remaining uint32
	total     uint64
}

func (c *sftpPacketCounter) add(p []byte) {
	for len(p) != 0 {
		if c.remaining == 0 {
			n := copy(c.header[c.headerLen:], p)
			c.headerLen += n
			p = p[n:]
			if c.headerLen < len(c.header) {
				return
			}
			c.remaining = binary.BigEndian.Uint32(c.header[:])
			c.headerLen = 0
		}
		n := min(uint64(len(p)), uint64(c.remaining))
		c.remaining -= uint32(n)
		p = p[n:]
		if c.remaining == 0 {
			c.total++
		}
	}
}
