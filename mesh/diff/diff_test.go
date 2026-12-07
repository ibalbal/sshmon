package diff

import (
	"bytes"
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

func TestReview190UTF8TrimGitEnvPathspecAndCommentStoreGuards(t *testing.T) {
	// #3: O(1) trailing UTF-8 trim preserves non-UTF-8 Latin-1 bytes inside truncated diffs.
	latin := append([]byte("diff header "), 0xe9)
	latin = append(latin, bytes.Repeat([]byte("a"), 2000)...)
	if got := trimIncompleteTrailingUTF8(latin); len(got) != len(latin) {
		t.Fatalf("latin-1 byte near start wiped buffer: got %d want %d", len(got), len(latin))
	}
	// Truncated 3-byte CJK '中' (E4 B8 AD) -> E4 B8 trimmed cleanly.
	cjk := []byte("ok\xe4\xb8")
	if got := string(trimIncompleteTrailingUTF8(cjk)); got != "ok" {
		t.Fatalf("expected incomplete 3-byte UTF-8 trimmed to 'ok', got %q", got)
	}
	// Truncated 4-byte emoji (F0 9F 98 80) -> F0 9F 98 trimmed cleanly.
	emoji := []byte("ok\xf0\x9f\x98")
	if got := string(trimIncompleteTrailingUTF8(emoji)); got != "ok" {
		t.Fatalf("expected incomplete 4-byte UTF-8 trimmed to 'ok', got %q", got)
	}
	// Complete multi-byte rune preserved.
	full := []byte("ok中😀")
	if got := string(trimIncompleteTrailingUTF8(full)); got != "ok中😀" {
		t.Fatalf("complete UTF-8 altered: got %q", got)
	}

	// Initialize real git repo BEFORE poisoning process GIT_* env vars so gitRun
	// can commit cleanly, then verify Runner's sanitizedGitEnv() isolates git calls.
	repo := initTestRepo(t)
	if err := os.WriteFile(filepath.Join(repo, "latin.txt"), append([]byte{0xe9, '\n'}, bytes.Repeat([]byte("line\n"), 400)...), 0o644); err != nil {
		t.Fatal(err)
	}
	gitRun(t, repo, "add", "latin.txt")

	// #4: sanitizedGitEnv strips dangerous GIT_* + PAGER and sets GIT_TERMINAL_PROMPT=0 once.
	t.Setenv("GIT_DIR", "/tmp/hijack")
	t.Setenv("GIT_WORK_TREE", "/tmp/hijack-wt")
	t.Setenv("GIT_CONFIG_PARAMETERS", "'core.fsmonitor=evil'")
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_INDEX_FILE", "/tmp/idx")
	t.Setenv("GIT_TERMINAL_PROMPT", "1")
	t.Setenv("PAGER", "evil-pager")
	envList := sanitizedGitEnv()
	promptCount := 0
	for _, kv := range envList {
		if strings.HasPrefix(kv, "GIT_DIR=") ||
			strings.HasPrefix(kv, "GIT_WORK_TREE=") ||
			strings.HasPrefix(kv, "GIT_CONFIG") ||
			strings.HasPrefix(kv, "GIT_INDEX_FILE=") ||
			strings.HasPrefix(kv, "PAGER=") {
			t.Fatalf("sanitizedGitEnv failed to strip %q", kv)
		}
		if kv == "GIT_TERMINAL_PROMPT=1" {
			t.Fatal("sanitizedGitEnv kept GIT_TERMINAL_PROMPT=1")
		}
		if kv == "GIT_TERMINAL_PROMPT=0" {
			promptCount++
		}
	}
	if promptCount != 1 {
		t.Fatalf("expected exactly 1 GIT_TERMINAL_PROMPT=0, got %d", promptCount)
	}

	// Runner Summary & Patch must still succeed while GIT_DIR / GIT_CONFIG_COUNT poison os.Environ!
	runner := NewRunner(WithMinInterval(0))
	if sum, serr := runner.Summary(context.Background(), repo, "", true); serr != nil || len(sum.Files) != 1 {
		t.Fatalf("Summary failed under poisoned GIT_* env: sum=%+v err=%v", sum, serr)
	}
	p, err := runner.Patch(context.Background(), repo, "", "latin.txt", true, 512)
	if err != nil {
		t.Fatalf("latin.txt bounded Patch failed: %v", err)
	}
	if !p.Truncated || p.Bytes < 450 {
		t.Fatalf("expected truncated non-UTF-8 patch preserving ~512 bytes, got truncated=%v bytes=%d", p.Truncated, p.Bytes)
	}

	// #4: ':' pathspec magic rejected.
	for _, magic := range []string{":/", ":(glob)**", ":(top)hello.txt", "a:b.txt"} {
		if _, err := runner.Patch(context.Background(), repo, "", magic, false, 0); !errors.Is(err, ErrInvalidPath) {
			t.Errorf("Patch(%q) expected ErrInvalidPath, got %v", magic, err)
		}
	}

	// Polish (f): symlink resolving into .git metadata inside repoRoot rejected.
	gitCfgLink := filepath.Join(repo, "sneaky_cfg")
	if err := os.Symlink(filepath.Join(repo, ".git", "config"), gitCfgLink); err != nil {
		t.Fatal(err)
	}
	if _, err := runner.Patch(context.Background(), repo, "", "sneaky_cfg", false, 0); !errors.Is(err, ErrPathEscape) {
		t.Fatalf("expected ErrPathEscape for symlink into .git/config, got %v", err)
	}

	// #5: intermediate symlink ancestor WITH EXISTING subdir rejected by CommentStore.
	base := t.TempDir()
	outside := t.TempDir()
	existingSub := filepath.Join(outside, "existing_sub")
	if err := os.MkdirAll(existingSub, 0o700); err != nil {
		t.Fatal(err)
	}
	sym := filepath.Join(base, "symdir")
	if err := os.Symlink(outside, sym); err != nil {
		t.Fatal(err)
	}
	storeViaSym := NewCommentStore(filepath.Join(sym, "existing_sub", "comments.json"))
	if _, err := storeViaSym.Add(DiffComment{
		WorkspaceID: "ws-1",
		FilePath:    "a.go",
		Side:        SideNew,
		StartLine:   1,
		Body:        "blocked",
	}); !errors.Is(err, ErrSymlinkForbidden) {
		t.Fatalf("expected ErrSymlinkForbidden for existing subdir under symlink ancestor, got %v", err)
	}

	// #5: symlink leaf file rejected on read via O_NOFOLLOW.
	realFile := filepath.Join(outside, "real.json")
	if err := os.WriteFile(realFile, []byte(`{"version":1,"workspaces":{}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	leafLink := filepath.Join(base, "leaf_link.json")
	if err := os.Symlink(realFile, leafLink); err != nil {
		t.Fatal(err)
	}
	if _, err := NewCommentStore(leafLink).List("ws-1"); !errors.Is(err, ErrSymlinkForbidden) {
		t.Fatalf("expected ErrSymlinkForbidden for symlink leaf file, got %v", err)
	}

	// #5: saveLocked refuses writing > MaxStoreFileBytes without bricking existing file.
	capPath := filepath.Join(base, "cap.json")
	capStore := NewCommentStore(capPath)
	if _, err := capStore.Add(DiffComment{
		WorkspaceID: "ws-cap",
		FilePath:    "a.go",
		Side:        SideNew,
		StartLine:   1,
		Body:        "small seed",
	}); err != nil {
		t.Fatal(err)
	}
	bigDoc := commentStoreFile{
		Version: commentStoreVersion,
		Workspaces: map[string][]DiffComment{
			"ws-cap": {{
				ID:          "huge",
				WorkspaceID: "ws-cap",
				FilePath:    "a.go",
				Side:        SideNew,
				StartLine:   1,
				EndLine:     1,
				Body:        strings.Repeat("x", MaxStoreFileBytes+16),
				Status:      StatusOpen,
				Replies:     []DiffReply{},
			}},
		},
	}
	capStore.mu.Lock()
	saveErr := capStore.saveLocked(bigDoc)
	capStore.mu.Unlock()
	if !errors.Is(saveErr, ErrStoreLimitReached) {
		t.Fatalf("expected ErrStoreLimitReached when saving > MaxStoreFileBytes, got %v", saveErr)
	}
	// Existing seed file remains readable (not self-bricked).
	list, err := capStore.List("ws-cap")
	if err != nil || len(list) != 1 || list[0].Body != "small seed" {
		t.Fatalf("existing store corrupted after oversized save rejection: list=%+v err=%v", list, err)
	}
}
