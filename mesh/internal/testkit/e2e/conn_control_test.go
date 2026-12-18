//go:build darwin || linux

package e2e

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

type fixtureControlClient struct {
	httpClient *http.Client
	once       sync.Once
	instanceID string
	providerID string
	helloErr   error
}

func sharedTransportClient(t *testing.T, dir, socket string) *fixtureControlClient {
	t.Helper()
	startFixtureDaemon(t, netd.Config{
		StateDir: dir, ControlSocket: socket, LANMulticastPort: -1, DisableHardwareMachineID: true,
	})
	return fixtureSocketClient(t, socket)
}

func fixtureSocketClient(t *testing.T, socket string) *fixtureControlClient {
	t.Helper()
	var dialer net.Dialer
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			wire, err := dialer.DialContext(ctx, "unix", socket)
			if err == nil {
				// Bound reads on hijacked connections too.
				_ = wire.SetDeadline(time.Now().Add(15 * time.Second))
			}
			return wire, err
		},
	}
	t.Cleanup(transport.CloseIdleConnections)
	client := &fixtureControlClient{httpClient: &http.Client{Transport: transport}, providerID: uuid.NewString()}
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := client.ensureHello(ctx); err != nil {
		t.Fatal(err)
	}
	return client
}

func newControlRequest(ctx context.Context, method, fullPath string, payload []byte) *http.Request {
	var body io.Reader
	if payload != nil {
		body = bytes.NewReader(payload)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://localhost"+fullPath, body)
	if err != nil {
		panic(err)
	}
	proto.SetControlRequestHeaders(req.Header, fixtureClientKind, fixtureClientVersion)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req
}

func (c *fixtureControlClient) ensureHello(ctx context.Context) error {
	c.once.Do(func() {
		req := newControlRequest(ctx, http.MethodGet, proto.ControlHelloPath, nil)
		req.Header.Set(proto.ControlInstanceHeader, c.providerID)
		res, err := c.httpClient.Do(req)
		if err != nil {
			c.helloErr = fmt.Errorf("control hello failed: %w", err)
			return
		}
		defer res.Body.Close()
		if res.StatusCode != http.StatusOK {
			var api conn.APIError
			_ = json.NewDecoder(res.Body).Decode(&api)
			c.helloErr = fmt.Errorf("GET %s: %s (%s)", proto.ControlHelloPath, res.Status, api.Code)
			return
		}
		var hello proto.ControlHello
		if err := json.NewDecoder(res.Body).Decode(&hello); err != nil {
			c.helloErr = fmt.Errorf("decode control hello: %w", err)
			return
		}
		instance := res.Header.Get(proto.ControlInstanceHeader)
		upgrade, err := proto.ValidateControlHello(
			proto.ControlProtocolHandshake(fixtureClientKind, fixtureClientVersion),
			hello,
			instance,
		)
		if err != nil {
			c.helloErr = err
			return
		}
		if upgrade != nil {
			c.helloErr = fmt.Errorf("control hello upgrade required: %+v", *upgrade)
			return
		}
		c.instanceID = instance
	})
	return c.helloErr
}

func (c *fixtureControlClient) do(req *http.Request) (*http.Response, error) {
	if err := c.ensureHello(req.Context()); err != nil {
		return nil, err
	}
	req.Header.Set(proto.ControlInstanceHeader, c.providerID)
	res, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	if got := res.Header.Get(proto.ControlInstanceHeader); got != c.instanceID {
		_ = res.Body.Close()
		return nil, fmt.Errorf("%s %s: %s = %q, want %q", req.Method, req.URL.Path, proto.ControlInstanceHeader, got, c.instanceID)
	}
	return res, nil
}

func sharedTransportRequest(ctx context.Context, path string, payload []byte) *http.Request {
	method := http.MethodGet
	if payload != nil {
		method = http.MethodPost
	}
	return newControlRequest(ctx, method, "/v1/conn"+path, payload)
}

func sharedTransportPost(ctx context.Context, client *fixtureControlClient, path string, value, out any) error {
	payload, err := json.Marshal(value)
	if err != nil {
		return err
	}
	req := sharedTransportRequest(ctx, path, payload)
	res, err := client.do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if out == nil && res.StatusCode == http.StatusNoContent {
		return nil
	}
	if out != nil && res.StatusCode == http.StatusOK {
		return json.NewDecoder(res.Body).Decode(out)
	}
	var api conn.APIError
	_ = json.NewDecoder(res.Body).Decode(&api)
	return fmt.Errorf("POST %s: %s (%s)", path, res.Status, api.Code)
}

func openSharedTransportStream(ctx context.Context, client *fixtureControlClient, kind conn.StreamKind, token string) (io.ReadWriteCloser, error) {
	req := sharedTransportRequest(ctx, "/stream/"+string(kind)+"?ticket="+url.QueryEscape(token), nil)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	res, err := client.do(req)
	if err != nil {
		return nil, err
	}
	if stream, ok := res.Body.(io.ReadWriteCloser); ok && res.StatusCode == http.StatusSwitchingProtocols && res.Header.Get("Upgrade") == "sshmon-bridge" {
		return stream, nil
	}
	_ = res.Body.Close()
	return nil, fmt.Errorf("invalid stream upgrade: %s", res.Status)
}

func readPTYSession(t *testing.T, wire io.Reader) {
	t.Helper()
	kind, data, err := frame.Read(wire)
	if err != nil || kind != proto.PTYFrameControl {
		t.Fatalf("PTY did not start with session control: frame %d, err=%v", kind, err)
	}
	var session conn.PTYSessionControlMessage
	if err := json.Unmarshal(data, &session); err != nil {
		t.Fatal(err)
	}
}
