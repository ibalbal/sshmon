package netd

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const (
	sshExecFrameStdout byte = 1
	sshExecFrameStderr byte = 2
	sshExecFrameExit   byte = 3

	maxSSHExecOutputBytes = 4 * 1024 * 1024
)

type sshExecExitPayload struct {
	ExitCode int    `json:"exitCode"`
	Error    string `json:"error,omitempty"`
}

// shouldInvalidateSSHPoolOnSessionError returns true only when err indicates the underlying
// multiplexed SSH transport is broken or already closed. Channel/session-open rejections such as
// OpenSSH MaxSessions (*ssh.OpenChannelError) or rejected exec requests travel over a healthy
// encrypted transport and must NOT evict live sibling sessions sharing the pooled connection.
func shouldInvalidateSSHPoolOnSessionError(pc *sshcore.PooledClient, err error) bool {
	if err == nil {
		return false
	}
	if pc != nil && !pc.IsAlive() {
		return true
	}
	var openErr *ssh.OpenChannelError
	if errors.As(err, &openErr) {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, io.ErrClosedPipe) || errors.Is(err, net.ErrClosed) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "ssh: rejected:") ||
		strings.Contains(lower, "maxsessions") ||
		strings.Contains(lower, "resource shortage") ||
		strings.Contains(lower, "channel open failed") ||
		strings.Contains(lower, "administratively prohibited") ||
		strings.Contains(lower, "ssh: command ") ||
		strings.Contains(lower, "could not start command") ||
		strings.Contains(lower, "request failed") {
		return false
	}
	if strings.Contains(lower, "eof") ||
		strings.Contains(lower, "closed network connection") ||
		strings.Contains(lower, "broken pipe") ||
		strings.Contains(lower, "connection reset") ||
		strings.Contains(lower, "connection aborted") ||
		strings.Contains(lower, "ssh: disconnect") ||
		strings.Contains(lower, "handshake failed") ||
		strings.Contains(lower, "connection lost") ||
		strings.Contains(lower, "not connected") ||
		strings.Contains(lower, "mac error") ||
		strings.Contains(lower, "packet too large") {
		return true
	}
	return false
}

func bulkPoolConnection(req sshcore.ConnectionRequest) sshcore.ConnectionRequest {
	if strings.TrimSpace(req.PoolLane) == "" {
		req.PoolLane = sshcore.PoolLaneBulk
	}
	return req
}

// ============================================================================
// Server-Side Hijacked Native SSH Stream Bridges
// ============================================================================

func (d *Daemon) handleBridgeSSHPTY(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	ticket, err := d.NativeSSH().consumeTicket(q.Get("ticket"), "pty")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if ticket.PromptSessionID != "" {
		defer d.NativeSSH().prompts.CancelSession(ticket.PromptSessionID)
	}

	cols := ticket.Cols
	if cols <= 0 {
		cols = 80
	}
	if raw := strings.TrimSpace(q.Get("cols")); raw != "" {
		if v := int(parseUint16Query(raw, uint16(cols))); v > 0 {
			cols = v
		}
	}
	rows := ticket.Rows
	if rows <= 0 {
		rows = 24
	}
	if raw := strings.TrimSpace(q.Get("rows")); raw != "" {
		if v := int(parseUint16Query(raw, uint16(rows))); v > 0 {
			rows = v
		}
	}
	term := ticket.Term
	if raw := strings.TrimSpace(q.Get("term")); raw != "" {
		term = raw
	}
	term = sanitizeTerm(term)

	_, connReq, err := d.planSSHConnection(r.Context(), ticket.Connection, conn.StreamKindPTY)
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	pc, err := d.NativeSSH().pool.Acquire(r.Context(), connReq, d.sshDialOptions(connReq, ticket.PromptSessionID))
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer pc.Release()

	sess, err := pc.Client().NewSession()
	if err != nil {
		if shouldInvalidateSSHPoolOnSessionError(pc, err) {
			pc.Invalidate()
		}
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer sess.Close()

	modes := ssh.TerminalModes{
		ssh.ECHO:          1,
		ssh.TTY_OP_ISPEED: 115200,
		ssh.TTY_OP_OSPEED: 115200,
	}
	if err := sess.RequestPty(term, rows, cols, modes); err != nil {
		writeControlError(w, http.StatusBadGateway, fmt.Errorf("request remote pty: %w", err))
		return
	}

	stdin, err := sess.StdinPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	stderr, err := sess.StderrPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	if err := sshcore.StartInteractiveSession(r.Context(), pc, sess, connReq); err != nil {
		writeControlError(w, http.StatusBadGateway, fmt.Errorf("start remote shell: %w", err))
		return
	}

	uconn, err := upgradeUnixConnWithHeaders(w, linkTypeHeaders(proto.LinkType(pc.MeshLinkType())))
	if err != nil {
		return
	}
	defer uconn.Close()

	ufw := NewPTYFrameWriter(uconn)
	doneCh := make(chan struct{})
	defer close(doneCh)

	// Local CLI Unix Socket -> Remote SSH PTY stdin / window-change (buffered + zero-alloc scratch)
	go func() {
		defer stdin.Close()
		ubr := bufio.NewReaderSize(uconn, 32*1024)
		scratch := make([]byte, 0, 4096)
		for {
			var ft byte
			var payload []byte
			var rerr error
			ft, payload, scratch, rerr = ReadPTYFrameInto(ubr, scratch)
			if rerr != nil {
				_ = sess.Close()
				return
			}
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					if _, werr := stdin.Write(payload); werr != nil {
						return
					}
				}
			case proto.PTYFrameResize:
				var rs proto.PTYResizePayload
				if json.Unmarshal(payload, &rs) == nil && rs.Cols > 0 && rs.Rows > 0 {
					_ = sess.WindowChange(int(rs.Rows), int(rs.Cols))
				}
			case proto.PTYFramePing:
				_ = ufw.WritePong()
			case proto.PTYFrameClose:
				_ = sess.Close()
				return
			}
		}
	}()

	// Remote SSH PTY stdout & stderr -> Local CLI Unix Socket
	var outWG sync.WaitGroup
	pump := func(rd io.Reader) {
		defer outWG.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rerr := rd.Read(buf)
			if n > 0 {
				if werr := ufw.WriteData(buf[:n]); werr != nil {
					_ = sess.Close()
					return
				}
			}
			if rerr != nil {
				return
			}
		}
	}
	outWG.Add(2)
	go pump(stdout)
	go pump(stderr)
	outWG.Wait()

	werr := sess.Wait()
	exitCode := 0
	if werr != nil {
		var ee *ssh.ExitError
		if errors.As(werr, &ee) {
			exitCode = ee.ExitStatus()
		} else {
			exitCode = 1
		}
	}
	_ = ufw.WriteExit(exitCode)
}

func (d *Daemon) handleBridgeSSHSFTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	ticket, err := d.NativeSSH().consumeTicket(r.URL.Query().Get("ticket"), "sftp")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if ticket.PromptSessionID != "" {
		defer d.NativeSSH().prompts.CancelSession(ticket.PromptSessionID)
	}

	_, planned, err := d.planSSHConnection(r.Context(), ticket.Connection, conn.StreamKindSFTP)
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	connReq := bulkPoolConnection(planned)
	pc, err := d.NativeSSH().pool.Acquire(r.Context(), connReq, d.sshDialOptions(connReq, ticket.PromptSessionID))
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer pc.Release()

	sess, err := pc.Client().NewSession()
	if err != nil {
		if shouldInvalidateSSHPoolOnSessionError(pc, err) {
			pc.Invalidate()
		}
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer sess.Close()

	stdin, err := sess.StdinPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	if err := sess.RequestSubsystem("sftp"); err != nil {
		writeControlError(w, http.StatusBadGateway, fmt.Errorf("request sftp subsystem: %w", err))
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		return
	}
	defer uconn.Close()

	inDone := make(chan struct{})
	outDone := make(chan struct{})
	go func() {
		defer close(inDone)
		buf := make([]byte, 64*1024)
		_, err := io.CopyBuffer(stdin, uconn, buf)
		_ = stdin.Close()
		if err != nil {
			_ = sess.Close()
		}
	}()
	go func() {
		defer close(outDone)
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(uconn, stdout, buf)
		if cw, ok := uconn.Conn.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}()

	<-outDone
	_ = sess.Close()
	_ = uconn.Close()
	<-inDone
}

func (d *Daemon) handleBridgeSSHMonitor(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	ticket, err := d.NativeSSH().consumeTicket(r.URL.Query().Get("ticket"), "monitor")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if ticket.PromptSessionID != "" {
		defer d.NativeSSH().prompts.CancelSession(ticket.PromptSessionID)
	}

	basicScript := strings.TrimSpace(ticket.BasicScript)
	if basicScript == "" {
		basicScript = strings.TrimSpace(ticket.Script)
	}
	if basicScript == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("monitor script is empty"))
		return
	}
	slowScript := strings.TrimSpace(ticket.SlowScript)

	_, planned, err := d.planSSHConnection(r.Context(), ticket.Connection, conn.StreamKindMonitor)
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	connReq := bulkPoolConnection(planned)
	pc, err := d.NativeSSH().pool.Acquire(r.Context(), connReq, d.sshDialOptions(connReq, ticket.PromptSessionID))
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer pc.Release()

	basicSess, basicOut, err := startCollectorSSHSession(pc.Client(), basicScript)
	if err != nil {
		if shouldInvalidateSSHPoolOnSessionError(pc, err) {
			pc.Invalidate()
		}
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer basicSess.Close()

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		return
	}
	defer uconn.Close()

	var (
		writeMu   sync.Mutex
		closedOut atomic.Bool
	)
	emitLine := func(line string) error {
		if closedOut.Load() {
			return net.ErrClosed
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		if closedOut.Load() {
			return net.ErrClosed
		}
		if _, werr := io.WriteString(uconn, line+"\n"); werr != nil {
			closedOut.Store(true)
			return werr
		}
		return nil
	}

	var (
		slowMu   sync.Mutex
		slowSess *ssh.Session
		slowGen  uint64
		stopped  bool
	)
	stopSlow := func() {
		slowMu.Lock()
		s := slowSess
		slowSess = nil
		slowGen++
		slowMu.Unlock()
		if s != nil {
			_ = s.Close()
		}
	}
	startSlow := func() {
		if slowScript == "" {
			return
		}
		slowMu.Lock()
		if stopped || slowSess != nil {
			slowMu.Unlock()
			return
		}
		slowGen++
		gen := slowGen
		slowMu.Unlock()

		s, sOut, serr := startCollectorSSHSession(pc.Client(), slowScript)
		if serr != nil {
			return
		}
		slowMu.Lock()
		if stopped || slowGen != gen {
			slowMu.Unlock()
			_ = s.Close()
			return
		}
		slowSess = s
		slowMu.Unlock()

		go func() {
			defer func() {
				_ = s.Close()
				slowMu.Lock()
				if slowSess == s {
					slowSess = nil
				}
				slowMu.Unlock()
			}()
			_ = scanBoundedStreamLines(sOut, 2*1024*1024, func(line string) error {
				if strings.HasPrefix(line, "SM2\t") {
					return emitLine(line)
				}
				return nil
			})
			_ = s.Wait()
		}()
	}

	defer func() {
		slowMu.Lock()
		stopped = true
		slowMu.Unlock()
		stopSlow()
	}()

	if ticket.DetailInitiallyActive && slowScript != "" {
		startSlow()
	}

	// Control reader: accepts "detail" / "basic" toggle lines from ssh-monitor stdin.
	go func() {
		sc := bufio.NewScanner(uconn)
		sc.Buffer(make([]byte, 0, 4096), 64*1024)
		for sc.Scan() {
			cmd := strings.ToLower(strings.TrimSpace(sc.Text()))
			switch cmd {
			case "detail":
				startSlow()
			case "basic":
				stopSlow()
			}
		}
		if sc.Err() != nil {
			closedOut.Store(true)
			_ = basicSess.Close()
			stopSlow()
		}
	}()

	_ = scanBoundedStreamLines(basicOut, 2*1024*1024, func(line string) error {
		if err := emitLine(line); err != nil {
			_ = basicSess.Close()
			return err
		}
		return nil
	})
	_ = basicSess.Wait()
	if cw, ok := uconn.Conn.(closeWriter); ok {
		_ = cw.CloseWrite()
	}
}

func startCollectorSSHSession(client *ssh.Client, script string) (*ssh.Session, io.Reader, error) {
	sess, err := client.NewSession()
	if err != nil {
		return nil, nil, err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		return nil, nil, err
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		return nil, nil, err
	}
	if err := sess.Start("LC_ALL=C sh -s"); err != nil {
		_ = sess.Close()
		return nil, nil, err
	}
	go func() {
		_, _ = io.WriteString(stdin, script)
		if !strings.HasSuffix(script, "\n") {
			_, _ = io.WriteString(stdin, "\n")
		}
		_ = stdin.Close()
	}()
	return sess, stdout, nil
}

func scanBoundedStreamLines(r io.Reader, maxLineBytes int, onLine func(string) error) error {
	br := bufio.NewReaderSize(r, 32*1024)
	var buf []byte
	for {
		frag, err := br.ReadSlice('\n')
		buf = append(buf, frag...)
		if len(buf) > maxLineBytes {
			return errors.New("stream line exceeded maximum size")
		}
		if err == nil {
			line := strings.TrimRight(string(buf), "\r\n")
			buf = buf[:0]
			if line != "" {
				if cbErr := onLine(line); cbErr != nil {
					return cbErr
				}
			}
			continue
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if len(buf) > 0 {
			line := strings.TrimRight(string(buf), "\r\n")
			if line != "" {
				if cbErr := onLine(line); cbErr != nil {
					return cbErr
				}
			}
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		return err
	}
}

func (d *Daemon) handleBridgeSSHExec(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	ticket, err := d.NativeSSH().consumeTicket(r.URL.Query().Get("ticket"), "exec")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if ticket.PromptSessionID != "" {
		defer d.NativeSSH().prompts.CancelSession(ticket.PromptSessionID)
	}

	execCtx := r.Context()
	var cancelExec context.CancelFunc
	if ticket.TimeoutSeconds > 0 {
		execCtx, cancelExec = context.WithTimeout(r.Context(), time.Duration(ticket.TimeoutSeconds)*time.Second)
	} else {
		execCtx, cancelExec = context.WithTimeout(r.Context(), 120*time.Second)
	}
	defer cancelExec()

	_, planned, err := d.planSSHConnection(execCtx, ticket.Connection, conn.StreamKindExec)
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	connReq := bulkPoolConnection(planned)
	pc, err := d.NativeSSH().pool.Acquire(execCtx, connReq, d.sshDialOptions(connReq, ticket.PromptSessionID))
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer pc.Release()

	sess, err := pc.Client().NewSession()
	if err != nil {
		if shouldInvalidateSSHPoolOnSessionError(pc, err) {
			pc.Invalidate()
		}
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	defer sess.Close()

	stdout, err := sess.StdoutPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	stderr, err := sess.StderrPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}
	if err := sess.Start("LC_ALL=C sh -s"); err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		return
	}
	defer uconn.Close()

	go func() {
		_, _ = io.WriteString(stdin, ticket.Script)
		if ticket.Script != "" && !strings.HasSuffix(ticket.Script, "\n") {
			_, _ = io.WriteString(stdin, "\n")
		}
		_ = stdin.Close()
	}()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-execCtx.Done():
			_ = sess.Close()
		case <-stopWatch:
		}
	}()

	fw := NewPTYFrameWriter(uconn)
	var totalBytes atomic.Int64
	var limitExceeded atomic.Bool

	var pumpWG sync.WaitGroup
	pump := func(frameType byte, rd io.Reader) {
		defer pumpWG.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rerr := rd.Read(buf)
			if n > 0 {
				if totalBytes.Add(int64(n)) > maxSSHExecOutputBytes {
					limitExceeded.Store(true)
					_ = sess.Close()
					return
				}
				if werr := fw.WriteFrame(frameType, buf[:n]); werr != nil {
					_ = sess.Close()
					return
				}
			}
			if rerr != nil {
				return
			}
		}
	}
	pumpWG.Add(2)
	go pump(sshExecFrameStdout, stdout)
	go pump(sshExecFrameStderr, stderr)
	pumpWG.Wait()

	waitErr := sess.Wait()
	exitPayload := sshExecExitPayload{ExitCode: 0}
	if limitExceeded.Load() {
		exitPayload.ExitCode = 1
		exitPayload.Error = "command output exceeded limit"
	} else if execCtx.Err() != nil {
		exitPayload.ExitCode = 124
		exitPayload.Error = execCtx.Err().Error()
	} else if waitErr != nil {
		var ee *ssh.ExitError
		if errors.As(waitErr, &ee) {
			exitPayload.ExitCode = ee.ExitStatus()
		} else {
			exitPayload.ExitCode = 1
			exitPayload.Error = waitErr.Error()
		}
	}
	rawExit, _ := json.Marshal(exitPayload)
	_ = fw.WriteFrame(sshExecFrameExit, rawExit)
}

// ============================================================================
// Client-Side CLI Subcommand Runners (`ssh-pty`, `ssh-sftp`, `ssh-monitor`, `ssh-exec`)
// ============================================================================

// RunSSHPTY implements `sshmon-netd ssh-pty --control-socket <sock> --ticket <tok>`.
func RunSSHPTY(ctx context.Context, controlSocket, ticket string, stdin *os.File, stdout io.Writer) (int, error) {
	if strings.TrimSpace(controlSocket) == "" {
		return 1, errors.New("--control-socket is required")
	}
	if strings.TrimSpace(ticket) == "" {
		return 1, errors.New("--ticket is required")
	}

	currentWinSize := func() (uint16, uint16) {
		cols, rows := uint16(80), uint16(24)
		if stdin != nil {
			if c, r, ok := getTerminalSize(stdin); ok {
				if c > 0 {
					cols = c
				}
				if r > 0 {
					rows = r
				}
			}
		}
		return cols, rows
	}

	if stdin != nil {
		if _, _, ok := getTerminalSize(stdin); ok {
			if restore, rerr := makeTerminalRaw(stdin); rerr == nil && restore != nil {
				defer restore()
			}
		}
	}

	term := os.Getenv("TERM")
	if term == "" {
		term = "xterm-256color"
	}

	// Register SIGWINCH / console resize watcher BEFORE snapshotting initial dimensions and
	// dialing so any resize occurring during SSH handshake, host-key trust, or 2FA is captured
	// and reconciled immediately after connect.
	winResizeCh, stopResizeWatch := watchTerminalResize(ctx, stdin)
	defer stopResizeWatch()

	cols, rows := currentWinSize()
	q := url.Values{}
	q.Set("ticket", ticket)
	q.Set("cols", strconv.Itoa(int(cols)))
	q.Set("rows", strconv.Itoa(int(rows)))
	q.Set("term", term)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/ssh/bridge/pty?"+q.Encode())
	if err != nil {
		return 1, err
	}
	defer bc.Close()

	fw := NewPTYFrameWriter(bc)
	lastCols, lastRows := cols, rows
	if curCols, curRows := currentWinSize(); curCols != lastCols || curRows != lastRows {
		lastCols, lastRows = curCols, curRows
		_ = fw.WriteResize(lastCols, lastRows)
	}

	doneCh := make(chan struct{})
	defer close(doneCh)

	go func() {
		select {
		case <-ctx.Done():
			_ = bc.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
			_ = fw.WriteClose()
			_ = bc.Close()
		case <-doneCh:
		}
	}()

	go func(curCols, curRows uint16) {
		for {
			select {
			case <-doneCh:
				return
			case <-ctx.Done():
				return
			case <-winResizeCh:
				c, r := currentWinSize()
				if c != curCols || r != curRows {
					curCols, curRows = c, r
					_ = fw.WriteResize(c, r)
				}
			}
		}
	}(lastCols, lastRows)

	if stdin != nil {
		go func() {
			buf := make([]byte, 16*1024)
			for {
				n, rerr := stdin.Read(buf)
				if n > 0 {
					if werr := fw.WriteData(buf[:n]); werr != nil {
						return
					}
				}
				if rerr != nil {
					return
				}
			}
		}()
	}

	readScratch := make([]byte, 0, 16*1024)
	for {
		var ft byte
		var payload []byte
		var rerr error
		ft, payload, readScratch, rerr = ReadPTYFrameInto(bc, readScratch)
		if rerr != nil {
			if ctx.Err() != nil {
				return 0, nil
			}
			if errors.Is(rerr, io.EOF) {
				return 0, nil
			}
			return 1, rerr
		}
		switch ft {
		case proto.PTYFrameData:
			if len(payload) > 0 {
				if err := writeAll(stdout, payload); err != nil {
					return 1, err
				}
			}
		case proto.PTYFrameExit:
			var exitPayload PTYExitPayload
			if json.Unmarshal(payload, &exitPayload) == nil {
				return exitPayload.ExitCode, nil
			}
			return 0, nil
		}
	}
}

// RunSSHSFTP implements `sshmon-netd ssh-sftp --control-socket <sock> --ticket <tok>`.
func RunSSHSFTP(ctx context.Context, controlSocket, ticket string, stdin io.Reader, stdout io.Writer) error {
	if strings.TrimSpace(controlSocket) == "" {
		return errors.New("--control-socket is required")
	}
	if strings.TrimSpace(ticket) == "" {
		return errors.New("--ticket is required")
	}
	q := url.Values{}
	q.Set("ticket", ticket)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/ssh/bridge/sftp?"+q.Encode())
	if err != nil {
		return err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	go func() {
		if stdin != nil {
			_, _ = io.Copy(bc, stdin)
		}
		_ = bc.CloseWrite()
	}()

	_, err = io.Copy(stdout, bc)
	if errors.Is(err, net.ErrClosed) || ctx.Err() != nil {
		return nil
	}
	return err
}

// RunSSHMonitor implements `sshmon-netd ssh-monitor --control-socket <sock> --ticket <tok>`.
func RunSSHMonitor(ctx context.Context, controlSocket, ticket string, stdin io.Reader, stdout io.Writer) error {
	if strings.TrimSpace(controlSocket) == "" {
		return errors.New("--control-socket is required")
	}
	if strings.TrimSpace(ticket) == "" {
		return errors.New("--ticket is required")
	}
	q := url.Values{}
	q.Set("ticket", ticket)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/ssh/bridge/monitor?"+q.Encode())
	if err != nil {
		return err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	if stdin != nil {
		go func() {
			_, _ = io.Copy(bc, stdin)
			_ = bc.CloseWrite()
		}()
	}

	_, err = io.Copy(stdout, bc)
	if errors.Is(err, net.ErrClosed) || ctx.Err() != nil {
		return nil
	}
	return err
}

// RunSSHExec implements `sshmon-netd ssh-exec --control-socket <sock> --ticket <tok>`.
func RunSSHExec(ctx context.Context, controlSocket, ticket string, stdout, stderr io.Writer) (int, error) {
	if strings.TrimSpace(controlSocket) == "" {
		return 1, errors.New("--control-socket is required")
	}
	if strings.TrimSpace(ticket) == "" {
		return 1, errors.New("--ticket is required")
	}
	q := url.Values{}
	q.Set("ticket", ticket)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/ssh/bridge/exec?"+q.Encode())
	if err != nil {
		return 255, err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	for {
		ft, payload, rerr := ReadPTYFrame(bc)
		if rerr != nil {
			if ctx.Err() != nil {
				return 130, ctx.Err()
			}
			if errors.Is(rerr, io.EOF) {
				return 1, errors.New("ssh-exec bridge closed without exit status")
			}
			return 1, rerr
		}
		switch ft {
		case sshExecFrameStdout:
			if len(payload) > 0 && stdout != nil {
				if err := writeAll(stdout, payload); err != nil {
					return 1, err
				}
			}
		case sshExecFrameStderr:
			if len(payload) > 0 && stderr != nil {
				if err := writeAll(stderr, payload); err != nil {
					return 1, err
				}
			}
		case sshExecFrameExit:
			var exitPayload sshExecExitPayload
			if json.Unmarshal(payload, &exitPayload) == nil {
				if exitPayload.Error != "" && stderr != nil {
					_, _ = io.WriteString(stderr, exitPayload.Error+"\n")
				}
				return exitPayload.ExitCode, nil
			}
			return 0, nil
		}
	}
}
