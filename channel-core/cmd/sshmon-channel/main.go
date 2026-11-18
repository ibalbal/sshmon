package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/xen0bit/veepin/sshmonadapter"
	"sshmon/channelcore/internal/probe"
)

func emit(stage string, fields map[string]any) {
	if fields == nil {
		fields = map[string]any{}
	}
	fields["stage"] = stage
	_ = json.NewEncoder(os.Stdout).Encode(fields)
}

func main() {
	if err := run(); err != nil {
		emit("failed", map[string]any{"message": err.Error()})
		os.Exit(1)
	}
}

func run() error {
	if len(os.Args) < 2 {
		return errors.New("usage: sshmon-channel self-test | probe --config FILE --target IPv4 [--port 22] | probe --config FILE --handshake-only")
	}
	parent, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	switch os.Args[1] {
	case "self-test":
		ctx, cancel := context.WithTimeout(parent, 10*time.Second)
		defer cancel()
		result, err := sshmonadapter.SelfTest(ctx)
		if err != nil {
			return err
		}
		emit("self_test_passed", map[string]any{"result": result, "real_gateway_verified": false, "udp_verified": false})
		return nil
	case "probe":
		return runProbe(parent, os.Args[2:])
	default:
		return errors.New("unknown command; use self-test or probe")
	}
}

func runProbe(parent context.Context, args []string) error {
	flags := flag.NewFlagSet("probe", flag.ContinueOnError)
	config := flags.String("config", "", "private JSON file; use - for stdin")
	macService := flags.String("mac-service", "", "read macOS Cisco IPSec metadata and prompt locally for secrets")
	target := flags.String("target", "", "inner IPv4 address (hostnames intentionally refused)")
	port := flags.Uint("port", 22, "inner TCP port")
	timeout := flags.Duration("timeout", 20*time.Second, "total probe timeout, at most 2m")
	handshakeOnly := flags.Bool("handshake-only", false, "check VPN negotiation and DPD only; no inner traffic proof")
	ping := flags.Bool("ping", false, "send ICMP echo instead of reading an SSH identification")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || (*config == "") == (*macService == "") || *port == 0 || *port > 65535 || *timeout <= 0 || *timeout > 2*time.Minute {
		return errors.New("require exactly one of --config / --mac-service, a valid port and a timeout in (0, 2m]")
	}
	var profile probe.Profile
	var err error
	if *macService != "" {
		profile, err = probe.MacServiceProfile(parent, *macService)
		if err != nil {
			return err
		}
		emit("mac_profile_loaded", map[string]any{"service": *macService, "protocol": "cisco-ipsec-xauth", "secrets_read": false})
		if profile.Group == "" {
			profile.Group, err = probe.Prompt(parent, "IPSec 组名称：", false)
			if err != nil {
				return err
			}
		}
		if profile.Username == "" {
			profile.Username, err = probe.Prompt(parent, "XAuth 账号：", false)
			if err != nil {
				return err
			}
		}
		if !*handshakeOnly && *target == "" {
			*target, err = probe.Prompt(parent, "通道内服务器 IPv4：", false)
			if err != nil {
				return err
			}
		}
	}
	targetIP := net.ParseIP(*target).To4()
	if !*handshakeOnly && targetIP == nil {
		return errors.New("--target must be an inner IPv4 address; or explicitly use --handshake-only")
	}
	if *handshakeOnly && (*target != "" || *ping) {
		return errors.New("--handshake-only cannot be combined with --target or --ping")
	}
	if *macService == "" {
		profile, err = probe.ReadProfile(*config, os.Stdin)
		if err != nil {
			return err
		}
	} else {
		profile.GroupPSK, err = probe.Prompt(parent, "IPSec 共享密钥（隐藏输入）：", true)
		if err != nil {
			return err
		}
		profile.Password, err = probe.Prompt(parent, "XAuth 密码（隐藏输入）：", true)
		if err != nil {
			return err
		}
		if profile.Group == "" || profile.Username == "" || profile.GroupPSK == "" || profile.Password == "" {
			return errors.New("group, username and both secrets must be nonempty")
		}
	}
	// No secret is accepted in process arguments or emitted in protocol logs.
	ctx, cancel := context.WithTimeout(parent, *timeout)
	defer cancel()
	gateway := net.ParseIP(profile.Gateway).To4()
	if gateway == nil {
		emit("resolving_gateway", nil)
		addresses, err := net.DefaultResolver.LookupIP(ctx, "ip4", profile.Gateway)
		if err != nil {
			return errors.New(profile.Redact(err))
		}
		if len(addresses) == 0 {
			return errors.New("gateway has no IPv4 address")
		}
		gateway = addresses[0].To4()
	}
	emit("vpn_authenticating", map[string]any{"protocol": "cisco-ipsec-xauth"})
	device := probe.NewPacketDevice()
	engine, info, err := sshmonadapter.Open(ctx, sshmonadapter.Config{Gateway: gateway, Group: profile.Group, Username: profile.Username, GroupPSK: []byte(profile.GroupPSK), Password: profile.Password, IKEPort: profile.IKEPort, NATTPort: profile.NATTPort}, device)
	if err != nil {
		return errors.New(profile.Redact(err))
	}
	defer engine.Close()
	emit("vpn_ready", map[string]any{"address": info.Address.String(), "inner_data_verified": false})
	if *handshakeOnly {
		if err := engine.Probe(ctx); err != nil {
			return errors.New(profile.Redact(err))
		}
		emit("vpn_control_verified", map[string]any{"inner_data_verified": false})
		return nil
	}
	if *ping {
		rtt, err := probe.Ping(ctx, device, info.Address, targetIP)
		if err != nil {
			return errors.New(profile.Redact(err))
		}
		emit("inner_icmp_verified", map[string]any{"rtt_ms": float64(rtt.Microseconds()) / 1000})
		return nil
	}
	result, err := probe.TCPBanner(ctx, device, info.Address, targetIP, uint16(*port))
	if err != nil {
		emit("inner_tcp_result", map[string]any{"connected": result.Connected, "ssh_identification_verified": false})
		return fmt.Errorf("inner service probe: %s", profile.Redact(err))
	}
	emit("inner_ssh_identification_verified", map[string]any{"connected": result.Connected, "banner": result.SSHBanner, "ssh_login_verified": false})
	return nil
}
