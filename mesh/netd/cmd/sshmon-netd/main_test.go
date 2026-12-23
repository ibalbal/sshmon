package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestResolveDarwinControlSocketPathBoundaries(t *testing.T) {
	// Fixed primary overhead for /Users/<user>/Library/Application Support/AirTTY/run/c.sock is 53 bytes.
	user46 := strings.Repeat("a", 46)
	got46 := resolveDarwinControlSocketPath("/Users/"+user46, 501)
	if len(got46) != 99 || !strings.HasSuffix(got46, "/Library/Application Support/AirTTY/run/c.sock") {
		t.Fatalf("46B username should stay on primary (99B), got %q (%dB)", got46, len(got46))
	}

	user47 := strings.Repeat("a", 47)
	got47 := resolveDarwinControlSocketPath("/Users/"+user47, 501)
	if !strings.HasSuffix(got47, "/Library/Caches/AirTTY/c.sock") || len(got47) != 83 {
		t.Fatalf("47B username (100B primary) should fall back to Caches (83B), got %q (%dB)", got47, len(got47))
	}

	// 50B ASCII username -> 103B primary (exact sun_path - 1) must trigger < 100 fallback.
	user50 := strings.Repeat("u", 50)
	got50 := resolveDarwinControlSocketPath("/Users/"+user50, 501)
	if !strings.HasSuffix(got50, "/Library/Caches/AirTTY/c.sock") || len(got50) != 86 {
		t.Fatalf("50B username (103B primary) should fall back to Caches (86B), got %q (%dB)", got50, len(got50))
	}

	// Fixed Caches overhead is 36 bytes: 63B -> 99B stays in Caches, 64B -> 100B falls back to /tmp/at-<uid>/c.sock.
	user63 := strings.Repeat("c", 63)
	got63 := resolveDarwinControlSocketPath("/Users/"+user63, 501)
	if !strings.HasSuffix(got63, "/Library/Caches/AirTTY/c.sock") || len(got63) != 99 {
		t.Fatalf("63B username should stay in Caches (99B), got %q (%dB)", got63, len(got63))
	}

	user64 := strings.Repeat("c", 64)
	got64 := resolveDarwinControlSocketPath("/Users/"+user64, 501)
	if got64 != "/tmp/at-501/c.sock" {
		t.Fatalf("64B username should fall back to /tmp/at-501/c.sock, got %q", got64)
	}

	// 16 CJK characters = 48 UTF-8 bytes -> 53 + 48 = 101B >= 100B -> Caches fallback.
	cjk16 := strings.Repeat("测", 16)
	gotCJK := resolveDarwinControlSocketPath("/Users/"+cjk16, 501)
	if !strings.HasSuffix(gotCJK, "/Library/Caches/AirTTY/c.sock") {
		t.Fatalf("16 CJK rune username (48 UTF-8B, 101B primary) should fall back to Caches, got %q (%dB)", gotCJK, len(gotCJK))
	}

	// Embedded NUL byte must be rejected and fall back to /tmp/at-<uid>/c.sock.
	if gotNul := resolveDarwinControlSocketPath("/Users/bad\x00user", 501); gotNul != "/tmp/at-501/c.sock" {
		t.Fatalf("NUL byte home dir must fall back to /tmp/at-501/c.sock, got %q", gotNul)
	}
}

func TestStandaloneDirectDialRemoved(t *testing.T) {
	const child = "AIRTTY_TEST_STANDALONE_DIRECT_DIAL"
	if os.Getenv(child) == "true" {
		os.Args = []string{os.Args[0], "direct-dial", "--target", "invalid-address"}
		main()
		return
	}

	for _, test := range []struct{ name, helperToken string }{
		{name: "without helper token"},
		{name: "with helper token", helperToken: "fixture-token"},
	} {
		t.Run(test.name, func(t *testing.T) {
			cmd := exec.Command(os.Args[0], "-test.run=^TestStandaloneDirectDialRemoved$")
			cmd.Env = append(os.Environ(), child+"=true", "AIRTTY_HELPER_TOKEN="+test.helperToken, "AIRTTY_CONTROL_SOCKET=")
			output, err := cmd.CombinedOutput()
			var status *exec.ExitError
			if !errors.As(err, &status) || status.ExitCode() != 2 ||
				!strings.Contains(string(output), `unknown subcommand "direct-dial"`) {
				t.Fatalf("standalone direct-dial = %v, output %q", err, output)
			}
		})
	}
}

func TestStreamMetricsLocal(t *testing.T) {
	const childMode = "AIRTTY_TEST_LOCAL_METRICS_MODE"
	if mode := os.Getenv(childMode); mode != "" {
		os.Args = []string{os.Args[0], "stream-metrics", "--local", "--mode", mode}
		main()
		return
	}

	for _, test := range []struct{ mode, firstKind string }{
		{mode: "basic", firstKind: "basic"},
		{mode: "slow", firstKind: "volumes"},
	} {
		t.Run(test.mode, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestStreamMetricsLocal$")
			cmd.Env = append(os.Environ(), childMode+"="+test.mode, "AIRTTY_HELPER_TOKEN=")
			cmd.Stderr = os.Stderr
			stdout, err := cmd.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			defer func() {
				cancel()
				_ = cmd.Wait()
			}()

			line, err := bufio.NewReader(stdout).ReadString('\n')
			raw, hasPrefix := strings.CutPrefix(line, "SM2\t")
			if err != nil || !hasPrefix {
				t.Fatalf("local metrics line = %q, err = %v", line, err)
			}
			var metrics struct {
				Kind      string   `json:"kind"`
				Sequence  *int64   `json:"sequence"`
				Uptime    *float64 `json:"uptime"`
				BootID    string   `json:"bootID"`
				CoreCount int      `json:"coreCount"`
			}
			if err := json.Unmarshal([]byte(raw), &metrics); err != nil {
				t.Fatalf("decode local metrics: %v", err)
			}
			if metrics.Kind != test.firstKind || metrics.Sequence == nil || *metrics.Sequence != 0 ||
				metrics.Uptime == nil || *metrics.Uptime < 0 || metrics.BootID == "" ||
				(test.mode == "basic" && metrics.CoreCount <= 0) {
				t.Fatalf("unexpected first %s metrics frame: %s", test.mode, raw)
			}
		})
	}
}

// netd has one parent lifecycle: stdin EOF (--exit-with-parent). The legacy
// parent-PID watchdog is gone.
func TestWatchPPIDFlagIsGone(t *testing.T) {
	dir := t.TempDir()
	err := runDaemonCmd([]string{"--state-dir", dir, "--control-socket", dir + "/c.sock", "--lock-wait", "0s", "--watch-ppid", "1"})
	if err == nil || !strings.Contains(err.Error(), "flag provided but not defined: -watch-ppid") {
		t.Fatalf("--watch-ppid = %v; want an undefined flag", err)
	}
}

// A test never runs netd on the user's default state directory or socket:
// without both paths the daemon command refuses to start under go test.
func TestDaemonCommandRefusesDefaultPathsInTests(t *testing.T) {
	for _, args := range [][]string{nil, {"--state-dir", t.TempDir()}, {"--control-socket", t.TempDir() + "/c.sock"}} {
		err := runDaemonCmd(args)
		if !errors.Is(err, errDefaultPathsInTest) {
			t.Fatalf("daemon %v = %v; want errDefaultPathsInTest", args, err)
		}
	}
}
