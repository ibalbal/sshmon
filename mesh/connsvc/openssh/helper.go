package openssh

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	HelperTokenHeader   = "X-AirTTY-Helper-Token"
	InternalAskpassPath = "/v1/conn/internal/askpass"
	InternalDialPath    = "/v1/conn/internal/dial"
)

func HasHelperToken() bool { return os.Getenv(helperTokenEnv) != "" }

func newHelperRequest(ctx context.Context, method, path string, body io.Reader) (*http.Request, error) {
	token := os.Getenv(helperTokenEnv)
	if token == "" {
		return nil, errors.New("OpenSSH helper token is required")
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://localhost"+path, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set(HelperTokenHeader, token)
	return req, nil
}

func openHelperSocket(ctx context.Context, timeout time.Duration) (*net.UnixConn, func(), error) {
	path := os.Getenv(controlSocketEnv)
	pid, err := strconv.Atoi(os.Getenv(serverPIDEnv))
	if path == "" || err != nil || pid <= 0 {
		return nil, nil, errors.New("OpenSSH helper control socket and PID are required")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	raw, err := dialer.DialContext(ctx, "unix", path)
	if err != nil {
		return nil, nil, err
	}
	wire := raw.(*net.UnixConn)
	if err := checkPeer(wire, pid); err != nil {
		_ = wire.Close()
		return nil, nil, err
	}
	deadline := time.Now().Add(timeout)
	if limit, ok := ctx.Deadline(); ok && limit.Before(deadline) {
		deadline = limit
	}
	if err := wire.SetDeadline(deadline); err != nil {
		_ = wire.Close()
		return nil, nil, err
	}
	stop := context.AfterFunc(ctx, func() { _ = wire.Close() })
	return wire, func() {
		stop()
		_ = wire.Close()
	}, nil
}

func checkPeer(wire *net.UnixConn, expectedPID int) error {
	raw, err := wire.SyscallConn()
	if err != nil {
		return err
	}
	var peerErr error
	if err := raw.Control(func(fd uintptr) { peerErr = verifyPeer(int(fd), expectedPID) }); err != nil {
		return err
	}
	return peerErr
}

func exchangeHelperRequest(w io.Writer, r *bufio.Reader, req *http.Request) (*http.Response, error) {
	if err := req.Write(w); err != nil {
		return nil, err
	}
	return http.ReadResponse(r, req)
}

func RunDial(ctx context.Context, stdin io.Reader, stdout io.Writer) error {
	req, err := newHelperRequest(ctx, http.MethodGet, InternalDialPath, nil)
	if err != nil {
		return err
	}
	isCommand := stdin == os.Stdin && stdout == os.Stdout
	if isCommand {
		if err := detachDialHelper(); err != nil {
			return err
		}
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	wire, closeWire, err := openHelperSocket(ctx, 310*time.Second)
	if err != nil {
		return err
	}
	defer closeWire()
	reader := bufio.NewReader(wire)
	response, err := exchangeHelperRequest(wire, reader, req)
	if err != nil {
		return err
	}
	if response.StatusCode != http.StatusSwitchingProtocols || !strings.EqualFold(response.Header.Get("Upgrade"), "sshmon-bridge") {
		_ = response.Body.Close()
		return fmt.Errorf("OpenSSH dial helper upgrade rejected (HTTP %d)", response.StatusCode)
	}
	if err := wire.SetDeadline(time.Time{}); err != nil {
		return err
	}
	if isCommand {
		// The master can keep this helper after the launching client exits.
		// Release the launching client's diagnostic pipe after the upgrade.
		_ = os.Stderr.Close()
	}
	return relayDialStdio(wire, reader, stdin, stdout)
}

func relayDialStdio(wire *net.UnixConn, reader io.Reader, stdin io.Reader, stdout io.Writer) error {
	in := make(chan error, 1)
	go func() {
		_, err := io.Copy(wire, stdin)
		if err != nil {
			in <- err
			_ = wire.Close()
			return
		}
		in <- wire.CloseWrite()
	}()
	_, err := io.Copy(stdout, reader)
	_ = wire.Close()
	select {
	case inputErr := <-in:
		if errors.Is(inputErr, net.ErrClosed) {
			inputErr = nil // The remote closed before stdin reached EOF.
		}
		return errors.Join(err, inputErr)
	default:
	}
	// An inherited standard-input descriptor might have no interruptible
	// read. If stdin supports cancellation, join the copy now; otherwise
	// helper process exit stops the remaining read.
	switch input := stdin.(type) {
	case *io.PipeReader:
		_ = input.Close()
		<-in
	case interface{ SetReadDeadline(time.Time) error }:
		if input.SetReadDeadline(time.Now()) == nil {
			<-in
		}
	}
	return err
}
