package netd

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"sync"

	"github.com/pkg/sftp"
	"sshmon/mesh/proto"
)

type sftpPipeBackend struct {
	conn      net.Conn
	srv       *sftp.Server
	closeOnce sync.Once
}

func (b *sftpPipeBackend) Read(p []byte) (int, error) {
	return b.conn.Read(p)
}

func (b *sftpPipeBackend) Write(p []byte) (int, error) {
	return b.conn.Write(p)
}

func (b *sftpPipeBackend) CloseWrite() error {
	return b.conn.Close()
}

func (b *sftpPipeBackend) Close() error {
	var err error
	b.closeOnce.Do(func() {
		err = b.conn.Close()
		if b.srv != nil {
			_ = b.srv.Close()
		}
	})
	return err
}

func buildLocalSFTPServerOptions() []sftp.ServerOption {
	var opts []sftp.ServerOption
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		if st, serr := os.Stat(home); serr == nil && st.IsDir() {
			opts = append(opts, sftp.WithServerWorkingDirectory(home))
		}
	}
	if runtime.GOOS == "windows" {
		opts = append(opts, sftp.WindowsRootEnumeratesDrives())
	}
	return opts
}

func (d *Daemon) serveInboundSFTP(
	ctx context.Context,
	bs *BufferedStream,
	cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	regID := d.registerHostPTYStream(cancelStream)
	defer d.unregisterHostPTYStream(regID)

	sid := sanitizePTYSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamPeerSFTP, callerPub)
		if lerr != nil {
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: lerr.Error(), LinkType: linkType})
			_ = bs.Close()
			return
		}
		if existing != nil {
			existing.serveAttachment(ctx, bs, req.ResumeOffset, true, linkType)
			return
		}

		clientPipe, serverPipe := net.Pipe()
		srv, err := sftp.NewServer(serverPipe, buildLocalSFTPServerOptions()...)
		if err != nil {
			_ = clientPipe.Close()
			_ = serverPipe.Close()
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{
				OK:       false,
				Error:    fmt.Sprintf("init sftp server: %v", err),
				LinkType: linkType,
			})
			_ = bs.Close()
			return
		}
		backend := &sftpPipeBackend{conn: clientPipe, srv: srv}
		go func() {
			_ = srv.Serve()
			_ = serverPipe.Close()
			_ = clientPipe.Close()
		}()

		var grantID, shareID string
		if ticketPayload != nil {
			grantID = ticketPayload.GrantID
			shareID = ticketPayload.ShareCodeID
		}
		sess, rerr := d.resumableManager.registerNew(sid, proto.StreamPeerSFTP, 0, callerPub, grantID, shareID, backend, nil)
		if rerr != nil {
			_ = backend.Close()
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: rerr.Error(), LinkType: linkType})
			_ = bs.Close()
			return
		}
		if ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
			sess.terminate()
			errMsg := "host PTY shell disabled by target node self-policy"
			if !d.cfg.SandboxInProcess && d.GetSelfPolicy().AllowHostPTY && ctx.Err() != nil {
				errMsg = "stream cancelled"
			}
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: errMsg, LinkType: linkType})
			_ = bs.Close()
			return
		}
		sess.serveAttachment(ctx, bs, req.ResumeOffset, req.ResumeOffset > 0, linkType)
		return
	}

	if ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: "host PTY shell disabled by target node self-policy", LinkType: linkType})
		_ = bs.Close()
		return
	}

	srv, err := sftp.NewServer(bs, buildLocalSFTPServerOptions()...)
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
