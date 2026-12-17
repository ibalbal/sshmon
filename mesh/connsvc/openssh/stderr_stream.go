package openssh

import (
	"bytes"
	"errors"
	"io"
	"os"
	"sync"
	"time"

	"sshmon/mesh/conn"
)

const (
	maxStderrStreamBytes = 64 * 1024
	defaultRemoveRetries = 4
	defaultRemoveDelay   = 10 * time.Millisecond
)

// stderrStream is a thread-safe bounded byte stream decoupling eager subprocess
// stderr consumption from downstream callers reading Process.Stderr().
// Bytes evicted for cap enforcement or consumed by Read/Close are zeroed.
type stderrStream struct {
	mu     sync.Mutex
	cond   *sync.Cond
	data   []byte
	closed bool
}

func newStderrStream() *stderrStream {
	s := &stderrStream{}
	s.cond = sync.NewCond(&s.mu)
	return s
}

func (s *stderrStream) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, io.ErrClosedPipe
	}
	if len(p) >= maxStderrStreamBytes {
		clear(s.data[:cap(s.data)])
		s.data = append(s.data[:0], p[len(p)-maxStderrStreamBytes:]...)
	} else {
		drop := max(0, len(s.data)+len(p)-maxStderrStreamBytes)
		if drop > 0 {
			oldLen := len(s.data)
			copy(s.data, s.data[drop:])
			clear(s.data[oldLen-drop : oldLen])
			s.data = s.data[:oldLen-drop]
		}
		s.data = append(s.data, p...)
	}
	s.cond.Broadcast()
	return len(p), nil
}

func (s *stderrStream) Read(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for len(s.data) == 0 && !s.closed {
		s.cond.Wait()
	}
	if len(s.data) == 0 && s.closed {
		return 0, io.EOF
	}
	n := copy(p, s.data)
	rem := len(s.data) - n
	copy(s.data, s.data[n:])
	clear(s.data[rem:])
	s.data = s.data[:rem]
	return n, nil
}

func (s *stderrStream) Close() {
	s.mu.Lock()
	if !s.closed {
		s.closed = true
		s.cond.Broadcast()
	}
	s.mu.Unlock()
}

// StderrPipeConsumer is the unified auth-phase-aware stderr pipe consumer shared by
// both openssh.Process and hosted OpenSSH PTY sessions (R4 / S4).
type StderrPipeConsumer struct {
	pipe        *os.File
	stderrOut   *stderrStream
	stderrDone  chan struct{}
	diagnostics StderrBuffer
	helperToken string

	stderrMu     sync.Mutex
	exited       bool
	exitDeadline time.Time

	authMu         sync.Mutex
	authPhase      bool
	authRaw        []byte
	passwordProven bool
	authSecrets    func() []string
	flushAuthCh    chan chan struct{}
	authFinished   chan struct{}
	authOnce       sync.Once
	exitOnce       sync.Once
}

// StderrConsumer installs the proof gate before starting either a hosted PTY
// or a pipe-based process. Borrowed sockets have already passed this gate.
func (i Invocation) StderrConsumer(pipe *os.File, secrets func() []string) *StderrPipeConsumer {
	token := i.Env[helperTokenEnv]
	c := NewStderrPipeConsumer(pipe, secrets, token, !i.Reused && (i.passwordRequired || secrets != nil || token != ""))
	var proofs []*StderrPipeConsumer
	for _, jump := range i.jumpStderr {
		proofs = append(proofs, NewStderrPipeConsumer(jump, secrets, token, true))
	}
	if i.passwordRequired {
		proofs = append(proofs, c)
	}
	if len(proofs) != 0 {
		i.Master.mu.Lock()
		i.Master.verifyPassword = sync.OnceValue(func() bool {
			valid := true
			for _, proof := range proofs {
				proof.FinishAuthPhase()
				valid = valid && proof.passwordProven
			}
			return valid
		})
		i.Master.mu.Unlock()
	}
	return c
}

// Require a single complete diagnostic. Strip these lines in place before
// the remaining diagnostics reach the sanitizer, retaining only the verdict.
func consumePasswordProof(raw []byte) bool {
	found, valid := false, true
	for len(raw) > 0 {
		line, rest, complete := bytes.Cut(raw, []byte("\n"))
		raw = rest
		if !bytes.HasPrefix(line, []byte("Authenticated to ")) {
			continue
		}
		if found || !complete || !bytes.HasSuffix(bytes.TrimSuffix(line, []byte("\r")), []byte(` using "password".`)) {
			valid = false
		}
		found = true
		for i := range line {
			line[i] = ' '
		}
	}
	return found && valid
}

// NewStderrPipeConsumer starts pumping pipe immediately, buffering auth-phase stderr
// privately and sanitizing + zeroing it before exposing diagnostics or releasing secrets.
func NewStderrPipeConsumer(pipe *os.File, authSecrets func() []string, helperToken string, inAuthPhase bool) *StderrPipeConsumer {
	c := &StderrPipeConsumer{
		pipe:         pipe,
		stderrOut:    newStderrStream(),
		stderrDone:   make(chan struct{}),
		helperToken:  helperToken,
		authPhase:    inAuthPhase,
		authSecrets:  authSecrets,
		flushAuthCh:  make(chan chan struct{}, 1),
		authFinished: make(chan struct{}),
	}
	if !inAuthPhase {
		c.authOnce.Do(func() { close(c.authFinished) })
	}
	go c.pump()
	return c
}

func (c *StderrPipeConsumer) Reader() io.Reader     { return c.stderrOut }
func (c *StderrPipeConsumer) Done() <-chan struct{} { return c.stderrDone }
func (c *StderrPipeConsumer) Diagnostics() string   { return c.diagnostics.String() }

// MarkExited sets the post-exit read deadline under stderrMu so concurrent
// FinishAuthPhase draining can never clear the exit deadline and hang Wait/Close.
func (c *StderrPipeConsumer) MarkExited(deadline time.Time) {
	if c == nil {
		return
	}
	c.stderrMu.Lock()
	c.exited = true
	c.exitDeadline = deadline
	_ = c.pipe.SetReadDeadline(deadline)
	c.stderrMu.Unlock()
}

// FinishOnExit marks the child exited with processDrainWindow, waits for auth-phase
// stderr to finish draining and sanitizing, drops the authSecrets provider, and closes pipe.
func (c *StderrPipeConsumer) FinishOnExit() {
	if c == nil {
		return
	}
	c.exitOnce.Do(func() {
		c.MarkExited(time.Now().Add(processDrainWindow))
		<-c.stderrDone
		c.ReleaseAuthSecretsProvider()
		_ = c.pipe.Close()
	})
}

func (c *StderrPipeConsumer) ReleaseAuthSecretsProvider() {
	if c == nil {
		return
	}
	c.authMu.Lock()
	c.authSecrets = nil
	c.authMu.Unlock()
}

// FinishAuthPhase drains buffered auth-phase stderr from the kernel pipe, sanitizes
// and zeroes it, and drops the auth secret provider before callers clear secrets.
func (c *StderrPipeConsumer) FinishAuthPhase() {
	if c == nil {
		return
	}
	select {
	case <-c.authFinished:
		return
	default:
	}
	ack := make(chan struct{})
	select {
	case c.flushAuthCh <- ack:
		c.stderrMu.Lock()
		if !c.exited {
			_ = c.pipe.SetReadDeadline(time.Now())
		}
		c.stderrMu.Unlock()
	case <-c.authFinished:
		return
	case <-c.stderrDone:
		return
	}
	select {
	case <-ack:
	case <-c.authFinished:
	case <-c.stderrDone:
	}
}

func (c *StderrPipeConsumer) pump() {
	defer func() {
		c.flushAuthRawLockedAndExpose()
		c.stderrOut.Close()
		close(c.stderrDone)
	}()

	buf := make([]byte, 4096)
	for {
		select {
		case ack := <-c.flushAuthCh:
			c.drainBufferedBeforeAuthEnd(buf)
			c.flushAuthRawLockedAndExpose()
			close(ack)
			continue
		default:
		}

		n, err := c.pipe.Read(buf)
		if n > 0 {
			chunk := buf[:n]
			c.handleChunk(chunk)
			clear(chunk)
		}
		if err != nil {
			if errors.Is(err, os.ErrDeadlineExceeded) {
				select {
				case ack := <-c.flushAuthCh:
					c.drainBufferedBeforeAuthEnd(buf)
					c.flushAuthRawLockedAndExpose()
					close(ack)
					if c.isExitedDeadlinePassed() {
						return
					}
					continue
				default:
					return
				}
			}
			return
		}
	}
}

func (c *StderrPipeConsumer) isExitedDeadlinePassed() bool {
	c.stderrMu.Lock()
	defer c.stderrMu.Unlock()
	return c.exited && !time.Now().Before(c.exitDeadline)
}

func (c *StderrPipeConsumer) drainBufferedBeforeAuthEnd(buf []byte) {
	// Drain auth-phase bytes already in the kernel pipe without ever clearing
	// an exit deadline set by MarkExited.
	drainDL := time.Now().Add(10 * time.Millisecond)
	c.stderrMu.Lock()
	if c.exited && c.exitDeadline.Before(drainDL) {
		drainDL = c.exitDeadline
	}
	_ = c.pipe.SetReadDeadline(drainDL)
	c.stderrMu.Unlock()

	for {
		n, err := c.pipe.Read(buf)
		if n > 0 {
			c.handleChunk(buf[:n])
			clear(buf[:n])
		}
		if err != nil {
			break
		}
	}

	c.stderrMu.Lock()
	if c.exited {
		_ = c.pipe.SetReadDeadline(c.exitDeadline)
	} else {
		_ = c.pipe.SetReadDeadline(time.Time{})
	}
	c.stderrMu.Unlock()
}

func (c *StderrPipeConsumer) handleChunk(chunk []byte) {
	c.authMu.Lock()
	if c.authPhase {
		if len(chunk) >= maxStderrSize {
			clear(c.authRaw[:cap(c.authRaw)])
			c.authRaw = append(c.authRaw[:0], chunk[len(chunk)-maxStderrSize:]...)
		} else {
			drop := max(0, len(c.authRaw)+len(chunk)-maxStderrSize)
			if drop > 0 {
				oldLen := len(c.authRaw)
				copy(c.authRaw, c.authRaw[drop:])
				clear(c.authRaw[oldLen-drop : oldLen])
				c.authRaw = c.authRaw[:oldLen-drop]
			}
			c.authRaw = append(c.authRaw, chunk...)
		}
		c.authMu.Unlock()
		return
	}
	c.authMu.Unlock()

	out := chunk
	if c.helperToken != "" {
		out = []byte(conn.SanitizeErrorMessage(string(chunk), c.helperToken))
	}
	_, _ = c.diagnostics.Write(out)
	_, _ = c.stderrOut.Write(out)
}

func (c *StderrPipeConsumer) flushAuthRawLockedAndExpose() {
	c.authOnce.Do(func() {
		c.authMu.Lock()
		c.authPhase = false
		raw := c.authRaw
		c.authRaw = nil
		fn := c.authSecrets
		c.authSecrets = nil
		c.authMu.Unlock()

		if len(raw) > 0 {
			var secrets []string
			if fn != nil {
				secrets = fn()
			}
			if c.helperToken != "" {
				secrets = append(secrets, c.helperToken)
			}
			c.passwordProven = consumePasswordProof(raw)
			cleaned := conn.SanitizeErrorMessage(string(raw), secrets...)
			clear(raw[:cap(raw)])
			clear(secrets)
			if cleaned != "" {
				_, _ = c.diagnostics.Write([]byte(cleaned))
				// Providers supply only factors actually requested by SSH.
				// Unknown secrets and partial matches at the retention
				// boundary make even sanitized auth text unsafe to relay.
				_, _ = c.stderrOut.Write([]byte("[REDACTED]\n"))
			}
		}
		close(c.authFinished)
	})
}

// tempFileCleaner tracks staged temporary identity/certificate files and retries
// deletion across auth completion (with bounded immediate retries), process exit,
// and manager close until every file is removed (ignoring only os.ErrNotExist) (S5).
type tempFileCleaner struct {
	mu        sync.Mutex
	remaining []string
	removeFn  func(string) error
	lastErr   error
}

func newTempFileCleaner(paths []string, removeFn func(string) error) *tempFileCleaner {
	if removeFn == nil {
		removeFn = os.Remove
	}
	return &tempFileCleaner{
		remaining: append([]string(nil), paths...),
		removeFn:  removeFn,
	}
}

func (c *tempFileCleaner) Clean() error {
	return c.CleanWithRetries(1, 0)
}

func (c *tempFileCleaner) CleanWithRetries(maxAttempts int, retryDelay time.Duration) error {
	if c == nil {
		return nil
	}
	if maxAttempts < 1 {
		maxAttempts = 1
	}
	var lastErr error
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if attempt > 0 && retryDelay > 0 {
			time.Sleep(retryDelay)
		}
		lastErr = c.cleanOnce()
		if lastErr == nil {
			return nil
		}
	}
	return lastErr
}

func (c *tempFileCleaner) cleanOnce() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.remaining) == 0 {
		c.lastErr = nil
		return nil
	}
	var still []string
	var errs []error
	for _, path := range c.remaining {
		if path == "" {
			continue
		}
		err := c.removeFn(path)
		if err == nil || errors.Is(err, os.ErrNotExist) {
			continue
		}
		still = append(still, path)
		errs = append(errs, err)
	}
	c.remaining = still
	c.lastErr = errors.Join(errs...)
	return c.lastErr
}

func (c *tempFileCleaner) Remaining() []string {
	if c == nil {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]string(nil), c.remaining...)
}

func (c *tempFileCleaner) LastError() error {
	if c == nil {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lastErr
}
