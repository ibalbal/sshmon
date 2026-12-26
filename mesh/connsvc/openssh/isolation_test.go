//go:build (darwin && !ios) || linux

package openssh

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	cryptosh "golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

var isolationModes = []struct {
	name string
	mode Mode
}{
	{"PTY", PTY}, {"Script", Script}, {"Command", Command}, {"SFTP", SFTP}, {"MasterOnly", MasterOnly},
}

func sshSettings(t *testing.T, ssh string, args ...string) map[string][]string {
	t.Helper()
	if len(args) < 2 || args[0] != "-F" {
		t.Fatalf("refusing to run ssh without an explicit config: %q", args)
	}
	cmd := exec.CommandContext(t.Context(), ssh, append([]string{"-G"}, args...)...)
	cmd.Env = []string{"HOME=" + os.Getenv("HOME"), "LC_ALL=C", "COLORTERM=local-only"}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("ssh -G %q: %v\n%s", args, err, out)
	}
	settings := make(map[string][]string)
	for line := range strings.Lines(string(out)) {
		key, value, ok := strings.Cut(strings.TrimSpace(line), " ")
		if ok {
			settings[key] = append(settings[key], value)
		}
	}
	return settings
}

func openSSHSupportsGSSAPI(t *testing.T, ssh string) bool {
	t.Helper()
	got := sshSettings(t, ssh, "-F", "/dev/null", "localhost")
	_, hasAuth := got["gssapiauthentication"]
	_, hasDelegate := got["gssapidelegatecredentials"]
	return hasAuth && hasDelegate
}

func checkIsolation(t *testing.T, ssh string, gssapi bool, args []string, alias string, allowColorterm bool) {
	t.Helper()
	got := sshSettings(t, ssh, args...)
	if gssapi && !slices.Equal(got["gssapidelegatecredentials"], []string{"no"}) {
		t.Fatalf("delegation=%q, args=%q", got["gssapidelegatecredentials"], args)
	}
	var wantSendEnv []string
	if allowColorterm {
		wantSendEnv = []string{"COLORTERM"}
	}
	if !slices.Equal(got["sendenv"], wantSendEnv) {
		t.Fatalf("sendenv=%q, want %q, args=%q", got["sendenv"], wantSendEnv, args)
	}
	var wantSetEnv []string
	if alias != "" {
		if !slices.Equal(got["host"], []string{alias}) ||
			(gssapi && !slices.Equal(got["gssapiauthentication"], []string{"yes"})) ||
			!slices.Equal(got["serveraliveinterval"], []string{"37"}) {
			t.Fatalf("missing alias settings for %s: %v", alias, got)
		}
		wantSetEnv = []string{"_="}
	}
	if !slices.Equal(got["setenv"], wantSetEnv) {
		t.Fatalf("setenv=%q, want %q, args=%q", got["setenv"], wantSetEnv, args)
	}
}

func writeIsolationFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

// Substitute only the two Include paths before ssh sees the staged file.
// On Linux ~ can resolve via getpwuid even with a private HOME.
func isolateIncludes(t *testing.T, path, user, system string) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	before, after, found := strings.Cut(string(data), "Include ~/.ssh/config /etc/ssh/ssh_config\n")
	if !found {
		t.Fatalf("unexpected alias config: %s", data)
	}
	writeIsolationFile(t, path, before+"Include "+configLiteral(user)+" "+configLiteral(system)+"\n"+after)
}

func jumpArguments(t *testing.T, path, ssh string) []string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	_, words, ok := strings.Cut(string(data), "\nexec "+shellWord(ssh)+" ")
	if !ok {
		t.Fatalf("missing ssh invocation in %s", path)
	}
	// Decode writeJumpScript's single-quoted words without executing the script.
	args := strings.Split(strings.TrimSuffix(words, "\n"), "' '")
	args[0] = strings.TrimPrefix(args[0], "'")
	args[len(args)-1] = strings.TrimSuffix(args[len(args)-1], "'")
	for i, word := range args {
		args[i] = strings.ReplaceAll(word, "'\\''", "'")
	}
	return args
}

func TestAliasIsolation(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	ssh := testOpenSSH(t)
	gssapi := openSSHSupportsGSSAPI(t, ssh)
	gssapiLines := ""
	if gssapi {
		gssapiLines = "GSSAPIAuthentication yes\nGSSAPIDelegateCredentials yes\n"
	}
	for _, fixture := range []struct {
		name, prefix string
	}{
		{"global", ""}, {"host", "Host target jump-a jump-b\n"}, {"match", "Match all\n"},
		{"final", "Match final all\n"}, {"nested", ""},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			dir := t.TempDir()
			user, system := filepath.Join(dir, "user"), filepath.Join(dir, "system")
			body := fixture.prefix + gssapiLines + "ServerAliveInterval 37\n" +
				"SetEnv PRIVATE=" + fixture.name + "\nSendEnv * COLORTERM AIRTTY_*\n"
			raw, other := user, system
			if fixture.name == "nested" {
				raw, other = system, user
				for _, name := range []string{"inner", "outer"} {
					path := filepath.Join(dir, name)
					writeIsolationFile(t, path, body)
					body = "Include " + configLiteral(path) + "\n"
				}
			}
			writeIsolationFile(t, other, "")
			writeIsolationFile(t, raw, body)
			got := sshSettings(t, ssh, "-F", raw, "-o", "HostName=127.0.0.1", "target")
			if (gssapi && !slices.Equal(got["gssapidelegatecredentials"], []string{"yes"})) ||
				!slices.Equal(got["setenv"], []string{"PRIVATE=" + fixture.name}) || !slices.Contains(got["sendenv"], "*") {
				t.Fatalf("unprotected config did not expose fixture: %v", got)
			}

			m, opts := prepareTestManager(t, ssh)
			opts.Target.Host, opts.Target.SSHConfigAlias = "127.0.0.1", "target"
			opts.Target.JumpChain = []conn.ConnectionHop{
				{ID: "a", Host: "127.0.0.2", Username: "first"}, {ID: "b", Host: "127.0.0.3", Username: "second"},
			}
			opts.JumpAliases = []string{"jump-a", "jump-b"}
			for _, tc := range isolationModes {
				t.Run(tc.name, func(t *testing.T) {
					opts.Mode, opts.Command = tc.mode, "true"
					inv, err := m.Prepare(t.Context(), opts)
					if err != nil {
						t.Fatal(err)
					}
					defer inv.Cleanup()
					if len(inv.Args) < 2 || inv.Args[0] != "-F" || filepath.Dir(filepath.Dir(inv.Args[1])) != m.dir {
						t.Fatalf("missing staged config: %q", inv.Args)
					}
					config := inv.Args[1]
					isolateIncludes(t, config, user, system)
					checkIsolation(t, ssh, gssapi, inv.Args, "target", true)
					for i, alias := range opts.JumpAliases {
						path := filepath.Join(filepath.Dir(config), fmt.Sprintf("hop-%d.sh", i))
						checkIsolation(t, ssh, gssapi, jumpArguments(t, path, ssh), alias, true)
					}
				})
			}

			t.Run("mixed_jump_alias_only", func(t *testing.T) {
				mixed := opts
				mixed.Mode = Script
				mixed.Target.SSHConfigAlias = ""
				mixed.JumpAliases = []string{"jump-a", ""}
				inv, err := m.Prepare(t.Context(), mixed)
				if err != nil {
					t.Fatal(err)
				}
				defer inv.Cleanup()
				if len(inv.Args) < 2 || inv.Args[0] != "-F" || inv.Args[1] != "/dev/null" {
					t.Fatalf("direct target should use /dev/null: %q", inv.Args)
				}
				stages, err := filepath.Glob(filepath.Join(m.dir, "stage-*"))
				if err != nil || len(stages) != 1 {
					t.Fatalf("stages = %q, %v", stages, err)
				}
				isolateIncludes(t, filepath.Join(stages[0], "config"), user, system)
				checkIsolation(t, ssh, gssapi, inv.Args, "", true)
				checkIsolation(t, ssh, gssapi, jumpArguments(t, filepath.Join(stages[0], "hop-0.sh"), ssh), "jump-a", true)
				checkIsolation(t, ssh, gssapi, jumpArguments(t, filepath.Join(stages[0], "hop-1.sh"), ssh), "", false)
			})
		})
	}
}

func TestDirectIsolation(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	ssh := testOpenSSH(t)
	gssapi := openSSHSupportsGSSAPI(t, ssh)
	m, opts := prepareTestManager(t, ssh)
	for _, tc := range isolationModes {
		t.Run(tc.name, func(t *testing.T) {
			opts.Mode, opts.Command = tc.mode, "true"
			inv, err := m.Prepare(t.Context(), opts)
			if err != nil {
				t.Fatal(err)
			}
			defer inv.Cleanup()
			checkIsolation(t, ssh, gssapi, inv.Args, "", true)
		})
	}
}

func TestReusedIsolation(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	ssh := testOpenSSH(t)
	gssapi := openSSHSupportsGSSAPI(t, ssh)
	m, opts := prepareTestManager(t, ssh)
	opts.Target.SSHConfigAlias = "target"
	opts.Mode = MasterOnly
	inv, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()

	// Publish the socket exactly as an authenticated master would. ssh -G
	// evaluates the multiplex client's options without opening a session.
	listener, err := net.Listen("unix", inv.ControlSocket)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if err := listener.Close(); err != nil {
			t.Error(err)
		}
	}()
	if err := os.Chmod(inv.ControlSocket, 0o600); err != nil {
		t.Fatal(err)
	}
	socket, err := os.Lstat(inv.ControlSocket)
	if err != nil {
		t.Fatal(err)
	}
	inv.Master.resolve(socket)
	for _, tc := range isolationModes {
		t.Run(tc.name, func(t *testing.T) {
			opts.Mode, opts.Command = tc.mode, "true"
			reused, err := m.Prepare(t.Context(), opts)
			if err != nil {
				t.Fatal(err)
			}
			defer reused.Cleanup()
			if !reused.Reused || reused.Master != inv.Master || reused.Args[1] != "/dev/null" {
				t.Fatal("expected authenticated master reuse without alias configuration")
			}
			checkIsolation(t, ssh, gssapi, reused.Args, "", tc.mode == PTY)
		})
	}
}

// serveEnvCaptureSSH accepts all "env" channel requests (simulating AcceptEnv *)
// and reports the exact env list received on each session channel.
func serveEnvCaptureSSH(t *testing.T, key cryptosh.Signer) (string, <-chan []string) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	config := &cryptosh.ServerConfig{NoClientAuth: true}
	config.AddHostKey(key)
	sessions := make(chan []string, 8)
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(30 * time.Second))
				server, channels, requests, err := cryptosh.NewServerConn(c, config)
				if err != nil {
					return
				}
				defer server.Close()
				go cryptosh.DiscardRequests(requests)
				for incoming := range channels {
					if incoming.ChannelType() != "session" {
						_ = incoming.Reject(cryptosh.UnknownChannelType, "unsupported")
						continue
					}
					ch, reqs, err := incoming.Accept()
					if err != nil {
						return
					}
					go func(ch cryptosh.Channel, reqs <-chan *cryptosh.Request) {
						defer ch.Close()
						var env []string
						for req := range reqs {
							switch req.Type {
							case "env":
								var kv struct{ Name, Value string }
								if err := cryptosh.Unmarshal(req.Payload, &kv); err == nil {
									env = append(env, kv.Name+"="+kv.Value)
								}
								_ = req.Reply(true, nil)
							case "pty-req":
								_ = req.Reply(true, nil)
							case "exec", "shell", "subsystem":
								_ = req.Reply(true, nil)
								sessions <- env
								_, _ = ch.SendRequest("exit-status", false, cryptosh.Marshal(struct{ Status uint32 }{}))
								return
							default:
								_ = req.Reply(false, nil)
							}
						}
					}(ch, reqs)
				}
			}(raw)
		}
	}()
	return listener.Addr().String(), sessions
}

func runOpenSSHDirectToFixture(t *testing.T, inv Invocation, term string, directDial bool) {
	t.Helper()
	runArgs := slices.Clone(inv.Args)
	if directDial {
		replaced := false
		for i, a := range runArgs {
			if strings.HasPrefix(a, "ProxyCommand=") {
				runArgs[i] = "ProxyCommand=none"
				replaced = true
				break
			}
		}
		if !replaced {
			t.Fatalf("master args missing ProxyCommand: %q", inv.Args)
		}
	}
	logPath := filepath.Join(t.TempDir(), "ssh.log")
	logFile, err := os.Create(logPath)
	if err != nil {
		t.Fatal(err)
	}
	defer logFile.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, inv.Executable, runArgs...)
	// Use a regular file (not a pipe) so ControlPersist's background master cannot
	// hold Go's exec stdio copy goroutines open after the foreground client exits.
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	cmd.Env = inv.Environment(term)
	if err := cmd.Run(); err != nil {
		out, _ := os.ReadFile(logPath)
		t.Fatalf("ssh %q failed: %v\n%s", runArgs, err, out)
	}
}

func readCapturedEnv(t *testing.T, sessions <-chan []string) []string {
	t.Helper()
	select {
	case env := <-sessions:
		return env
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for SSH session env capture")
		return nil
	}
}

func TestMultiplexReuseWireIsolation(t *testing.T) {
	ssh := testOpenSSH(t)
	for _, aliased := range []bool{false, true} {
		for _, tc := range []struct {
			name    string
			initial Mode
			reused  Mode
		}{
			{"MasterOnly_to_PTY", MasterOnly, PTY},
			{"Script_to_PTY", Script, PTY},
			{"PTY_to_Script", PTY, Script},
		} {
			subName := fmt.Sprintf("alias_%t/%s", aliased, tc.name)
			t.Run(subName, func(t *testing.T) {
				home := t.TempDir()
				t.Setenv("HOME", home)
				t.Setenv("COLORTERM", "local-only")
				t.Setenv("PRIVATE", "from-local-env")
				key := testHostKey(t)
				addr, sessions := serveEnvCaptureSSH(t, key)
				host, portStr, err := net.SplitHostPort(addr)
				if err != nil {
					t.Fatal(err)
				}
				port, err := strconv.Atoi(portStr)
				if err != nil {
					t.Fatal(err)
				}

				dir := t.TempDir()
				user, system := filepath.Join(dir, "user"), filepath.Join(dir, "system")
				writeIsolationFile(t, system, "")
				writeIsolationFile(t, user, "Host target\n  SetEnv PRIVATE=from-host\n  SendEnv * COLORTERM PRIVATE\nMatch final all\n  SetEnv FINAL_LEAK=1\n  SendEnv PRIVATE\n")

				m, opts := prepareTestManager(t, ssh)
				opts.Target = conn.ConnectionTarget{
					ServerID: "wire-iso",
					Host:     host,
					Port:     port,
					Username: "fixture",
				}
				if aliased {
					opts.Target.SSHConfigAlias = "target"
				}
				trustHost, trustPort, scope := conn.TrustName(opts.Target)
				if err := opts.Trust.AcceptWithScope(trustHost, trustPort, key.PublicKey(), false, scope); err != nil {
					t.Fatal(err)
				}

				wantEnv := func(mode Mode) []string {
					var want []string
					if mode == PTY {
						want = append(want, "COLORTERM=truecolor")
					}
					if aliased {
						want = append(want, "_=")
					}
					return want
				}
				termFor := func(mode Mode) string {
					if mode == PTY {
						return "xterm-256color"
					}
					return ""
				}

				opts.Mode = tc.initial
				first, err := m.Prepare(t.Context(), opts)
				if err != nil {
					t.Fatal(err)
				}
				defer first.Cleanup()
				if aliased {
					isolateIncludes(t, first.Args[1], user, system)
				}
				first.Master.PublishRoute(proto.RouteInfo{Kind: proto.RouteLAN})
				runOpenSSHDirectToFixture(t, first, termFor(tc.initial), true)
				if tc.initial != MasterOnly {
					if got := readCapturedEnv(t, sessions); !slices.Equal(got, wantEnv(tc.initial)) {
						t.Fatalf("initial %v wire env = %q, want %q", tc.initial, got, wantEnv(tc.initial))
					}
				}
				if !first.Master.Authenticated() {
					t.Fatal("initial OpenSSH master did not publish authenticated control socket")
				}

				opts.Mode = tc.reused
				second, err := m.Prepare(t.Context(), opts)
				if err != nil {
					t.Fatal(err)
				}
				defer second.Cleanup()
				if !second.Reused || second.Master != first.Master {
					t.Fatalf("expected reused ControlMaster for %v -> %v", tc.initial, tc.reused)
				}
				runOpenSSHDirectToFixture(t, second, termFor(tc.reused), false)
				if got := readCapturedEnv(t, sessions); !slices.Equal(got, wantEnv(tc.reused)) {
					t.Fatalf("reused %v wire env = %q, want %q", tc.reused, got, wantEnv(tc.reused))
				}
			})
		}
	}
}
