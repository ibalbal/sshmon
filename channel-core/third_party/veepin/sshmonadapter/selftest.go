package sshmonadapter

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"

	"github.com/xen0bit/veepin/internal/ikev1"
	"github.com/xen0bit/veepin/internal/ikev2/esp"
	"github.com/xen0bit/veepin/internal/vlog"
)

// This fixture sends actual encoded IKE messages through memory, not UDP.
// Both peers are the SAME implementation. Success is not interoperability proof.
type memoryHandler struct {
	result *ikev1.Result
	err    error
}

func (h *memoryHandler) Established(r ikev1.Result) { h.result = &r }
func (h *memoryHandler) Failed(err error)           { h.err = err }

type MemoryPair struct {
	Client, Gateway       *esp.SA
	clientIKE, gatewayIKE *ikev1.Session
	Assigned              net.IP
	Messages              int
	closed                bool
}

func (p *MemoryPair) Close() {
	if p.closed {
		return
	}
	p.closed = true
	p.clientIKE.Close()
	p.gatewayIKE.Close()
}

func saFrom(r ikev1.Result) *esp.SA {
	return &esp.SA{SPIIn: r.InSPI, SPIOut: r.OutSPI,
		In:  esp.Transform{EncrID: r.EncrID, EncrKeyLn: r.EncrKeyLn, IntegID: r.IntegID, EncKey: r.InEncKey, IntegKey: r.InIntegKey},
		Out: esp.Transform{EncrID: r.EncrID, EncrKeyLn: r.EncrKeyLn, IntegID: r.IntegID, EncKey: r.OutEncKey, IntegKey: r.OutIntegKey},
	}
}

func NewMemoryPair(ctx context.Context, wrongGroupKey, wrongPassword bool) (*MemoryPair, error) {
	const secret = "SSHMon-local-fixture-PSK-only"
	const password = "SSHMon-local-fixture-password-only"
	type message struct {
		toServer bool
		body     []byte
	}
	wire := make(chan message, 128)
	send := func(server bool) func([]byte, bool) error {
		return func(body []byte, natt bool) error {
			// XAuth credentials must never appear in plaintext wire messages.
			if bytes.Contains(body, []byte(password)) {
				return errors.New("fixture detected plaintext XAuth password")
			}
			select {
			case wire <- message{server, append([]byte(nil), body...)}:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
	key := []byte(secret)
	pass := password
	if wrongGroupKey {
		key = []byte("incorrect-fixture-key")
	}
	if wrongPassword {
		pass = "incorrect-fixture-password"
	}
	clientHandler, gatewayHandler := &memoryHandler{}, &memoryHandler{}
	logger := vlog.Plain(io.Discard)
	client := ikev1.NewSession(ikev1.Config{
		Role: ikev1.Initiator, Mode: ikev1.ModeAggressive, Phase2: ikev1.Phase2RemoteAccess,
		PSK: key, GroupName: "sshmon-test", XAuth: &ikev1.XAuthConfig{Username: "test", Password: pass}, ModeCfg: true,
		LocalIP: net.IPv4(192, 0, 2, 2), PeerIP: net.IPv4(192, 0, 2, 1), LocalPort: 55001, PeerPort: 500,
		Send: send(true), Handler: clientHandler, Logger: logger,
	})
	gateway := ikev1.NewSession(ikev1.Config{
		Role: ikev1.Responder, Mode: ikev1.ModeAggressive, Phase2: ikev1.Phase2RemoteAccess,
		PSK: []byte(secret), GroupName: "sshmon-test", ModeCfg: true,
		XAuth: &ikev1.XAuthConfig{Authenticate: func(u, p string) bool { return u == "test" && p == password }},
		Assign: func() (ikev1.ModeCfgReply, error) {
			return ikev1.ModeCfgReply{Address: net.IPv4(10, 60, 0, 2), Netmask: net.IPv4(255, 255, 255, 0), DNS: []net.IP{net.IPv4(10, 60, 0, 1)}}, nil
		},
		LocalIP: net.IPv4(192, 0, 2, 1), PeerIP: net.IPv4(192, 0, 2, 2), LocalPort: 500, PeerPort: 55001,
		Send: send(false), Handler: gatewayHandler, Logger: logger,
	})
	success := false
	defer func() {
		if !success {
			client.Close()
			gateway.Close()
		}
	}()
	client.Start()
	count := 0
	for clientHandler.result == nil || gatewayHandler.result == nil {
		if clientHandler.err != nil {
			return nil, clientHandler.err
		}
		if gatewayHandler.err != nil {
			return nil, gatewayHandler.err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case msg := <-wire:
			count++
			if count > 64 {
				return nil, errors.New("fixture exceeded handshake message limit")
			}
			if msg.toServer {
				gateway.HandleInbound(msg.body)
			} else {
				client.HandleInbound(msg.body)
			}
		}
	}
	c, g := *clientHandler.result, *gatewayHandler.result
	if !c.NATT || !g.NATT || !c.Tunnel || !g.Tunnel || c.ModeCfg == nil || g.User != "test" {
		return nil, errors.New("fixture missing NAT-T, tunnel mode, address assignment or XAuth result")
	}
	success = true
	return &MemoryPair{Client: saFrom(c), Gateway: saFrom(g), clientIKE: client, gatewayIKE: gateway, Assigned: c.ModeCfg.Address, Messages: count}, nil
}

func (p *MemoryPair) RoundTrip(packet []byte) ([]byte, error) {
	if p.closed {
		return nil, errors.New("channel closed")
	}
	encrypted, err := p.Client.Encapsulate(packet, 4)
	if err != nil {
		return nil, err
	}
	plain, header, err := p.Gateway.Decapsulate(encrypted)
	if err != nil {
		return nil, err
	}
	if header != 4 {
		return nil, errors.New("incorrect inner IP protocol")
	}
	encrypted, err = p.Gateway.Encapsulate(plain, 4)
	if err != nil {
		return nil, err
	}
	plain, _, err = p.Client.Decapsulate(encrypted)
	return plain, err
}

type SelfTestResult struct {
	Transport                    string `json:"transport"`
	Handshakes                   int    `json:"handshakes"`
	IKEMessages                  int    `json:"ike_messages"`
	EncryptedRoundTrip           bool   `json:"encrypted_round_trip"`
	WrongPSKRejected             bool   `json:"wrong_psk_rejected"`
	WrongPasswordRejected        bool   `json:"wrong_password_rejected"`
	OverlappingAddressesIsolated bool   `json:"overlapping_addresses_isolated"`
	ClosedChannelIsolated        bool   `json:"closed_channel_isolated"`
}

func SelfTest(ctx context.Context) (SelfTestResult, error) {
	a, err := NewMemoryPair(ctx, false, false)
	if err != nil {
		return SelfTestResult{}, err
	}
	defer a.Close()
	b, err := NewMemoryPair(ctx, false, false)
	if err != nil {
		return SelfTestResult{}, err
	}
	defer b.Close()
	data := []byte("SSHMon private channel packet fixture")
	got, err := a.RoundTrip(data)
	if err != nil || !bytes.Equal(got, data) {
		return SelfTestResult{}, fmt.Errorf("encrypted packet round trip failed: %v", err)
	}
	if _, err := NewMemoryPair(ctx, true, false); !errors.Is(err, ikev1.ErrAuth) {
		return SelfTestResult{}, fmt.Errorf("wrong PSK not rejected as authentication: %v", err)
	}
	if _, err := NewMemoryPair(ctx, false, true); !errors.Is(err, ikev1.ErrAuth) {
		return SelfTestResult{}, fmt.Errorf("wrong XAuth password not rejected as authentication: %v", err)
	}
	encrypted, err := a.Client.Encapsulate(data, 4)
	if err != nil {
		return SelfTestResult{}, err
	}
	if _, _, err := b.Gateway.Decapsulate(encrypted); err == nil {
		return SelfTestResult{}, errors.New("packet crossed channel boundary")
	}
	if !a.Assigned.Equal(b.Assigned) {
		return SelfTestResult{}, errors.New("overlap fixture did not assign identical addresses")
	}
	a.Close()
	if _, err := a.RoundTrip(data); err == nil {
		return SelfTestResult{}, errors.New("closed channel accepted packet")
	}
	got, err = b.RoundTrip(data)
	if err != nil || !bytes.Equal(got, data) {
		return SelfTestResult{}, errors.New("closing one channel broke another")
	}
	return SelfTestResult{Transport: "memory (same implementation; no real gateway)", Handshakes: 2, IKEMessages: a.Messages + b.Messages, EncryptedRoundTrip: true, WrongPSKRejected: true, WrongPasswordRejected: true, OverlappingAddressesIsolated: true, ClosedChannelIsolated: true}, nil
}
