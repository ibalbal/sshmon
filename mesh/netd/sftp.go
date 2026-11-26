package netd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"

	"github.com/pkg/sftp"
	"sshmon/mesh/proto"
)

func (d *Daemon) serveInboundSFTP(ctx context.Context, bs *BufferedStream, linkType proto.LinkType) {
	var opts []sftp.ServerOption
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		if st, serr := os.Stat(home); serr == nil && st.IsDir() {
			opts = append(opts, sftp.WithServerWorkingDirectory(home))
		}
	}
	if runtime.GOOS == "windows" {
		opts = append(opts, sftp.WindowsRootEnumeratesDrives())
	}

	srv, err := sftp.NewServer(bs, opts...)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("init sftp server: %v", err),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	if err := WriteJSONLine(bs, proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		_ = srv.Close()
		_ = bs.Close()
		return
	}

	stopWatch := make(chan struct{})
	defer func() {
		close(stopWatch)
		_ = srv.Close()
		_ = bs.Close()
	}()

	// Force-close SFTP server and QUIC stream immediately if ctx is cancelled (e.g. grant_revoked or daemon stop)
	go func() {
		select {
		case <-ctx.Done():
			bs.CancelRead(quicErrRevoked)
			bs.CancelWrite(quicErrRevoked)
			_ = srv.Close()
			_ = bs.Close()
		case <-stopWatch:
		}
	}()

	if err := srv.Serve(); err != nil && !errors.Is(err, io.EOF) {
		return
	}
}
