package diff

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	commentStoreVersion = 1

	// MaxCommentsPerWorkspace bounds stored review comments per workspace.
	MaxCommentsPerWorkspace = 500
	// MaxWorkspacesInStore bounds total distinct workspaces in a single JSON store.
	MaxWorkspacesInStore = 200
	// MaxTotalComments bounds total stored review comments across all workspaces.
	MaxTotalComments = 5000
	// MaxRepliesPerComment bounds reply thread depth per comment.
	MaxRepliesPerComment = 200
	// MaxCommentBodyRunes caps comment and reply body text length.
	MaxCommentBodyRunes = 8000
	// MaxAnchorTextRunes caps optional code anchor snippet length.
	MaxAnchorTextRunes = 512
	// MaxIdentifierBytes caps workspaceId, commentId, and author fields.
	MaxIdentifierBytes = 128
	// MaxStoreFileBytes caps comment store JSON reads against memory exhaustion.
	MaxStoreFileBytes = 8 * 1024 * 1024
)

var (
	// ErrCommentNotFound is returned when replying to an unknown comment ID.
	ErrCommentNotFound = errors.New("diff comment not found")
	// ErrCommentExists is returned when adding a comment with a duplicate ID.
	ErrCommentExists = errors.New("diff comment id already exists")
	// ErrInvalidComment is returned when a comment or reply fails validation.
	ErrInvalidComment = errors.New("invalid diff comment")
	// ErrStoreLimitReached is returned when store workspace/comment/reply caps are exceeded.
	ErrStoreLimitReached = errors.New("diff comment store limit reached")
	// ErrSymlinkForbidden is returned when the store file or parent directory is a symlink.
	ErrSymlinkForbidden = errors.New("symlink is forbidden for comment store")
)

// CommentSide identifies which side of a diff hunk a review comment anchors to.
type CommentSide string

const (
	SideOld CommentSide = "old"
	SideNew CommentSide = "new"
)

// Valid reports whether s is a supported CommentSide.
func (s CommentSide) Valid() bool {
	return s == SideOld || s == SideNew
}

// CommentStatus enumerates canonical diff review comment lifecycle states.
type CommentStatus string

const (
	StatusOpen        CommentStatus = "open"
	StatusSentToAgent CommentStatus = "sent_to_agent"
	StatusResolved    CommentStatus = "resolved"
)

// Valid reports whether s is a supported CommentStatus.
func (s CommentStatus) Valid() bool {
	return s == StatusOpen || s == StatusSentToAgent || s == StatusResolved
}

// DiffReply represents a single reply message on a DiffComment thread.
type DiffReply struct {
	ID              string `json:"id"`
	Author          string `json:"author"`
	Body            string `json:"body"`
	CreatedAtUnixMs int64  `json:"createdAtUnixMs"`
}

// SafeSummary returns a secret-redacted, single-line summary of the reply body.
func (r DiffReply) SafeSummary(maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = proto.DefaultMaxSummaryRunes
	}
	return proto.RedactPreview(r.Body, maxRunes)
}

// DiffComment represents a line-anchored review comment partitioned by workspaceId.
type DiffComment struct {
	ID              string        `json:"id"`
	WorkspaceID     string        `json:"workspaceId"`
	FilePath        string        `json:"filePath"`
	Side            CommentSide   `json:"side"`
	StartLine       int           `json:"startLine"`
	EndLine         int           `json:"endLine"`
	AnchorText      string        `json:"anchorText,omitempty"`
	Body            string        `json:"body"`
	Status          CommentStatus `json:"status"`
	CreatedAtUnixMs int64         `json:"createdAtUnixMs"`
	UpdatedAtUnixMs int64         `json:"updatedAtUnixMs"`
	Replies         []DiffReply   `json:"replies"`
}

// SafeSummary returns a secret-redacted, single-line summary of the comment body.
func (c DiffComment) SafeSummary(maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = proto.DefaultMaxSummaryRunes
	}
	return proto.RedactPreview(c.Body, maxRunes)
}

func (c DiffComment) clone() DiffComment {
	out := c
	if c.Replies == nil {
		out.Replies = []DiffReply{}
	} else {
		out.Replies = make([]DiffReply, len(c.Replies))
		copy(out.Replies, c.Replies)
	}
	return out
}

type commentStoreFile struct {
	Version    int                      `json:"version"`
	Workspaces map[string][]DiffComment `json:"workspaces"`
}

// CommentStore persists per-workspace diff review comments in an atomic 0600 JSON file
// inside a verified non-symlink parent directory.
type CommentStore struct {
	mu   sync.Mutex
	path string
	now  func() time.Time
}

// NewCommentStore returns a CommentStore backed by filePath.
func NewCommentStore(filePath string) *CommentStore {
	return &CommentStore{
		path: strings.TrimSpace(filePath),
		now:  time.Now,
	}
}

// Path returns the configured store file path.
func (s *CommentStore) Path() string {
	if s == nil {
		return ""
	}
	return s.path
}

// ValidateWorkspaceID checks that wsID is non-empty, UTF-8, bounded, and free of control chars.
func ValidateWorkspaceID(wsID string) (string, error) {
	return validateIdentifier(wsID, "workspaceId", true)
}

// List returns all comments stored for wsID (never nil on success).
func (s *CommentStore) List(wsID string) ([]DiffComment, error) {
	return s.ListFiltered(wsID, "", "")
}

// ListFiltered returns comments for wsID optionally filtered by repo-relative
// filePath and status ("", "all", "open", "sent_to_agent", or "resolved").
func (s *CommentStore) ListFiltered(wsID, filePath, status string) ([]DiffComment, error) {
	if s == nil || s.path == "" {
		return nil, fmt.Errorf("%w: store path is required", ErrInvalidComment)
	}
	cleanWS, err := ValidateWorkspaceID(wsID)
	if err != nil {
		return nil, err
	}
	cleanFile := ""
	if strings.TrimSpace(filePath) != "" {
		cleanFile, err = ValidateRelPath(filePath)
		if err != nil {
			return nil, err
		}
	}
	statusFilter := strings.TrimSpace(status)
	if statusFilter != "" && statusFilter != "all" && !CommentStatus(statusFilter).Valid() {
		return nil, fmt.Errorf("%w: unsupported status filter %q", ErrInvalidComment, status)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return nil, err
	}
	list := doc.Workspaces[cleanWS]
	out := make([]DiffComment, 0, len(list))
	for _, c := range list {
		if cleanFile != "" && c.FilePath != cleanFile {
			continue
		}
		if statusFilter != "" && statusFilter != "all" && string(c.Status) != statusFilter {
			continue
		}
		out = append(out, c.clone())
	}
	return out, nil
}

// Add validates and persists a new DiffComment for comment.WorkspaceID atomically with mode 0600.
func (s *CommentStore) Add(comment DiffComment) (DiffComment, error) {
	if s == nil || s.path == "" {
		return DiffComment{}, fmt.Errorf("%w: store path is required", ErrInvalidComment)
	}
	cleanWS, err := ValidateWorkspaceID(comment.WorkspaceID)
	if err != nil {
		return DiffComment{}, err
	}
	cleanFile, err := ValidateRelPath(comment.FilePath)
	if err != nil {
		return DiffComment{}, fmt.Errorf("%w: %v", ErrInvalidComment, err)
	}
	cleanID, err := validateIdentifier(comment.ID, "id", false)
	if err != nil {
		return DiffComment{}, err
	}
	if cleanID == "" {
		cleanID = newRandomID("cmt")
	}
	side := comment.Side
	if side == "" {
		side = SideNew
	}
	if !side.Valid() {
		return DiffComment{}, fmt.Errorf("%w: invalid side %q (expected old|new)", ErrInvalidComment, comment.Side)
	}
	if comment.StartLine < 1 {
		return DiffComment{}, fmt.Errorf("%w: startLine must be >= 1", ErrInvalidComment)
	}
	endLine := comment.EndLine
	if endLine == 0 {
		endLine = comment.StartLine
	}
	if endLine < comment.StartLine {
		return DiffComment{}, fmt.Errorf("%w: endLine (%d) must be >= startLine (%d)", ErrInvalidComment, endLine, comment.StartLine)
	}
	body, err := validateCommentText(comment.Body, "body", MaxCommentBodyRunes, true)
	if err != nil {
		return DiffComment{}, err
	}
	anchor, err := validateCommentText(comment.AnchorText, "anchorText", MaxAnchorTextRunes, false)
	if err != nil {
		return DiffComment{}, err
	}
	status := comment.Status
	if status == "" {
		status = StatusOpen
	}
	if !status.Valid() {
		return DiffComment{}, fmt.Errorf("%w: invalid status %q", ErrInvalidComment, comment.Status)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DiffComment{}, err
	}
	if _, exists := doc.Workspaces[cleanWS]; !exists && len(doc.Workspaces) >= MaxWorkspacesInStore {
		return DiffComment{}, fmt.Errorf("%w: max workspaces (%d)", ErrStoreLimitReached, MaxWorkspacesInStore)
	}
	existing := doc.Workspaces[cleanWS]
	if len(existing) >= MaxCommentsPerWorkspace {
		return DiffComment{}, fmt.Errorf("%w: max comments per workspace (%d)", ErrStoreLimitReached, MaxCommentsPerWorkspace)
	}
	total := 0
	for _, list := range doc.Workspaces {
		total += len(list)
	}
	if total >= MaxTotalComments {
		return DiffComment{}, fmt.Errorf("%w: max total comments (%d)", ErrStoreLimitReached, MaxTotalComments)
	}
	for _, c := range existing {
		if c.ID == cleanID {
			return DiffComment{}, fmt.Errorf("%w: %s", ErrCommentExists, cleanID)
		}
	}

	nowMs := s.now().UnixMilli()
	createdMs := comment.CreatedAtUnixMs
	if createdMs <= 0 {
		createdMs = nowMs
	}
	updatedMs := comment.UpdatedAtUnixMs
	if updatedMs < createdMs {
		updatedMs = createdMs
	}

	replies := make([]DiffReply, 0, len(comment.Replies))
	if len(comment.Replies) > MaxRepliesPerComment {
		return DiffComment{}, fmt.Errorf("%w: max replies per comment (%d)", ErrStoreLimitReached, MaxRepliesPerComment)
	}
	for _, rep := range comment.Replies {
		cleanRep, rerr := normalizeReply(rep, nowMs)
		if rerr != nil {
			return DiffComment{}, rerr
		}
		replies = append(replies, cleanRep)
	}

	stored := DiffComment{
		ID:              cleanID,
		WorkspaceID:     cleanWS,
		FilePath:        cleanFile,
		Side:            side,
		StartLine:       comment.StartLine,
		EndLine:         endLine,
		AnchorText:      anchor,
		Body:            body,
		Status:          status,
		CreatedAtUnixMs: createdMs,
		UpdatedAtUnixMs: updatedMs,
		Replies:         replies,
	}
	doc.Workspaces[cleanWS] = append(existing, stored)
	if err := s.saveLocked(doc); err != nil {
		return DiffComment{}, err
	}
	return stored.clone(), nil
}

// AddReply appends a reply to commentID within wsID and optionally marks the
// comment resolved, persisting atomically with mode 0600.
func (s *CommentStore) AddReply(wsID, commentID, author, body string, resolve bool) (DiffComment, DiffReply, error) {
	if s == nil || s.path == "" {
		return DiffComment{}, DiffReply{}, fmt.Errorf("%w: store path is required", ErrInvalidComment)
	}
	cleanWS, err := ValidateWorkspaceID(wsID)
	if err != nil {
		return DiffComment{}, DiffReply{}, err
	}
	cleanCommentID, err := validateIdentifier(commentID, "commentId", true)
	if err != nil {
		return DiffComment{}, DiffReply{}, err
	}
	if strings.TrimSpace(author) == "" {
		author = "agent"
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	nowMs := s.now().UnixMilli()
	reply, err := normalizeReply(DiffReply{
		Author:          author,
		Body:            body,
		CreatedAtUnixMs: nowMs,
	}, nowMs)
	if err != nil {
		return DiffComment{}, DiffReply{}, err
	}

	doc, err := s.loadLocked()
	if err != nil {
		return DiffComment{}, DiffReply{}, err
	}
	list := doc.Workspaces[cleanWS]
	idx := -1
	for i := range list {
		if list[i].ID == cleanCommentID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return DiffComment{}, DiffReply{}, fmt.Errorf("%w: %s", ErrCommentNotFound, cleanCommentID)
	}
	if len(list[idx].Replies) >= MaxRepliesPerComment {
		return DiffComment{}, DiffReply{}, fmt.Errorf("%w: max replies per comment (%d)", ErrStoreLimitReached, MaxRepliesPerComment)
	}

	list[idx].Replies = append(list[idx].Replies, reply)
	if resolve {
		list[idx].Status = StatusResolved
	}
	if nowMs > list[idx].UpdatedAtUnixMs {
		list[idx].UpdatedAtUnixMs = nowMs
	} else {
		list[idx].UpdatedAtUnixMs++
	}
	doc.Workspaces[cleanWS] = list

	if err := s.saveLocked(doc); err != nil {
		return DiffComment{}, DiffReply{}, err
	}
	return list[idx].clone(), reply, nil
}

func normalizeReply(rep DiffReply, nowMs int64) (DiffReply, error) {
	cleanID, err := validateIdentifier(rep.ID, "reply.id", false)
	if err != nil {
		return DiffReply{}, err
	}
	if cleanID == "" {
		cleanID = newRandomID("rpl")
	}
	cleanAuthor, err := validateIdentifier(rep.Author, "author", true)
	if err != nil {
		return DiffReply{}, err
	}
	cleanBody, err := validateCommentText(rep.Body, "body", MaxCommentBodyRunes, true)
	if err != nil {
		return DiffReply{}, err
	}
	ts := rep.CreatedAtUnixMs
	if ts <= 0 {
		ts = nowMs
	}
	return DiffReply{
		ID:              cleanID,
		Author:          cleanAuthor,
		Body:            cleanBody,
		CreatedAtUnixMs: ts,
	}, nil
}

func (s *CommentStore) loadLocked() (commentStoreFile, error) {
	empty := commentStoreFile{
		Version:    commentStoreVersion,
		Workspaces: make(map[string][]DiffComment),
	}
	if err := verifyNonSymlinkParent(s.path, false); err != nil {
		return empty, err
	}
	f, info, err := openRegularNoFollow(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return empty, nil
		}
		return empty, err
	}
	defer f.Close()
	if info.Size() > MaxStoreFileBytes {
		return empty, fmt.Errorf("%w: store file exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxStoreFileBytes+1))
	if err != nil {
		return empty, err
	}
	if len(data) > MaxStoreFileBytes {
		return empty, fmt.Errorf("%w: store file exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return empty, nil
	}
	var doc commentStoreFile
	if err := json.Unmarshal(data, &doc); err != nil {
		return empty, fmt.Errorf("parse comment store json: %w", err)
	}
	if doc.Workspaces == nil {
		doc.Workspaces = make(map[string][]DiffComment)
	}
	for ws, items := range doc.Workspaces {
		for i := range items {
			if items[i].Replies == nil {
				items[i].Replies = []DiffReply{}
			}
		}
		doc.Workspaces[ws] = items
	}
	if doc.Version == 0 {
		doc.Version = commentStoreVersion
	}
	return doc, nil
}

func (s *CommentStore) saveLocked(doc commentStoreFile) error {
	if err := verifyNonSymlinkParent(s.path, true); err != nil {
		return err
	}
	if info, err := os.Lstat(s.path); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.Base(s.path))
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w: store target is not a regular file", ErrInvalidComment)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	doc.Version = commentStoreVersion
	encoded, err := json.Marshal(doc)
	if err != nil {
		return err
	}
	encoded = append(encoded, '\n')
	if len(encoded) > MaxStoreFileBytes {
		return fmt.Errorf("%w: encoded store exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	return writeAtomicFile0600(s.path, encoded)
}

func isAllowedDarwinSystemSymlink(p string) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	cleaned := filepath.Clean(p)
	var wantTarget string
	switch cleaned {
	case "/var":
		wantTarget = "private/var"
	case "/tmp":
		wantTarget = "private/tmp"
	case "/etc":
		wantTarget = "private/etc"
	default:
		return false
	}
	target, err := os.Readlink(cleaned)
	if err != nil {
		return false
	}
	return target == wantTarget || target == "/"+wantTarget
}

func verifyNoSymlinkAncestors(dir string) error {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	cleaned := filepath.Clean(absDir)
	var chain []string
	for cur := cleaned; ; {
		chain = append(chain, cur)
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	// Walk from filesystem root downward, verifying every existing directory segment.
	for i := len(chain) - 1; i >= 0; i-- {
		seg := chain[i]
		info, lerr := os.Lstat(seg)
		if lerr != nil {
			if errors.Is(lerr, os.ErrNotExist) {
				break
			}
			return lerr
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if isAllowedDarwinSystemSymlink(seg) {
				continue
			}
			return fmt.Errorf("%w: ancestor directory is a symlink", ErrSymlinkForbidden)
		}
		if !info.IsDir() {
			return fmt.Errorf("%w: parent path is not a directory", ErrInvalidPath)
		}
	}
	return nil
}

func verifyNonSymlinkParent(filePath string, create bool) error {
	if hasControlChars(filePath) || !utf8.ValidString(filePath) {
		return fmt.Errorf("%w: invalid store path", ErrInvalidPath)
	}
	dir := filepath.Dir(filePath)
	if dir == "" || dir == "." {
		return nil
	}
	if err := verifyNoSymlinkAncestors(dir); err != nil {
		return err
	}
	if create {
		if _, err := os.Lstat(dir); errors.Is(err, os.ErrNotExist) {
			if mkErr := os.MkdirAll(dir, 0o700); mkErr != nil {
				return mkErr
			}
		}
		if err := verifyNoSymlinkAncestors(dir); err != nil {
			return err
		}
	}
	return nil
}

func writeAtomicFile0600(dstPath string, data []byte) error {
	dir := filepath.Dir(dstPath)
	tmp, err := os.CreateTemp(dir, ".airtty-comments-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, dstPath); err != nil {
		return err
	}
	keep = true
	return nil
}

func validateIdentifier(raw, field string, required bool) (string, error) {
	if hasControlChars(raw) || !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: %s contains control characters or invalid UTF-8", ErrInvalidComment, field)
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", ErrInvalidComment, field)
		}
		return "", nil
	}
	if len(trimmed) > MaxIdentifierBytes {
		return "", fmt.Errorf("%w: %s exceeds %d bytes", ErrInvalidComment, field, MaxIdentifierBytes)
	}
	return trimmed, nil
}

func validateCommentText(raw, field string, maxRunes int, required bool) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: %s must be valid UTF-8", ErrInvalidComment, field)
	}
	for _, r := range raw {
		if r == 0 || (r < 0x20 && r != '\n' && r != '\r' && r != '\t') || r == 0x7f {
			return "", fmt.Errorf("%w: %s contains disallowed control characters", ErrInvalidComment, field)
		}
	}
	normalized := strings.ReplaceAll(raw, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")
	trimmed := strings.TrimSpace(normalized)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", ErrInvalidComment, field)
		}
		return "", nil
	}
	if utf8.RuneCountInString(trimmed) > maxRunes {
		return "", fmt.Errorf("%w: %s exceeds %d character limit", ErrInvalidComment, field, maxRunes)
	}
	return trimmed, nil
}

func newRandomID(prefix string) string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err == nil {
		return prefix + "-" + hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("%s-%d", prefix, time.Now().UnixNano())
}
