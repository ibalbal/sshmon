package sandbox

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

type mockRunner struct {
	paths map[string]string
	runFn func(name string, args ...string) ([]byte, []byte, error)
}

func (m mockRunner) LookPath(file string) (string, error) {
	if p, ok := m.paths[file]; ok {
		return p, nil
	}
	return "", fmt.Errorf("not found: %s", file)
}

func (m mockRunner) Run(_ context.Context, name string, args ...string) ([]byte, []byte, error) {
	if m.runFn != nil {
		return m.runFn(name, args...)
	}
	return nil, nil, nil
}

func hasFindingCode(findings []GuardrailFinding, code string) bool {
	for _, f := range findings {
		if f.Code == code && f.Severity == SeverityBlock {
			return true
		}
	}
	return false
}

func TestStripJSONCPreservesStringsAndStripsCommentsAndCommas(t *testing.T) {
	in := []byte(`{
		// single-line comment
		"name": "https://example.com/path // not a comment",
		/* multi-line
		   comment */
		"note": "keep /* literal */ and escaped \"quote\",",
		"ports": [8080, 9090, /* trailing */ ],
	}`)
	out, err := StripJSONC(in)
	if err != nil {
		t.Fatalf("StripJSONC failed: %v", err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(out, &parsed); err != nil {
		t.Fatalf("stripped output is not valid JSON: %v\n%s", err, string(out))
	}
	if parsed["name"] != "https://example.com/path // not a comment" {
		t.Fatalf("URL inside string altered: %v", parsed["name"])
	}
	if parsed["note"] != `keep /* literal */ and escaped "quote",` {
		t.Fatalf("string literal altered: %v", parsed["note"])
	}

	if _, err := StripJSONC([]byte(`{"a":1 /* unterminated`)); err == nil {
		t.Fatalf("expected error on unterminated block comment")
	}
}

func TestWorkspacePathSafetyAndSymlinkEscape(t *testing.T) {
	tmp := t.TempDir()
	safeWS := filepath.Join(tmp, "proj")
	if err := os.MkdirAll(safeWS, 0o755); err != nil {
		t.Fatal(err)
	}
	got, err := ValidateWorkspacePath(safeWS)
	if err != nil || got == "" {
		t.Fatalf("expected safe workspace allowed, got %q err=%v", got, err)
	}

	// Relative path, control chars, system roots, credential dirs, docker.sock.
	badPaths := []string{
		"",
		"relative/dir",
		safeWS + "\x00bad",
		safeWS + "\nbad",
		"/",
		"/etc",
		"/usr",
		"/var/run",
		"/run",
		"/var/run/docker.sock",
		filepath.Join(tmp, ".ssh"),
		filepath.Join(tmp, ".aws"),
		filepath.Join(tmp, ".gnupg"),
	}
	for _, sub := range []string{".ssh", ".aws", ".gnupg"} {
		_ = os.MkdirAll(filepath.Join(tmp, sub), 0o700)
	}
	for _, p := range badPaths {
		if _, err := ValidateWorkspacePath(p); err == nil {
			t.Fatalf("expected ValidateWorkspacePath(%q) to fail", p)
		}
	}

	if runtime.GOOS != "windows" {
		// Symlink escaping to /etc MUST be rejected via EvalSymlinks.
		escapeLink := filepath.Join(tmp, "escape-etc")
		if err := os.Symlink("/etc", escapeLink); err != nil {
			t.Fatalf("create symlink: %v", err)
		}
		if _, err := ValidateWorkspacePath(escapeLink); err == nil {
			t.Fatalf("expected symlink escape to /etc to be rejected")
		}

		// Symlink escaping to .ssh MUST be rejected.
		sshLink := filepath.Join(tmp, "escape-ssh")
		if err := os.Symlink(filepath.Join(tmp, ".ssh"), sshLink); err != nil {
			t.Fatalf("create ssh symlink: %v", err)
		}
		if _, err := ValidateWorkspacePath(sshLink); err == nil {
			t.Fatalf("expected symlink escape to .ssh to be rejected")
		}
	}
}

func TestValidateDockerImageRejectsFlagInjection(t *testing.T) {
	valid := []string{
		"alpine",
		"alpine:3.20",
		"debian:bookworm-slim",
		"ghcr.io/airtty-dev/sandbox:v1.2.3",
		"localhost:5000/team/dev:latest",
		"ubuntu@sha256:" + strings.Repeat("a", 64),
	}
	for _, img := range valid {
		if err := ValidateDockerImage(img); err != nil {
			t.Fatalf("expected valid image %q, got %v", img, err)
		}
	}

	invalid := []string{
		"",
		"--privileged",
		"-v",
		" alpine:3.20",
		"alpine:3.20 --network=host",
		"alpine;rm -rf /",
		"alpine$(id)",
		"repo/../evil:latest",
		"UPPERCASE/repo:1.0",
		"alpine:bad\nline",
		"ubuntu@sha256:short",
	}
	for _, img := range invalid {
		if err := ValidateDockerImage(img); err == nil {
			t.Fatalf("expected invalid image %q to be rejected", img)
		}
	}
}

func TestDockerBackendHardenedPlanAndBounds(t *testing.T) {
	ws := t.TempDir()
	report, err := Plan(PlanRequest{
		Backend:       BackendDocker,
		WorkspacePath: ws,
		Image:         "golang:1.24-alpine",
		CPUs:          4,
		MemoryMiB:     2048,
		PIDsLimit:     128,
		ReadOnlyRoot:  true,
		NetworkMode:   "bridge",
	})
	if err != nil {
		t.Fatalf("Plan error: %v", err)
	}
	if !report.Allowed {
		t.Fatalf("expected allowed docker plan, findings=%+v", report.Findings)
	}
	joined := strings.Join(report.HardenedArgs, " ")
	for _, want := range []string{
		"--cap-drop=ALL",
		"--security-opt=no-new-privileges",
		"--pids-limit=128",
		"--memory=2048m",
		"--cpus=4",
		"--network=bridge",
		"--read-only",
		"golang:1.24-alpine",
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("hardened args missing %q: %s", want, joined)
		}
	}

	// Out-of-bounds resources, network=host, and flag-injection image MUST block.
	badReport, err := Plan(PlanRequest{
		Backend:       BackendDocker,
		WorkspacePath: ws,
		Image:         "--privileged",
		CPUs:          128,
		MemoryMiB:     64,
		PIDsLimit:     99999,
		NetworkMode:   "host",
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if badReport.Allowed || len(badReport.HardenedArgs) != 0 {
		t.Fatalf("expected blocked plan with empty args, got %+v", badReport)
	}
	for _, code := range []string{"invalid_image", "cpus_out_of_bounds", "memory_out_of_bounds", "pids_out_of_bounds", "invalid_network_mode"} {
		if !hasFindingCode(badReport.Findings, code) {
			t.Fatalf("expected block finding %q, got %+v", code, badReport.Findings)
		}
	}

	if _, err := Plan(PlanRequest{Backend: "unknown"}); !errors.Is(err, ErrUnsupportedBackend) {
		t.Fatalf("expected ErrUnsupportedBackend, got %v", err)
	}
}

func TestDevcontainerAuditBlocksDangerousArgsAndOmitsEnvValues(t *testing.T) {
	// 1. Safe JSONC with secret env values -> allowed, ONLY key names exposed.
	safeWS := t.TempDir()
	dcDir := filepath.Join(safeWS, ".devcontainer")
	if err := os.MkdirAll(dcDir, 0o755); err != nil {
		t.Fatal(err)
	}
	const secretVal1 = "SUPER_SECRET_DB_PASSWORD_XYZ_999"
	const secretVal2 = "sk-proj-never-leak-this-value-12345"
	safeJSONC := fmt.Sprintf(`{
		// Safe devcontainer config
		"name": "AirTTY Dev",
		"image": "debian:bookworm-slim",
		"workspaceFolder": "/workspaces/app",
		"remoteUser": "vscode",
		"forwardPorts": [8080, "3000", 8080],
		"containerEnv": {
			"DB_PASSWORD": %q,
			"APP_MODE": "dev",
		},
		"remoteEnv": {
			"OPENAI_API_KEY": %q,
		},
	}`, secretVal1, secretVal2)
	if err := os.WriteFile(filepath.Join(dcDir, "devcontainer.json"), []byte(safeJSONC), 0o600); err != nil {
		t.Fatal(err)
	}

	rep, err := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: safeWS})
	if err != nil {
		t.Fatalf("Plan error: %v", err)
	}
	if !rep.Allowed || rep.Devcontainer == nil {
		t.Fatalf("expected safe devcontainer allowed, findings=%+v", rep.Findings)
	}
	if rep.WorkspaceMount != "/workspaces/app" || rep.Image != "debian:bookworm-slim" {
		t.Fatalf("unexpected mount/image: %s / %s", rep.WorkspaceMount, rep.Image)
	}
	if strings.Join(rep.Devcontainer.EnvKeys, ",") != "APP_MODE,DB_PASSWORD,OPENAI_API_KEY" {
		t.Fatalf("unexpected envKeys: %v", rep.Devcontainer.EnvKeys)
	}
	serialized, _ := json.Marshal(rep)
	if strings.Contains(string(serialized), secretVal1) || strings.Contains(string(serialized), secretVal2) {
		t.Fatalf("SECRET ENV VALUE LEAKED IN DEVCONTAINER REPORT: %s", string(serialized))
	}

	// 2. Dangerous JSONC: --privileged, --pid=host, --network=host, --ipc=host, --cap-add=SYS_ADMIN/ALL, docker.sock mounts.
	evilWS := t.TempDir()
	evilJSONC := `{
		"image": "alpine:3.20",
		"privileged": true,
		"capAdd": ["ALL"],
		"runArgs": [
			"--privileged",
			"--pid=host",
			"--network", "host",
			"--ipc=host",
			"--cap-add=SYS_ADMIN",
			"-v", "/var/run/docker.sock:/var/run/docker.sock",
		],
		"mounts": [
			"source=/var/run/docker.sock,target=/var/run/docker.sock,type=bind",
			{"source": "/etc", "target": "/host-etc", "type": "bind"},
		],
	}`
	if err := os.WriteFile(filepath.Join(evilWS, ".devcontainer.json"), []byte(evilJSONC), 0o600); err != nil {
		t.Fatal(err)
	}
	evilRep, err := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: evilWS})
	if err != nil {
		t.Fatalf("Plan error: %v", err)
	}
	if evilRep.Allowed || len(evilRep.HardenedArgs) != 0 {
		t.Fatalf("expected evil devcontainer blocked, got %+v", evilRep)
	}
	for _, code := range []string{
		"devcontainer_privileged",
		"devcontainer_host_pid",
		"devcontainer_host_network",
		"devcontainer_host_ipc",
		"devcontainer_dangerous_cap",
		"devcontainer_docker_sock",
		"devcontainer_sensitive_mount",
	} {
		if !hasFindingCode(evilRep.Findings, code) {
			t.Fatalf("expected block finding %q, got %+v", code, evilRep.Findings)
		}
	}

	// 3. Oversize > 256 KiB cap.
	bigWS := t.TempDir()
	bigDoc := append([]byte(`{"image":"alpine:3.20","name":"`), bytes.Repeat([]byte("a"), MaxDevcontainerBytes)...)
	bigDoc = append(bigDoc, []byte(`"}`)...)
	if err := os.WriteFile(filepath.Join(bigWS, ".devcontainer.json"), bigDoc, 0o600); err != nil {
		t.Fatal(err)
	}
	bigRep, _ := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: bigWS})
	if bigRep.Allowed || !hasFindingCode(bigRep.Findings, "devcontainer_too_large") {
		t.Fatalf("expected oversize devcontainer blocked, got %+v", bigRep.Findings)
	}

	// 4. Symlinked devcontainer.json rejected via O_NOFOLLOW.
	if runtime.GOOS != "windows" {
		symWS := t.TempDir()
		realFile := filepath.Join(symWS, "other.json")
		_ = os.WriteFile(realFile, []byte(`{"image":"alpine:3.20"}`), 0o600)
		_ = os.Symlink(realFile, filepath.Join(symWS, ".devcontainer.json"))
		symRep, _ := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: symWS})
		if symRep.Allowed || !hasFindingCode(symRep.Findings, "devcontainer_symlink_forbidden") {
			t.Fatalf("expected symlink devcontainer rejected, got %+v", symRep.Findings)
		}

		// Symlinked host mount source pointing to /etc rejected.
		mntWS := t.TempDir()
		etcLink := filepath.Join(mntWS, "sneaky")
		_ = os.Symlink("/etc", etcLink)
		mntJSON := fmt.Sprintf(`{"image":"alpine:3.20","mounts":[{"source":%q,"target":"/mnt","type":"bind"}]}`, etcLink)
		_ = os.WriteFile(filepath.Join(mntWS, ".devcontainer.json"), []byte(mntJSON), 0o600)
		mntRep, _ := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: mntWS})
		if mntRep.Allowed || !hasFindingCode(mntRep.Findings, "devcontainer_sensitive_mount") {
			t.Fatalf("expected symlink mount to /etc blocked, got %+v", mntRep.Findings)
		}
	}
}

func TestAppleVZAndMockProbeList(t *testing.T) {
	ws := t.TempDir()
	vzRep, err := Plan(PlanRequest{Backend: BackendAppleVZ, WorkspacePath: ws, CPUs: 999})
	if err != nil {
		t.Fatalf("AppleVZ Plan error: %v", err)
	}
	if vzRep.Allowed || !hasFindingCode(vzRep.Findings, "cpus_out_of_bounds") || !hasFindingCode(vzRep.Findings, "backend_unavailable") {
		t.Fatalf("unexpected AppleVZ report: %+v", vzRep)
	}

	runner := mockRunner{
		paths: map[string]string{
			"docker":       "/usr/local/bin/docker",
			"devcontainer": "/usr/local/bin/devcontainer",
		},
		runFn: func(name string, args ...string) ([]byte, []byte, error) {
			if name == "/usr/local/bin/docker" && len(args) > 0 && args[0] == "version" {
				return []byte("27.3.1\n"), nil, nil
			}
			if name == "/usr/local/bin/devcontainer" {
				return []byte("0.71.0\n"), nil, nil
			}
			if name == "/usr/local/bin/docker" && len(args) > 0 && args[0] == "ps" {
				line := `{"ID":"abc123","Names":"airtty-sb-1","Image":"alpine:3.20","Status":"Up 2 minutes","Labels":"airtty.sandbox=true,airtty.workspace=/tmp/proj","CreatedAt":"2026-12-07 10:00:00 +0000 UTC"}`
				return []byte(line + "\n"), nil, nil
			}
			return nil, nil, nil
		},
	}

	statuses := ProbeBackends(context.Background(), runner)
	if len(statuses) != 3 || !statuses[0].Available || statuses[0].Version != "27.3.1" || !statuses[1].Available || statuses[2].Available {
		t.Fatalf("unexpected ProbeBackends result: %+v", statuses)
	}

	instances, err := ListInstances(context.Background(), runner)
	if err != nil || len(instances) != 1 || instances[0].ID != "abc123" || instances[0].WorkspacePath != "/tmp/proj" {
		t.Fatalf("unexpected ListInstances result: %+v err=%v", instances, err)
	}

	unavail := UnavailableBackends("sandboxed")
	if len(unavail) != 3 || unavail[0].Available || unavail[1].Available || unavail[2].Available {
		t.Fatalf("unexpected UnavailableBackends: %+v", unavail)
	}
}

func TestRegressionReviewMountRunArgsPathAndImageAudits(t *testing.T) {
	// Item 1a: Duplicate source= keys, quoted source="/etc", src='/var/run', unbalanced quote, object {source,src}.
	mountCases := []struct {
		name string
		doc  string
		code string
	}{
		{
			name: "duplicate source second is /etc",
			doc:  `{"image":"alpine:3.20","mounts":["type=bind,source=/tmp/safe,source=/etc,target=/mnt"]}`,
			code: "devcontainer_sensitive_mount",
		},
		{
			name: "double-quoted source /etc",
			doc:  `{"image":"alpine:3.20","mounts":["type=bind,source=\"/etc\",target=/mnt"]}`,
			code: "devcontainer_sensitive_mount",
		},
		{
			name: "single-quoted src /var/run",
			doc:  `{"image":"alpine:3.20","mounts":["type=bind,src='/var/run',target=/mnt"]}`,
			code: "devcontainer_sensitive_mount",
		},
		{
			name: "unbalanced quote fails closed",
			doc:  `{"image":"alpine:3.20","mounts":["type=bind,source=\"/tmp/safe,target=/mnt"]}`,
			code: "devcontainer_invalid_mount",
		},
		{
			name: "object source safe but src /etc",
			doc:  `{"image":"alpine:3.20","mounts":[{"source":"/tmp/safe","src":"/etc","target":"/mnt"}]}`,
			code: "devcontainer_sensitive_mount",
		},
	}
	for _, tc := range mountCases {
		_, findings, err := ParseAndAuditDevcontainerJSONC([]byte(tc.doc))
		if err != nil {
			t.Fatalf("%s: unexpected parse error: %v", tc.name, err)
		}
		if !hasFindingCode(findings, tc.code) {
			t.Fatalf("%s: expected block finding %q, got %+v", tc.name, tc.code, findings)
		}
	}

	// Item 1b: Symlink ancestor with nonexistent leaf (/tmp/link_to_etc/new_subdir) + dangling symlink.
	if runtime.GOOS != "windows" {
		tmp := t.TempDir()
		linkToEtc := filepath.Join(tmp, "link_to_etc")
		if err := os.Symlink("/etc", linkToEtc); err != nil {
			t.Fatal(err)
		}
		leafDoc := fmt.Sprintf(`{"image":"alpine:3.20","mounts":[{"source":%q,"target":"/mnt","type":"bind"}]}`, filepath.Join(linkToEtc, "nonexistent_leaf"))
		_, findings, err := ParseAndAuditDevcontainerJSONC([]byte(leafDoc))
		if err != nil || !hasFindingCode(findings, "devcontainer_sensitive_mount") {
			t.Fatalf("expected symlink ancestor + nonexistent leaf blocked, got %+v err=%v", findings, err)
		}

		dangling := filepath.Join(tmp, "dangling")
		_ = os.Symlink("/etc/does-not-exist-anywhere-xyz", dangling)
		dangDoc := fmt.Sprintf(`{"image":"alpine:3.20","mounts":[{"source":%q,"target":"/mnt","type":"bind"}]}`, dangling)
		_, dFindings, err := ParseAndAuditDevcontainerJSONC([]byte(dangDoc))
		if err != nil || !hasFindingCode(dFindings, "devcontainer_mount_unresolvable") {
			t.Fatalf("expected dangling symlink blocked fail-closed, got %+v err=%v", dFindings, err)
		}
	}

	// Item 2: runArgs single-dash aliases, --privileged=t, split control char, flag swallowing, container: ns, root user, secopt, -v~/.ssh.
	runArgCases := []struct {
		name string
		args []string
		code string
	}{
		{"privileged=t", []string{"--privileged=t"}, "devcontainer_privileged"},
		{"single-dash -privileged", []string{"-privileged"}, "devcontainer_privileged"},
		{"single-dash -net=host", []string{"-net=host"}, "devcontainer_host_network"},
		{"flag swallowing --pid --privileged", []string{"--pid", "--privileged"}, "devcontainer_privileged"},
		{"split value control char", []string{"--mount", "type=bind,source=/tmp\x00"}, "devcontainer_runarg_control_char"},
		{"pid container ns", []string{"--pid=container:other"}, "devcontainer_host_pid"},
		{"network container ns", []string{"--network=container:other"}, "devcontainer_host_network"},
		{"ipc container ns", []string{"--ipc=container:other"}, "devcontainer_host_ipc"},
		{"cgroupns host", []string{"--cgroupns=host"}, "devcontainer_host_namespace"},
		{"gpus all", []string{"--gpus=all"}, "devcontainer_host_gpus"},
		{"volumes-from", []string{"--volumes-from", "other"}, "devcontainer_volumes_from"},
		{"device-cgroup-rule", []string{"--device-cgroup-rule=a *:* rwm"}, "devcontainer_device_cgroup_rule"},
		{"user root", []string{"--user=root"}, "devcontainer_root_user"},
		{"short -u 0:1000", []string{"-u", "0:1000"}, "devcontainer_root_user"},
		{"concat -u0", []string{"-u0"}, "devcontainer_root_user"},
		{"gid root", []string{"--user=1000:0"}, "devcontainer_root_user"},
		{"systempaths unconfined", []string{"--security-opt=systempaths=unconfined"}, "devcontainer_insecure_secopt"},
		{"no-new-privileges false", []string{"--security-opt=no-new-privileges=false"}, "devcontainer_insecure_secopt"},
		{"no-new-privileges 0", []string{"--security-opt=no-new-privileges:0"}, "devcontainer_insecure_secopt"},
		{"concat -v~/.ssh", []string{"-v~/.ssh:/root/.ssh"}, "devcontainer_sensitive_mount"},
	}
	for _, tc := range runArgCases {
		findings := auditRunArgs(tc.args)
		if !hasFindingCode(findings, tc.code) {
			t.Fatalf("%s (%v): expected block finding %q, got %+v", tc.name, tc.args, tc.code, findings)
		}
	}
	// Safe --privileged=false and --security-opt=no-new-privileges=true remain allowed.
	if safe := auditRunArgs([]string{"--privileged=false", "--security-opt=no-new-privileges=true", "--user=1000:1000"}); hasBlockFinding(safe) {
		t.Fatalf("expected safe runArgs allowed, got %+v", safe)
	}

	// Item 6a: Workspace paths containing ',' / '"' / ':' (non-Windows) rejected.
	if runtime.GOOS != "windows" {
		tmp := t.TempDir()
		for _, bad := range []string{"a,b", `a"b`, "a:b"} {
			dir := filepath.Join(tmp, bad)
			if err := os.MkdirAll(dir, 0o755); err != nil {
				continue
			}
			if _, err := ValidateWorkspacePath(dir); err == nil {
				t.Fatalf("expected workspace path %q with mount syntax char rejected", dir)
			}
		}
	}

	// Item 6b: Untrimmed image rejected consistently in DevcontainerBackend.Plan and devcontainer.json.
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, ".devcontainer.json"), []byte(`{"image":" alpine:3.20 "}`), 0o600)
	rep, _ := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: ws})
	if rep.Allowed || !hasFindingCode(rep.Findings, "devcontainer_invalid_image") {
		t.Fatalf("expected untrimmed doc.Image blocked, got %+v", rep.Findings)
	}
	ws2 := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws2, ".devcontainer.json"), []byte(`{"image":"alpine:3.20"}`), 0o600)
	rep2, _ := Plan(PlanRequest{Backend: BackendDevcontainer, WorkspacePath: ws2, Image: " alpine:3.20 "})
	if rep2.Allowed || !hasFindingCode(rep2.Findings, "invalid_image") {
		t.Fatalf("expected untrimmed req.Image blocked in DevcontainerBackend.Plan, got %+v", rep2.Findings)
	}

	// Env key with embedded '=value' stripped cleanly.
	sum, _, err := ParseAndAuditDevcontainerJSONC([]byte(`{"image":"alpine:3.20","containerEnv":{"TOKEN=secret_val":"ignored"}}`))
	if err != nil || len(sum.EnvKeys) != 1 || sum.EnvKeys[0] != "TOKEN" {
		t.Fatalf("expected embedded '=value' stripped from envKeys, got %+v err=%v", sum, err)
	}
}
