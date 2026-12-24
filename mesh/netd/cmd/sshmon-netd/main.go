package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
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
			os.Exit(daemonExitCode(err))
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
  sshmon-netd daemon --state-dir <dir> --control-socket <sock> [--udp-port 0] [--lock-wait 10s|forever] [--exit-with-parent]
  sshmon-netd stream-metrics --local [--mode all|basic|slow]`)
}

const darwinSocketFallbackThresholdBytes = 100

// resolveDarwinControlSocketPath mirrors Swift AirTTYDataPaths (socket tiers) so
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

// errDefaultPathsInTest stops a test from running netd on the user's default
// state directory and socket: tests pass both paths.
var errDefaultPathsInTest = errors.New("netd daemon under go test needs --state-dir and --control-socket")

func runDaemonCmd(args []string) (err error) {
	// One signal owner for the whole daemon command, armed before the lock
	// wait and before Start. A signal while waiting abandons the lock; once
	// this process owns the daemon, the same signal Closes it.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	fs := flag.NewFlagSet("daemon", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	stateDir := fs.String("state-dir", "", "State directory (0700)")
	controlSocket := fs.String("control-socket", "", "Unix control socket path (0600)")
	udpPort := fs.Int("udp-port", 0, "UDP listen port (0 = dynamic)")
	stun1 := fs.String("stun-addr-1", "", "Optional override for primary STUN host:port")
	stun2 := fs.String("stun-addr-2", "", "Optional override for secondary STUN host:port")
	lockWait := lockWaitFlag(defaultLockWait)
	fs.Var(&lockWait, "lock-wait", "How long to wait for the state directory lock: a duration, or forever")
	exitWithParent := fs.Bool("exit-with-parent", false, "Shut down when stdin reaches EOF (the parent closed its end of the pipe)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	resolvedStateDir := strings.TrimSpace(*stateDir)
	resolvedControlSocket := strings.TrimSpace(*controlSocket)
	if (resolvedStateDir == "" || resolvedControlSocket == "") && testing.Testing() {
		return errDefaultPathsInTest
	}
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

	// The image this process runs, recorded before NewDaemon waits for the
	// lock: a file replaced during the wait is a replacement.
	executable, err := resolvedExecutable()
	if err != nil {
		return err
	}
	image, err := netd.StatExecutableImage(executable)
	if err != nil {
		return err
	}
	d, err := netd.NewDaemon(ctx, netd.Config{
		StateDir:      resolvedStateDir,
		ControlSocket: resolvedControlSocket,
		UDPPort:       *udpPort,
		STUNAddr1:     *stun1,
		STUNAddr2:     *stun2,
		LockWait:      time.Duration(lockWait),
		Executable:    image,
	})
	if err != nil {
		// Signal before a daemon exists: the lock wait was abandoned.
		// Start never ran, so this is a clean exit.
		if errors.Is(err, context.Canceled) {
			return nil
		}
		return err
	}
	// One Close for every path that owns a daemon. A Start error is the
	// process result; Close's error is used only when Start returned nil.
	defer func() {
		closeErr := d.Close()
		if err != nil {
			return
		}
		if closeErr != nil {
			err = closeErr
			return
		}
		if d.BinaryReplaced() {
			err = netd.ErrBinaryReplaced
		}
	}()
	// The lock is ours. A signal that arrived while the daemon was built
	// shuts it down before Start publishes the socket. Start has not
	// returned an error, because it has not been called.
	if ctx.Err() != nil {
		return nil
	}
	if err = d.Start(); err != nil {
		return err
	}
	if *exitWithParent {
		go func() {
			// Any outcome of reading the pipe, EOF or error, means the parent is gone.
			_, _ = io.Copy(io.Discard, os.Stdin)
			d.RequestShutdown()
		}()
	}

	select {
	case <-ctx.Done():
	case <-d.ShutdownCh():
	}
	return nil
}

// resolvedExecutable is the file this process runs, which netd watches for
// replacement.
func resolvedExecutable() (string, error) {
	path, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("locate executable: %w", err)
	}
	if path, err = filepath.EvalSymlinks(path); err != nil {
		return "", fmt.Errorf("resolve executable: %w", err)
	}
	return path, nil
}

// defaultLockWait covers the previous instance's Close when a start overlaps it.
const defaultLockWait = 10 * time.Second

// lockWaitFlag parses --lock-wait: a Go duration, or "forever".
type lockWaitFlag time.Duration

func (f *lockWaitFlag) String() string {
	if time.Duration(*f) == netd.LockWaitForever {
		return "forever"
	}
	return time.Duration(*f).String()
}

func (f *lockWaitFlag) Set(raw string) error {
	if raw == "forever" {
		*f = lockWaitFlag(netd.LockWaitForever)
		return nil
	}
	wait, err := time.ParseDuration(raw)
	if err != nil || wait < 0 {
		return fmt.Errorf("want a non-negative duration or forever, got %q", raw)
	}
	*f = lockWaitFlag(wait)
	return nil
}

// daemonExitCode gives two exits their own status: another netd still owns the
// state directory after the lock wait (75), and a replaced executable
// restarting (76), which launchd and the App answer by starting it again.
func daemonExitCode(err error) int {
	switch {
	case errors.Is(err, netd.ErrStateDirLocked):
		return netd.ExitCodeStateDirLocked
	case errors.Is(err, netd.ErrBinaryReplaced):
		return netd.ExitCodeBinaryReplaced
	}
	return 1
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
