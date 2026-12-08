package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"syscall"
	"time"

	"sshmon/mesh/conn/bypass"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

func init() {
	_ = os.Setenv("QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING", "true")
}

func main() {
	signal.Ignore(syscall.SIGPIPE)
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(2)
	}

	subcmd := os.Args[1]
	args := os.Args[2:]

	switch subcmd {
	case "daemon":
		if err := runDaemonCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd daemon: %v\n", err)
			os.Exit(1)
		}
	case "dial-tcp":
		if err := runDialTCPCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd dial-tcp: %v\n", err)
			os.Exit(1)
		}
	case "dial-host-ssh":
		if err := runDialHostSSHCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd dial-host-ssh: %v\n", err)
			os.Exit(1)
		}
	case "direct-dial":
		if err := runDirectDialCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd direct-dial: %v\n", err)
			os.Exit(1)
		}
	case "stream-metrics":
		if err := runStreamMetricsCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd stream-metrics: %v\n", err)
			os.Exit(1)
		}
	case "attach-pty":
		code, err := runAttachPTYCmd(args)
		if err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd attach-pty: %v\n", err)
			if code == 0 {
				code = 1
			}
		}
		os.Exit(code)
	case "attach-sftp":
		if err := runAttachSFTPCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd attach-sftp: %v\n", err)
			os.Exit(1)
		}
	case "ssh-pty":
		code, err := runSSHPTYCmd(args)
		if err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd ssh-pty: %v\n", err)
			if code == 0 {
				code = 1
			}
		}
		os.Exit(code)
	case "ssh-sftp":
		if err := runSSHSFTPCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd ssh-sftp: %v\n", err)
			os.Exit(1)
		}
	case "ssh-monitor":
		if err := runSSHMonitorCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd ssh-monitor: %v\n", err)
			os.Exit(1)
		}
	case "ssh-exec":
		code, err := runSSHExecCmd(args)
		if err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd ssh-exec: %v\n", err)
			if code == 0 {
				code = 1
			}
		}
		os.Exit(code)
	case "-h", "--help", "help":
		printUsage()
	case "-v", "--version", "version":
		fmt.Println("sshmon-netd " + netd.DaemonVersion)
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand %q\n", subcmd)
		printUsage()
		os.Exit(2)
	}
}

func printUsage() {
	fmt.Fprintln(os.Stderr, `Usage:
  sshmon-netd daemon --state-dir <dir> --control-socket <sock> [--udp-port 0]
  sshmon-netd dial-tcp --control-socket <sock> --peer <nodeID> --target <host:port>
  sshmon-netd dial-host-ssh --control-socket <sock> --peer <nodeID>
  sshmon-netd direct-dial --target <host:port> [--timeout 30]
  sshmon-netd stream-metrics (--control-socket <sock> --peer <nodeID> | --local [--mode all|basic|slow])
  sshmon-netd attach-pty --control-socket <sock> --peer <nodeID> [--session-id <id>]
  sshmon-netd attach-sftp --control-socket <sock> --peer <nodeID>
  sshmon-netd ssh-pty --control-socket <sock> --ticket <token>
  sshmon-netd ssh-sftp --control-socket <sock> --ticket <token>
  sshmon-netd ssh-monitor --control-socket <sock> --ticket <token>
  sshmon-netd ssh-exec --control-socket <sock> --ticket <token>`)
}

const darwinSocketFallbackThresholdBytes = 100

// resolveDarwinControlSocketPath mirrors Swift DaemonSocketPathResolver so
// LaunchAgent-managed `sshmon-netd daemon` uses the exact same short socket path
// with macOS 104-byte sockaddr_un.sun_path protection.
func joinPOSIXPrefix(homeDir string, suffix string) string {
	trimmed := strings.TrimRight(homeDir, "/")
	if trimmed == "" {
		if strings.HasPrefix(homeDir, "/") {
			return "/" + suffix
		}
		return ""
	}
	return trimmed + "/" + suffix
}

func resolveDarwinControlSocketPath(homeDir string, uid int) string {
	if primary := joinPOSIXPrefix(homeDir, "Library/Application Support/"+proto.BrandDisplayName+"/run/"+proto.ControlSocketName); primary != "" && !strings.ContainsRune(primary, 0) && len(primary) < darwinSocketFallbackThresholdBytes {
		return primary
	}
	if caches := joinPOSIXPrefix(homeDir, "Library/Caches/"+proto.BrandDisplayName+"/"+proto.ControlSocketName); caches != "" && !strings.ContainsRune(caches, 0) && len(caches) < darwinSocketFallbackThresholdBytes {
		return caches
	}
	return fmt.Sprintf("/tmp/at-%d/%s", uid, proto.ControlSocketName)
}

func resolveDarwinDefaultStateDir(homeDir string) string {
	return joinPOSIXPrefix(homeDir, "Library/Application Support/"+proto.BrandDisplayName+"/mesh")
}

func runDaemonCmd(args []string) error {
	fs := flag.NewFlagSet("daemon", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	stateDir := fs.String("state-dir", "", "State directory (0700)")
	controlSocket := fs.String("control-socket", "", "Unix control socket path (0600)")
	udpPort := fs.Int("udp-port", 0, "UDP listen port (0 = dynamic)")
	watchPPID := fs.Int("watch-ppid", 0, "Legacy optional parent PID watchdog (0 = disabled / detached)")
	stun1 := fs.String("stun-addr-1", "", "Optional override for primary STUN host:port")
	stun2 := fs.String("stun-addr-2", "", "Optional override for secondary STUN host:port")
	if err := fs.Parse(args); err != nil {
		return err
	}
	resolvedStateDir := strings.TrimSpace(*stateDir)
	resolvedControlSocket := strings.TrimSpace(*controlSocket)
	if runtime.GOOS == "darwin" && (resolvedStateDir == "" || resolvedControlSocket == "") {
		if homeDir, err := os.UserHomeDir(); err == nil && homeDir != "" {
			if resolvedStateDir == "" {
				resolvedStateDir = resolveDarwinDefaultStateDir(homeDir)
			}
			if resolvedControlSocket == "" {
				resolvedControlSocket = resolveDarwinControlSocketPath(homeDir, os.Getuid())
			}
		}
	}
	if resolvedStateDir == "" || resolvedControlSocket == "" {
		return errors.New("--state-dir and --control-socket are required")
	}

	d, err := netd.NewDaemon(netd.Config{
		StateDir:      resolvedStateDir,
		ControlSocket: resolvedControlSocket,
		UDPPort:       *udpPort,
		STUNAddr1:     *stun1,
		STUNAddr2:     *stun2,
	})
	if err != nil {
		return err
	}
	if err := d.Start(); err != nil {
		_ = d.Close()
		return err
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	stopWatchdog := make(chan struct{})
	defer close(stopWatchdog)
	if *watchPPID > 0 {
		startParentWatchdog(*watchPPID, stopWatchdog, d.RequestShutdown)
	}

	select {
	case <-sigCh:
	case <-d.ShutdownCh():
	}
	signal.Stop(sigCh)
	return d.Close()
}

func runDialTCPCmd(args []string) error {
	fs := flag.NewFlagSet("dial-tcp", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	peerID := fs.String("peer", "", "Target peer node ID")
	target := fs.String("target", "", "Destination host:port on peer subnet")
	if err := fs.Parse(args); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return netd.RunDialTCP(ctx, *controlSocket, *peerID, *target, os.Stdin, os.Stdout)
}

func runDialHostSSHCmd(args []string) error {
	fs := flag.NewFlagSet("dial-host-ssh", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	peerID := fs.String("peer", "", "Target peer node ID")
	if err := fs.Parse(args); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return netd.RunDialHostSSH(ctx, *controlSocket, *peerID, os.Stdin, os.Stdout)
}

func runDirectDialCmd(args []string) error {
	fs := flag.NewFlagSet("direct-dial", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	target := fs.String("target", "", "Destination host:port to dial directly bypassing TUN")
	timeout := fs.Int("timeout", 30, "TCP dial timeout in seconds")
	if err := fs.Parse(args); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return bypass.RunDirectDial(ctx, *target, *timeout, os.Stdin, os.Stdout)
}

func runStreamMetricsCmd(args []string) error {
	fs := flag.NewFlagSet("stream-metrics", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	peerID := fs.String("peer", "", "Target peer node ID")
	local := fs.Bool("local", false, "Stream local host SM2 metrics directly to stdout")
	mode := fs.String("mode", "all", "Local stream mode: all, basic, or slow")
	if err := fs.Parse(args); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if *local {
		return netd.StreamMetricsMode(ctx, os.Stdout, time.Second, *mode)
	}
	return netd.RunStreamMetrics(ctx, *controlSocket, *peerID, os.Stdout)
}

func generatePTYSessionID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err == nil {
		return "pty-" + hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("pty-%d", time.Now().UnixNano())
}

func runAttachPTYCmd(args []string) (int, error) {
	fs := flag.NewFlagSet("attach-pty", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	peerID := fs.String("peer", "", "Target peer node ID")
	sessionID := fs.String("session-id", "", "Persistent resumable PTY session ID (auto-generated if omitted)")
	if err := fs.Parse(args); err != nil {
		return 2, err
	}

	resolvedSessionID := strings.TrimSpace(*sessionID)
	if resolvedSessionID == "" {
		resolvedSessionID = generatePTYSessionID()
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return netd.RunAttachPTYWithSession(ctx, *controlSocket, *peerID, resolvedSessionID, os.Stdin, os.Stdout)
}

func runAttachSFTPCmd(args []string) error {
	fs := flag.NewFlagSet("attach-sftp", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	peerID := fs.String("peer", "", "Target peer node ID")
	if err := fs.Parse(args); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return netd.RunAttachSFTP(ctx, *controlSocket, *peerID, os.Stdin, os.Stdout)
}

func runSSHPTYCmd(args []string) (int, error) {
	fs := flag.NewFlagSet("ssh-pty", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	ticket := fs.String("ticket", "", "Single-use native SSH session ticket")
	if err := fs.Parse(args); err != nil {
		return 2, err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	return netd.RunSSHPTY(ctx, *controlSocket, *ticket, os.Stdin, os.Stdout)
}

func runSSHSFTPCmd(args []string) error {
	fs := flag.NewFlagSet("ssh-sftp", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	ticket := fs.String("ticket", "", "Single-use native SSH session ticket")
	if err := fs.Parse(args); err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	return netd.RunSSHSFTP(ctx, *controlSocket, *ticket, os.Stdin, os.Stdout)
}

func runSSHMonitorCmd(args []string) error {
	fs := flag.NewFlagSet("ssh-monitor", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	ticket := fs.String("ticket", "", "Single-use native SSH session ticket")
	if err := fs.Parse(args); err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	return netd.RunSSHMonitor(ctx, *controlSocket, *ticket, os.Stdin, os.Stdout)
}

func runSSHExecCmd(args []string) (int, error) {
	fs := flag.NewFlagSet("ssh-exec", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	controlSocket := fs.String("control-socket", "", "Unix control socket path")
	ticket := fs.String("ticket", "", "Single-use native SSH session ticket")
	if err := fs.Parse(args); err != nil {
		return 2, err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	return netd.RunSSHExec(ctx, *controlSocket, *ticket, os.Stdout, os.Stderr)
}
