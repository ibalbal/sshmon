package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"syscall"
	"time"

	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

func init() {
	_ = os.Setenv("QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING", "true")
}

func main() {
	signal.Ignore(syscall.SIGPIPE)
	if runOpenSSHHelper() {
		return
	}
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
	case "stream-metrics":
		if err := runStreamMetricsCmd(args); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd stream-metrics: %v\n", err)
			os.Exit(1)
		}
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

func runOpenSSHHelper() bool {
	if !openssh.HasHelperToken() {
		return false
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if openssh.IsAskpass(os.Args) {
		if err := openssh.RunAskpass(ctx, os.Args[1], os.Stdout); err != nil {
			os.Exit(1)
		}
		return true
	}
	if len(os.Args) == 4 && os.Args[1] == "direct-dial" && !strings.HasPrefix(os.Args[2], "-") && !strings.HasPrefix(os.Args[3], "-") {
		if err := openssh.RunDial(ctx, os.Stdin, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "sshmon-netd direct-dial: %v\n", err)
			os.Exit(1)
		}
		return true
	}
	return false
}

func printUsage() {
	fmt.Fprintln(os.Stderr, `Usage:
  sshmon-netd daemon --state-dir <dir> --control-socket <sock> [--udp-port 0]
  sshmon-netd stream-metrics --local [--mode all|basic|slow]`)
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

func runStreamMetricsCmd(args []string) error {
	fs := flag.NewFlagSet("stream-metrics", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	local := fs.Bool("local", false, "Stream local host SM2 metrics directly to stdout")
	mode := fs.String("mode", "all", "Local stream mode: all, basic, or slow")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if !*local {
		return errors.New("--local is required")
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	return netd.StreamMetricsMode(ctx, os.Stdout, time.Second, *mode)
}
