package netd

import (
	"context"
	"io"
	"net"
)

func bridgeInboundTCP(ctx context.Context, bs *inboundPeerWire, tcpConn net.Conn) {
	done := make(chan struct{}, 2)
	stop := context.AfterFunc(ctx, func() {
		bs.abort()
		_ = tcpConn.Close()
	})
	defer stop()

	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(tcpConn, bs, buf)
		if tc, ok := tcpConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()

	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(bs, tcpConn, buf)
		_ = bs.Close()
		done <- struct{}{}
	}()

	<-done
	<-done
}
