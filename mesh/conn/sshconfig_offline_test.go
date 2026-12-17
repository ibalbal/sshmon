package conn

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

func TestOfflineEngineOptionsConfig(t *testing.T) {
	binary, err := exec.LookPath("ssh")
	if err != nil {
		t.Skip("OpenSSH unavailable")
	}
	dir := t.TempDir()
	include := filepath.Join(dir, "nested config")
	config := filepath.Join(dir, "ssh_config")
	writeEngineConfig(t, config, fmt.Sprintf(`
CanonicalizeHostname always
CanonicalDomains canonical.invalid
CanonicalizePermittedCNAMEs *:*
CanonicalizeFallbackLocal no
Host enterprise
    Include "%s"
Host *
    HostName default.invalid
`, include))
	writeEngineConfig(t, include, "Host enterprise\n  User guest\n  HostName unresolvable-q48\n  IdentityFile fixture_sk\n")

	resolver := NewOpenSSHConfigResolver(WithSSHBinary(binary), WithSSHConfigFile(config))
	var snapshot string
	resolver.run = func(ctx context.Context, binary string, args []string) (string, error) {
		if !slices.Contains(args, "CanonicalizeHostname=no") || !slices.Contains(args, "CanonicalizePermittedCNAMEs=none") {
			t.Fatalf("offline resolver did not suppress DNS: %v", args)
		}
		snapshot = args[slices.Index(args, "-F")+1]
		if snapshot == config {
			t.Fatal("resolver passed the live config file to OpenSSH")
		}
		raw, err := exec.CommandContext(ctx, binary, args...).CombinedOutput()
		out := string(raw)
		if !strings.Contains(out, "hostname unresolvable-q48\n") || !strings.Contains(out, "user guest\n") {
			t.Fatalf("offline Include or Host match failed: %v\n%s", err, out)
		}
		return out, err
	}
	planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}, SSHConfig: resolver})
	options, err := planner.EngineOptions(context.Background(), ConnectionTarget{SSHConfigAlias: "enterprise"})
	if err != nil || options.Auto.Engine != proto.EngineOpenSSH ||
		!reflect.DeepEqual(options.Auto.Reasons, []EngineReason{EngineReasonFIDO2}) {
		t.Fatalf("options = %+v, %v", options, err)
	}
	if _, err := os.Stat(snapshot); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("config snapshot survived the query: %v", err)
	}
}

func TestOfflineEngineOptionsRejectsExecBeforeSpawningSSH(t *testing.T) {
	dir := t.TempDir()
	config := filepath.Join(dir, "ssh_config")
	leaf := filepath.Join(dir, "included")
	writeEngineConfig(t, config, fmt.Sprintf("\"Include\" \"%s\"\n", leaf))
	resolver := NewOpenSSHConfigResolver(WithSSHConfigFile(config))
	resolver.run = func(context.Context, string, []string) (string, error) {
		t.Fatal("OpenSSH was started with a dynamic config")
		return "", nil
	}
	planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}, SSHConfig: resolver})

	for _, line := range []string{
		`Match exec "true"`,
		`  MaTcH = !ExEc "false"`,
		`"Match" originalhost enterprise "ex"ec="true"`,
	} {
		writeEngineConfig(t, leaf, line+"\n")
		_, err := planner.EngineOptions(context.Background(), ConnectionTarget{SSHConfigAlias: "enterprise"})
		if !errors.Is(err, ErrInvalidTarget) {
			t.Errorf("%q: got %v, want invalidRequest", line, err)
		}
	}
}

func writeEngineConfig(t *testing.T, path, value string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(value), 0600); err != nil {
		t.Fatal(err)
	}
}
