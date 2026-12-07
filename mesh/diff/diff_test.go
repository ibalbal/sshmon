package diff

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func gitRun(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=AirTTY Test",
		"GIT_AUTHOR_EMAIL=test@airtty.local",
		"GIT_COMMITTER_NAME=AirTTY Test",
		"GIT_COMMITTER_EMAIL=test@airtty.local",
		"GIT_TERMINAL_PROMPT=0",
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func initTestRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	gitRun(t, dir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "hello.txt"), []byte("line1\nline2\nline3\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "rename_me.txt"), []byte("alpha\nbeta\ngamma\ndelta\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "img.bin"), []byte{0x89, 'P', 'N', 'G', 0x00, 0x01, 0x02}, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "large.txt"), []byte("seed\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitRun(t, dir, "add", ".")
	gitRun(t, dir, "commit", "-m", "initial")
	return dir
}

func TestSummaryAndPatchRenameBinaryStagedUnstagedLargeCollapse(t *testing.T) {
	repo := initTestRepo(t)
	ctx := context.Background()
	runner := NewRunner(WithMinInterval(0))

	// Stage a rename, a binary edit, and a >800-line addition.
	gitRun(t, repo, "mv", "rename_me.txt", "renamed file.txt")
	if err := os.WriteFile(filepath.Join(repo, "img.bin"), []byte{0x89, 'P', 'N', 'G', 0x00, 0xff, 0xfe, 0xfd}, 0o644); err != nil {
		t.Fatal(err)
	}
	var big strings.Builder
	for i := 0; i < DefaultCollapseLineThreshold+25; i++ {
		fmt.Fprintf(&big, "added line %d\n", i)
	}
	if err := os.WriteFile(filepath.Join(repo, "large.txt"), []byte(big.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	gitRun(t, repo, "add", "img.bin", "large.txt")

	// Also create an unstaged modification in hello.txt.
	if err := os.WriteFile(filepath.Join(repo, "hello.txt"), []byte("line1\nline2-edited\nline3\nline4\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	stagedSum, err := runner.Summary(ctx, repo, "", true)
	if err != nil {
		t.Fatalf("staged Summary failed: %v", err)
	}
	if stagedSum.Branch != "main" || !stagedSum.Staged {
		t.Fatalf("unexpected summary header: %+v", stagedSum)
	}
	byPath := make(map[string]DiffFileStat, len(stagedSum.Files))
	for _, f := range stagedSum.Files {
		byPath[f.Path] = f
	}
	ren, ok := byPath["renamed file.txt"]
	if !ok || ren.Status != StatusRenamed || ren.OldPath != "rename_me.txt" {
		t.Fatalf("expected renamed file.txt from rename_me.txt, got %+v (all=%+v)", ren, stagedSum.Files)
	}
	bin, ok := byPath["img.bin"]
	if !ok || !bin.Binary || !bin.Collapsed {
		t.Fatalf("expected img.bin binary+collapsed, got %+v", bin)
	}
	lrg, ok := byPath["large.txt"]
	if !ok || !lrg.Collapsed || lrg.Additions <= DefaultCollapseLineThreshold {
		t.Fatalf("expected large.txt collapsed (>%d lines), got %+v", DefaultCollapseLineThreshold, lrg)
	}
	if stagedSum.TotalAdditions != lrg.Additions {
		t.Fatalf("totalAdditions mismatch: got %d want %d", stagedSum.TotalAdditions, lrg.Additions)
	}

	unstagedSum, err := runner.Summary(ctx, repo, "", false)
	if err != nil {
		t.Fatalf("unstaged Summary failed: %v", err)
	}
	if len(unstagedSum.Files) != 1 || unstagedSum.Files[0].Path != "hello.txt" || unstagedSum.Files[0].Collapsed {
		t.Fatalf("unexpected unstaged summary: %+v", unstagedSum.Files)
	}
	if unstagedSum.Files[0].Additions != 2 || unstagedSum.Files[0].Deletions != 1 {
		t.Fatalf("expected +2/-1 on hello.txt, got %+v", unstagedSum.Files[0])
	}

	// Patch for unstaged hello.txt.
	p, err := runner.Patch(ctx, repo, "", "hello.txt", false, 0)
	if err != nil {
		t.Fatalf("Patch hello.txt failed: %v", err)
	}
	if !strings.Contains(p.Patch, "+line2-edited") || p.Truncated || p.Binary || p.Bytes != len(p.Patch) {
		t.Fatalf("unexpected patch: %+v", p)
	}

	// Patch truncation bound check on large.txt.
	truncPatch, err := runner.Patch(ctx, repo, "", "large.txt", true, 512)
	if err != nil {
		t.Fatalf("bounded Patch large.txt failed: %v", err)
	}
	if !truncPatch.Truncated || truncPatch.Bytes > 512 {
		t.Fatalf("expected truncated patch <= 512 bytes, got truncated=%v bytes=%d", truncPatch.Truncated, truncPatch.Bytes)
	}

	// Binary patch detection.
	binPatch, err := runner.Patch(ctx, repo, "", "img.bin", true, 0)
	if err != nil {
		t.Fatalf("binary Patch failed: %v", err)
	}
	if !binPatch.Binary {
		t.Fatalf("expected binary=true for img.bin patch, got %q", binPatch.Patch)
	}

	// BaseRef comparison (HEAD) should include both staged and unstaged changes.
	headSum, err := runner.Summary(ctx, repo, "HEAD", false)
	if err != nil {
		t.Fatalf("HEAD Summary failed: %v", err)
	}
	if len(headSum.Files) != 4 {
		t.Fatalf("expected 4 files vs HEAD, got %d (%+v)", len(headSum.Files), headSum.Files)
	}
}

func TestSecurityValidationRefInjectionAndSymlinkEscape(t *testing.T) {
	repo := initTestRepo(t)
	outside := t.TempDir()
	secretPath := filepath.Join(outside, "secret.txt")
	if err := os.WriteFile(secretPath, []byte("TOP_SECRET\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(repo, "escape_link.txt")
	if err := os.Symlink(secretPath, linkPath); err != nil {
		t.Fatal(err)
	}
	dirLink := filepath.Join(repo, "escape_dir")
	if err := os.Symlink(outside, dirLink); err != nil {
		t.Fatal(err)
	}

	runner := NewRunner(WithMinInterval(0))
	ctx := context.Background()

	// Leading '-' and unsafe ref injection rejected.
	for _, badRef := range []string{
		"--output=/tmp/pwn",
		"-n",
		"main..HEAD",
		"HEAD@{0}",
		"main\x00evil",
		"main\nevil",
		"bad ref",
	} {
		if _, err := runner.Summary(ctx, repo, badRef, false); !errors.Is(err, ErrInvalidRef) {
			t.Errorf("Summary(%q) expected ErrInvalidRef, got %v", badRef, err)
		}
	}

	// Unsafe relative paths rejected.
	for _, badPath := range []string{
		"-rf",
		"--no-index",
		"../secret.txt",
		"sub/../../secret.txt",
		"/etc/passwd",
		"foo\\bar.txt",
		".git/config",
		"a\x00b.txt",
		"a\nb.txt",
	} {
		if _, err := runner.Patch(ctx, repo, "", badPath, false, 0); err == nil {
			t.Errorf("Patch(%q) expected error, got nil", badPath)
		}
	}

	// Symlink file & symlink parent directory escaping repoRoot rejected.
	if _, err := runner.Patch(ctx, repo, "", "escape_link.txt", false, 0); !errors.Is(err, ErrPathEscape) {
		t.Fatalf("expected ErrPathEscape for file symlink, got %v", err)
	}
	if _, err := runner.Patch(ctx, repo, "", "escape_dir/secret.txt", false, 0); !errors.Is(err, ErrPathEscape) {
		t.Fatalf("expected ErrPathEscape for dir symlink, got %v", err)
	}
	if _, err := runner.Patch(ctx, repo, "", "escape_dir/deleted_leaf.txt", false, 0); !errors.Is(err, ErrPathEscape) {
		t.Fatalf("expected ErrPathEscape for deleted leaf under escaping dir symlink, got %v", err)
	}

	// Deleted normal tracked file still works.
	if err := os.Remove(filepath.Join(repo, "hello.txt")); err != nil {
		t.Fatal(err)
	}
	p, err := runner.Patch(ctx, repo, "", "hello.txt", false, 0)
	if err != nil {
		t.Fatalf("expected deleted tracked file patch to succeed, got %v", err)
	}
	if !strings.Contains(p.Patch, "-line1") {
		t.Fatalf("expected deletion patch lines, got %q", p.Patch)
	}
}

func TestSingleflightAndDebounceCoalescing(t *testing.T) {
	repo := initTestRepo(t)
	if err := os.WriteFile(filepath.Join(repo, "hello.txt"), []byte("changed\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	var nowMu sync.Mutex
	curTime := time.Unix(1_760_000_000, 0)
	clock := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return curTime
	}

	var diffCalls atomic.Int32
	gate := make(chan struct{})
	started := make(chan struct{}, 1)

	runner := NewRunner(
		WithMinInterval(500*time.Millisecond),
		WithClock(clock),
	)
	runner.execGit = func(ctx context.Context, dir string, maxBytes int, args ...string) ([]byte, bool, error) {
		if len(args) > 0 && args[0] == "diff" && containsArg(args, "--name-status") {
			if diffCalls.Add(1) == 1 {
				select {
				case started <- struct{}{}:
				default:
				}
				<-gate
			}
		}
		return runGitBounded(ctx, dir, maxBytes, args...)
	}

	const concurrency = 8
	var wg sync.WaitGroup
	errs := make(chan error, concurrency)
	for i := 0; i < concurrency; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			sum, err := runner.Summary(context.Background(), repo, "", false)
			if err != nil {
				errs <- err
				return
			}
			if len(sum.Files) != 1 || sum.Files[0].Path != "hello.txt" {
				errs <- fmt.Errorf("unexpected summary: %+v", sum.Files)
			}
		}()
	}

	<-started
	time.Sleep(25 * time.Millisecond)
	close(gate)
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}

	if got := diffCalls.Load(); got != 1 {
		t.Fatalf("expected 1 coalesced git diff --name-status call across %d goroutines, got %d", concurrency, got)
	}

	// Within minInterval (debounce TTL), subsequent call hits cache without spawning git diff.
	if _, err := runner.Summary(context.Background(), repo, "", false); err != nil {
		t.Fatal(err)
	}
	if got := diffCalls.Load(); got != 1 {
		t.Fatalf("expected debounced cache hit (1 total call), got %d", got)
	}

	// Advancing clock past minInterval triggers a fresh run.
	nowMu.Lock()
	curTime = curTime.Add(600 * time.Millisecond)
	nowMu.Unlock()
	if _, err := runner.Summary(context.Background(), repo, "", false); err != nil {
		t.Fatal(err)
	}
	if got := diffCalls.Load(); got != 2 {
		t.Fatalf("expected 2 total calls after TTL expiry, got %d", got)
	}
}

func containsArg(args []string, want string) bool {
	for _, a := range args {
		if a == want {
			return true
		}
	}
	return false
}

func TestCommentStoreCRUDAtomicModeAndSecurity(t *testing.T) {
	dir := t.TempDir()
	storePath := filepath.Join(dir, "comments.json")
	store := NewCommentStore(storePath)

	// Empty workspace returns non-nil empty slice.
	empty, err := store.List("ws-1")
	if err != nil {
		t.Fatalf("List empty: %v", err)
	}
	if empty == nil || len(empty) != 0 {
		t.Fatalf("expected non-nil empty slice, got %#v", empty)
	}

	c1, err := store.Add(DiffComment{
		WorkspaceID: "ws-1",
		FilePath:    "mesh/diff/diff.go",
		Side:        SideNew,
		StartLine:   42,
		EndLine:     45,
		AnchorText:  "func Summary(",
		Body:        "Check token=supersecret999 redaction in preview",
	})
	if err != nil {
		t.Fatalf("Add c1: %v", err)
	}
	if c1.ID == "" || c1.Status != StatusOpen || c1.Replies == nil || len(c1.Replies) != 0 {
		t.Fatalf("unexpected added comment: %+v", c1)
	}
	if strings.Contains(c1.SafeSummary(80), "supersecret999") {
		t.Fatalf("SafeSummary leaked secret: %q", c1.SafeSummary(80))
	}

	// Verify 0600 permissions on Unix.
	if runtime.GOOS != "windows" {
		info, statErr := os.Stat(storePath)
		if statErr != nil {
			t.Fatal(statErr)
		}
		if mode := info.Mode().Perm(); mode != 0o600 {
			t.Fatalf("expected mode 0600, got %o", mode)
		}
	}

	// Partitioning across workspaces.
	if _, err := store.Add(DiffComment{
		WorkspaceID: "ws-2",
		FilePath:    "README.md",
		Side:        SideOld,
		StartLine:   1,
		Body:        "Separate workspace note",
	}); err != nil {
		t.Fatalf("Add ws-2: %v", err)
	}
	ws1List, err := store.List("ws-1")
	if err != nil || len(ws1List) != 1 {
		t.Fatalf("expected 1 comment in ws-1, got %d (err=%v)", len(ws1List), err)
	}

	// Reply + resolve.
	updated, reply, err := store.AddReply("ws-1", c1.ID, "agent", "Fixed and verified.", true)
	if err != nil {
		t.Fatalf("AddReply: %v", err)
	}
	if updated.Status != StatusResolved || len(updated.Replies) != 1 || updated.Replies[0].ID != reply.ID {
		t.Fatalf("unexpected updated comment after reply: %+v", updated)
	}

	// Filter by status.
	openOnly, err := store.ListFiltered("ws-1", "", "open")
	if err != nil || len(openOnly) != 0 {
		t.Fatalf("expected 0 open comments, got %d (err=%v)", len(openOnly), err)
	}
	resolvedOnly, err := store.ListFiltered("ws-1", "mesh/diff/diff.go", "resolved")
	if err != nil || len(resolvedOnly) != 1 {
		t.Fatalf("expected 1 resolved comment, got %d (err=%v)", len(resolvedOnly), err)
	}

	// Reject duplicate ID, traversal filePath, symlink file & symlink parent dir.
	if _, err := store.Add(DiffComment{
		ID:          c1.ID,
		WorkspaceID: "ws-1",
		FilePath:    "a.go",
		Side:        SideNew,
		StartLine:   1,
		Body:        "dup",
	}); !errors.Is(err, ErrCommentExists) {
		t.Fatalf("expected ErrCommentExists, got %v", err)
	}
	if _, err := store.Add(DiffComment{
		WorkspaceID: "ws-1",
		FilePath:    "../escape.go",
		Side:        SideNew,
		StartLine:   1,
		Body:        "bad path",
	}); err == nil {
		t.Fatal("expected error for ../escape.go")
	}

	symDir := filepath.Join(dir, "symdir")
	if err := os.Symlink(t.TempDir(), symDir); err != nil {
		t.Fatal(err)
	}
	symStore := NewCommentStore(filepath.Join(symDir, "nested", "comments.json"))
	if _, err := symStore.Add(DiffComment{
		WorkspaceID: "ws-1",
		FilePath:    "a.go",
		Side:        SideNew,
		StartLine:   1,
		Body:        "nope",
	}); !errors.Is(err, ErrSymlinkForbidden) {
		t.Fatalf("expected ErrSymlinkForbidden for symlink parent dir, got %v", err)
	}

	// Ensure concurrent Add calls remain race-free.
	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		i := i
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, _ = store.Add(DiffComment{
				WorkspaceID: "ws-race",
				FilePath:    "file.go",
				Side:        SideNew,
				StartLine:   i + 1,
				Body:        fmt.Sprintf("concurrent comment %d", i),
			})
		}()
	}
	wg.Wait()
	raced, err := store.List("ws-race")
	if err != nil || len(raced) != 6 {
		t.Fatalf("expected 6 concurrent comments, got %d (err=%v)", len(raced), err)
	}
}
