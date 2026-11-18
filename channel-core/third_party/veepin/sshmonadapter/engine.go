// Package sshmonadapter is SSHMon's local adapter, not upstream veepin code.
// It deliberately bypasses the public TUN/route/DNS configuration facade.
package sshmonadapter

import (
	"context"
	"errors"
	"io"
	"net"
	"sync"

	"github.com/xen0bit/veepin/internal/cisco"
	"github.com/xen0bit/veepin/internal/vlog"
)

type Config struct {
	Gateway           net.IP
	IKEPort, NATTPort int
	Group, Username   string
	GroupPSK          []byte
	Password          string
}

type Info struct {
	Address net.IP
	DNS     []net.IP
}

// Device exchanges complete IP packets with a private stack, never a host TUN.
type Device interface {
	io.ReadWriteCloser
}

type Engine struct {
	client *cisco.Client
	device Device
	once   sync.Once
}

func Open(ctx context.Context, cfg Config, device Device) (*Engine, Info, error) {
	if cfg.Gateway.To4() == nil || cfg.Group == "" || cfg.Username == "" || len(cfg.GroupPSK) == 0 || cfg.Password == "" {
		_ = device.Close()
		return nil, Info{}, errors.New("gateway IPv4, group, group PSK and XAuth credentials are required")
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero})
	if err != nil {
		_ = device.Close()
		return nil, Info{}, err
	}
	ikePort := cfg.IKEPort
	if ikePort == 0 {
		ikePort = 500
	}
	var localIP net.IP
	if route, e := net.DialUDP("udp4", nil, &net.UDPAddr{IP: cfg.Gateway, Port: ikePort}); e == nil {
		localIP = route.LocalAddr().(*net.UDPAddr).IP
		_ = route.Close()
	}
	client := cisco.NewClient(conn, device, cisco.ClientConfig{
		ServerIP: cfg.Gateway, LocalIP: localIP, IKEPort: cfg.IKEPort, NATTPort: cfg.NATTPort,
		Group: cfg.Group, GroupPSK: cfg.GroupPSK, Username: cfg.Username, Password: cfg.Password,
		MTU: 1280, Logger: vlog.Plain(io.Discard),
	})
	engine := &Engine{client: client, device: device}
	nc, err := client.Handshake(ctx)
	if err != nil {
		engine.Close()
		return nil, Info{}, err
	}
	if nc.AssignedIP.To4() == nil {
		engine.Close()
		return nil, Info{}, errors.New("gateway did not assign an IPv4 address")
	}
	return engine, Info{Address: nc.AssignedIP, DNS: nc.DNS}, nil
}

func (e *Engine) Probe(ctx context.Context) error { return e.client.Probe(ctx) }

func (e *Engine) Close() error {
	e.once.Do(func() { _ = e.client.Close(); _ = e.device.Close() })
	return nil
}
