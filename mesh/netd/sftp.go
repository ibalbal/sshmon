package netd

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"sshmon/mesh/ptyhost"

	"sshmon/mesh/proto"

	"github.com/pkg/sftp"
)

// Use independent pipes so client EOF lets the server drain queued replies.
type sftpPipe struct {
	*io.PipeReader
	*io.PipeWriter
	stopDrain func()
}

func (p sftpPipe) CloseWrite() error { return p.PipeWriter.Close() }

func (p sftpPipe) Close() error {
	if p.stopDrain != nil {
		p.stopDrain()
	}
	return errors.Join(p.PipeReader.Close(), p.CloseWrite())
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
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	routeKind proto.RouteKind,
) {
	sid := ptyhost.SanitizeSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		d.serveResumableSFTP(ctx, bs, callerPub, sid, req.ResumeOffset, ticketPayload, routeKind)
		return
	}

	if d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		return
	}
	if ctx.Err() != nil {
		bs.abort()
		return
	}

	drain := newSFTPReplyDrain(bs)
	srv, err := sftp.NewServer(drain, buildLocalSFTPServerOptions()...)
	if err != nil {
		_ = bs.respond(proto.StreamOpenResponse{
			OK:        false,
			Error:     fmt.Sprintf("init sftp server: %v", err),
			RouteKind: routeKind,
		})
		_ = bs.Close()
		return
	}

	if err := bs.respond(proto.StreamOpenResponse{OK: true, RouteKind: routeKind}); err != nil {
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
			bs.abort()
			_ = srv.Close()
		case <-stopWatch:
		}
	}()

	if err := srv.Serve(); err != nil && !errors.Is(err, io.EOF) {
		return
	}
}

func (d *Daemon) serveResumableSFTP(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	sid string,
	offset uint64,
	ticketPayload *proto.GrantTicketPayload,
	routeKind proto.RouteKind,
) {
	if d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		return
	}
	sess, err := d.resumableManager.lookupExisting(sid, proto.StreamPeerSFTP, callerPub)
	resumed := sess != nil || offset > 0
	if err == nil && sess == nil {
		sess, err = d.newResumableSFTP(sid, callerPub, ticketPayload)
	}
	if err != nil {
		bs.rejectOpen(err, routeKind)
		return
	}

	if d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		sess.terminate()
		return
	}
	if ctx.Err() != nil {
		bs.abort()
		if !resumed {
			sess.terminate()
		}
		return
	}
	sess.serveAttachment(ctx, bs, offset, resumed, routeKind)
}

func (d *Daemon) newResumableSFTP(sid string, callerPub ed25519.PublicKey, ticketPayload *proto.GrantTicketPayload) (*resumableSession, error) {
	clientRead, serverWrite := io.Pipe()
	serverRead, clientWrite := io.Pipe()
	drain := newSFTPReplyDrain(sftpPipe{PipeReader: serverRead, PipeWriter: serverWrite})
	backend := sftpPipe{clientRead, clientWrite, drain.stop}
	srv, err := sftp.NewServer(drain, buildLocalSFTPServerOptions()...)
	if err != nil {
		_ = backend.Close()
		_ = drain.Close()
		return nil, fmt.Errorf("init sftp server: %w", err)
	}
	go func() {
		defer drain.Close()
		_ = srv.Serve()
	}()

	var grantID, shareID string
	if ticketPayload != nil {
		grantID, shareID = ticketPayload.GrantID, ticketPayload.ShareCodeID
	}
	return d.resumableManager.registerNew(sid, proto.StreamPeerSFTP, 0, callerPub, grantID, shareID, backend, nil)
}
