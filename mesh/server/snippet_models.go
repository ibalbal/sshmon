package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// MaxSnippetSyncBatchSize caps total items + tombstones in a single PUT /api/v1/snippets/sync call.
	MaxSnippetSyncBatchSize = 500
	// MaxSnippetsPerUser caps total live snippets + tombstones stored per account.
	MaxSnippetsPerUser = 2000
	// MaxSnippetContentBytes caps combined byte length of a single snippet's content fields (32 KiB).
	MaxSnippetContentBytes = 32 * 1024
	// MaxSnippetIDBytes caps snippet identifier length.
	MaxSnippetIDBytes = 128
	// MaxSnippetTitleBytes caps snippet title length.
	MaxSnippetTitleBytes = 512
	// MaxSnippetCategoryBytes caps snippet category length.
	MaxSnippetCategoryBytes = 255
	// MaxSnippetTags caps number of tags per snippet.
	MaxSnippetTags = 64
	// MaxSnippetTagBytes caps byte length of a single snippet tag.
	MaxSnippetTagBytes = 256
	// MaxSnippetEncodedListBytes caps JSON-encoded tags_json and server_scope_ids_json columns.
	MaxSnippetEncodedListBytes = 65535
	// MaxSnippetServerScopeIDs caps number of scoped server IDs per snippet.
	MaxSnippetServerScopeIDs = 128
	// MaxSnippetSyncBodyBytes bounds the HTTP request payload for PUT /api/v1/snippets/sync (4 MiB).
	MaxSnippetSyncBodyBytes = 4 * 1024 * 1024
)

// UserSnippetModel stores a user's synced TerminalSnippet or deletion tombstone.
// Indexed uniquely on (user_id, snippet_id) for strict per-account isolation.
// When DeletedAtUnixMs is non-nil, content fields are cleared so deleted data is not retained.
type UserSnippetModel struct {
	ID                   string `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID               string `gorm:"column:user_id;type:varchar(64);not null;uniqueIndex:idx_user_snippets_user_snippet,priority:1;index:idx_user_snippets_user_updated,priority:1;index:idx_user_snippets_user_server_mod,priority:1"`
	SnippetID            string `gorm:"column:snippet_id;type:varchar(128);not null;uniqueIndex:idx_user_snippets_user_snippet,priority:2"`
	Title                string `gorm:"column:title;type:varchar(512);not null;default:''"`
	CommandTemplate      string `gorm:"column:command_template;type:mediumtext;not null"`
	Category             string `gorm:"column:category;type:varchar(255);not null;default:''"`
	TagsJSON             string `gorm:"column:tags_json;type:mediumtext;not null"`
	AutoExecute          bool   `gorm:"column:auto_execute;not null;default:true"`
	ServerScopeIDsJSON   string `gorm:"column:server_scope_ids_json;type:mediumtext;not null"`
	IsBuiltIn            bool   `gorm:"column:is_built_in;not null;default:false"`
	Version              int64  `gorm:"column:version;not null;default:0"`
	CreatedAtUnixMs      int64  `gorm:"column:created_at_unix_ms;not null;default:0"`
	UpdatedAtUnixMs      int64  `gorm:"column:updated_at_unix_ms;not null;default:0;index:idx_user_snippets_user_updated,priority:2"`
	DeletedAtUnixMs      *int64 `gorm:"column:deleted_at_unix_ms;index"`
	CanonicalHash        string `gorm:"column:canonical_hash;type:varchar(64);not null;default:''"`
	ServerModifiedUnixMs int64  `gorm:"column:server_modified_unix_ms;not null;default:0;index:idx_user_snippets_user_server_mod,priority:2"`
}

func (UserSnippetModel) TableName() string { return "user_snippets" }

// SnippetSyncItem matches SSHMonCore's TerminalSnippet sync wire schema byte-for-byte.
type SnippetSyncItem struct {
	ID              string   `json:"id"`
	Title           string   `json:"title"`
	CommandTemplate string   `json:"commandTemplate"`
	Category        string   `json:"category"`
	Tags            []string `json:"tags"`
	AutoExecute     bool     `json:"autoExecute"`
	ServerScopeIDs  []string `json:"serverScopeIds"`
	IsBuiltIn       bool     `json:"isBuiltIn"`
	Version         int64    `json:"version"`
	CreatedAtUnixMs int64    `json:"createdAtUnixMs"`
	UpdatedAtUnixMs int64    `json:"updatedAtUnixMs"`
}

// SnippetSyncTombstone records a deterministic deletion marker preventing zombie resurrection.
type SnippetSyncTombstone struct {
	ID              string `json:"id"`
	Version         int64  `json:"version"`
	DeletedAtUnixMs int64  `json:"deletedAtUnixMs"`
}

// SnippetSyncRequest is the request payload for PUT /api/v1/snippets/sync.
type SnippetSyncRequest struct {
	Items       []SnippetSyncItem      `json:"items"`
	Tombstones  []SnippetSyncTombstone `json:"tombstones"`
	SinceUnixMs *int64                 `json:"sinceUnixMs,omitempty"`
}

// SnippetSyncResponse is the response payload for GET /api/v1/snippets and PUT /api/v1/snippets/sync.
type SnippetSyncResponse struct {
	Items            []SnippetSyncItem      `json:"items"`
	Tombstones       []SnippetSyncTombstone `json:"tombstones"`
	ServerTimeUnixMs int64                  `json:"serverTimeUnixMs"`
	AcceptedCount    *int                   `json:"acceptedCount,omitempty"`
	ConflictCount    *int                   `json:"conflictCount,omitempty"`
}

func (m *UserSnippetModel) IsTombstone() bool {
	return m != nil && m.DeletedAtUnixMs != nil
}

func (m *UserSnippetModel) ToSyncItem() SnippetSyncItem {
	tags := []string{}
	if strings.TrimSpace(m.TagsJSON) != "" {
		_ = json.Unmarshal([]byte(m.TagsJSON), &tags)
		if tags == nil {
			tags = []string{}
		}
	}
	scopes := []string{}
	if strings.TrimSpace(m.ServerScopeIDsJSON) != "" {
		_ = json.Unmarshal([]byte(m.ServerScopeIDsJSON), &scopes)
		if scopes == nil {
			scopes = []string{}
		}
	}
	return SnippetSyncItem{
		ID:              m.SnippetID,
		Title:           m.Title,
		CommandTemplate: m.CommandTemplate,
		Category:        m.Category,
		Tags:            tags,
		AutoExecute:     m.AutoExecute,
		ServerScopeIDs:  scopes,
		IsBuiltIn:       m.IsBuiltIn,
		Version:         m.Version,
		CreatedAtUnixMs: m.CreatedAtUnixMs,
		UpdatedAtUnixMs: m.UpdatedAtUnixMs,
	}
}

func (m *UserSnippetModel) ToTombstone() SnippetSyncTombstone {
	var delMs int64
	if m.DeletedAtUnixMs != nil {
		delMs = *m.DeletedAtUnixMs
	}
	return SnippetSyncTombstone{
		ID:              m.SnippetID,
		Version:         m.Version,
		DeletedAtUnixMs: delMs,
	}
}

// ComputeSnippetCanonicalHash computes the lowercase hex SHA-256 tiebreak digest:
// id\0title\0commandTemplate\0category\0sortedTags(\x1f)\0autoExecute(0|1)\0sortedScopes(\x1f)\0isBuiltIn(0|1)\0createdAtUnixMs
func ComputeSnippetCanonicalHash(item SnippetSyncItem) string {
	sortedTags := append([]string(nil), item.Tags...)
	sort.Strings(sortedTags)
	sortedScopes := append([]string(nil), item.ServerScopeIDs...)
	sort.Strings(sortedScopes)

	autoBit := "0"
	if item.AutoExecute {
		autoBit = "1"
	}
	builtInBit := "0"
	if item.IsBuiltIn {
		builtInBit = "1"
	}

	var b strings.Builder
	b.WriteString(item.ID)
	b.WriteByte(0)
	b.WriteString(item.Title)
	b.WriteByte(0)
	b.WriteString(item.CommandTemplate)
	b.WriteByte(0)
	b.WriteString(item.Category)
	b.WriteByte(0)
	b.WriteString(strings.Join(sortedTags, "\x1f"))
	b.WriteByte(0)
	b.WriteString(autoBit)
	b.WriteByte(0)
	b.WriteString(strings.Join(sortedScopes, "\x1f"))
	b.WriteByte(0)
	b.WriteString(builtInBit)
	b.WriteByte(0)
	b.WriteString(strconv.FormatInt(item.CreatedAtUnixMs, 10))
	sum := sha256.Sum256([]byte(b.String()))
	return hex.EncodeToString(sum[:])
}

func hasSnippetControlChars(s string, allowMultiline bool) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if r == 0 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return true
		}
		if r < 0x20 {
			if allowMultiline && (r == '\n' || r == '\r' || r == '\t') {
				continue
			}
			return true
		}
	}
	return false
}

func validateSnippetID(raw string) (string, error) {
	if hasSnippetControlChars(raw, false) {
		return "", errors.New("snippet id contains invalid control characters")
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("snippet id is required")
	}
	if len(trimmed) > MaxSnippetIDBytes {
		return "", fmt.Errorf("snippet id exceeds %d bytes", MaxSnippetIDBytes)
	}
	if strings.ContainsAny(trimmed, " \t") {
		return "", errors.New("snippet id must not contain whitespace")
	}
	return trimmed, nil
}

func validateSnippetItem(in SnippetSyncItem) (SnippetSyncItem, string, error) {
	id, err := validateSnippetID(in.ID)
	if err != nil {
		return SnippetSyncItem{}, "", err
	}
	if hasSnippetControlChars(in.Title, false) {
		return SnippetSyncItem{}, "", errors.New("snippet title contains invalid control characters")
	}
	if len(in.Title) > MaxSnippetTitleBytes {
		return SnippetSyncItem{}, "", fmt.Errorf("snippet title exceeds %d bytes", MaxSnippetTitleBytes)
	}
	if hasSnippetControlChars(in.Category, false) {
		return SnippetSyncItem{}, "", errors.New("snippet category contains invalid control characters")
	}
	if len(in.Category) > MaxSnippetCategoryBytes {
		return SnippetSyncItem{}, "", fmt.Errorf("snippet category exceeds %d bytes", MaxSnippetCategoryBytes)
	}
	if hasSnippetControlChars(in.CommandTemplate, true) {
		return SnippetSyncItem{}, "", errors.New("snippet commandTemplate contains invalid control characters")
	}
	if len(in.Tags) > MaxSnippetTags {
		return SnippetSyncItem{}, "", fmt.Errorf("snippet tags exceed %d entries", MaxSnippetTags)
	}
	if len(in.ServerScopeIDs) > MaxSnippetServerScopeIDs {
		return SnippetSyncItem{}, "", fmt.Errorf("snippet serverScopeIds exceed %d entries", MaxSnippetServerScopeIDs)
	}
	if in.Version < 0 || in.CreatedAtUnixMs < 0 || in.UpdatedAtUnixMs < 0 {
		return SnippetSyncItem{}, "", errors.New("snippet version and timestamps must be non-negative")
	}

	contentBytes := len(in.Title) + len(in.CommandTemplate) + len(in.Category)
	tags := make([]string, len(in.Tags))
	for i, tag := range in.Tags {
		if hasSnippetControlChars(tag, false) {
			return SnippetSyncItem{}, "", errors.New("snippet tag contains invalid control characters")
		}
		if len(tag) > MaxSnippetTagBytes {
			return SnippetSyncItem{}, "", fmt.Errorf("snippet tag exceeds %d bytes", MaxSnippetTagBytes)
		}
		contentBytes += len(tag)
		tags[i] = tag
	}
	scopes := make([]string, len(in.ServerScopeIDs))
	for i, scope := range in.ServerScopeIDs {
		cleanScope, serr := validateSnippetID(scope)
		if serr != nil {
			return SnippetSyncItem{}, "", errors.New("snippet serverScopeIds entry is invalid")
		}
		contentBytes += len(cleanScope)
		scopes[i] = cleanScope
	}
	if contentBytes > MaxSnippetContentBytes {
		return SnippetSyncItem{}, "", fmt.Errorf("snippet content exceeds %d byte limit", MaxSnippetContentBytes)
	}

	norm := SnippetSyncItem{
		ID:              id,
		Title:           in.Title,
		CommandTemplate: in.CommandTemplate,
		Category:        in.Category,
		Tags:            tags,
		AutoExecute:     in.AutoExecute,
		ServerScopeIDs:  scopes,
		IsBuiltIn:       in.IsBuiltIn,
		Version:         in.Version,
		CreatedAtUnixMs: in.CreatedAtUnixMs,
		UpdatedAtUnixMs: in.UpdatedAtUnixMs,
	}
	return norm, ComputeSnippetCanonicalHash(norm), nil
}

func validateSnippetTombstone(in SnippetSyncTombstone) (SnippetSyncTombstone, error) {
	id, err := validateSnippetID(in.ID)
	if err != nil {
		return SnippetSyncTombstone{}, err
	}
	if in.Version < 0 || in.DeletedAtUnixMs < 0 {
		return SnippetSyncTombstone{}, errors.New("snippet tombstone version and deletedAtUnixMs must be non-negative")
	}
	return SnippetSyncTombstone{
		ID:              id,
		Version:         in.Version,
		DeletedAtUnixMs: in.DeletedAtUnixMs,
	}, nil
}

type snippetCandidate struct {
	id        string
	tombstone bool
	item      SnippetSyncItem
	hash      string
	deletedMs int64
	version   int64
}

func candidateFromModel(m *UserSnippetModel) snippetCandidate {
	if m.IsTombstone() {
		return snippetCandidate{
			id:        m.SnippetID,
			tombstone: true,
			deletedMs: *m.DeletedAtUnixMs,
			version:   m.Version,
		}
	}
	item := m.ToSyncItem()
	h := m.CanonicalHash
	if h == "" {
		h = ComputeSnippetCanonicalHash(item)
	}
	return snippetCandidate{
		id:        m.SnippetID,
		tombstone: false,
		item:      item,
		hash:      h,
		version:   m.Version,
	}
}

// compareSnippetCandidates returns:
//
//	+1 if a strictly wins LWW over b
//	 0 if a and b are equal in LWW state
//	-1 if b strictly wins LWW over a
//
// Rules (identical to SSHMonCore SnippetSyncEngine):
//   - Live vs Tombstone: tombstone wins whenever deletedAtUnixMs >= updatedAtUnixMs.
//   - Tombstone vs Tombstone: higher deletedAtUnixMs, then higher version.
//   - Live vs Live: higher updatedAtUnixMs, then higher version, then lexicographically higher lowercase SHA-256 hash.
func compareSnippetCandidates(a, b snippetCandidate) int {
	switch {
	case a.tombstone && b.tombstone:
		if a.deletedMs != b.deletedMs {
			if a.deletedMs > b.deletedMs {
				return 1
			}
			return -1
		}
		if a.version != b.version {
			if a.version > b.version {
				return 1
			}
			return -1
		}
		return 0

	case a.tombstone && !b.tombstone:
		if a.deletedMs >= b.item.UpdatedAtUnixMs {
			return 1
		}
		return -1

	case !a.tombstone && b.tombstone:
		if b.deletedMs >= a.item.UpdatedAtUnixMs {
			return -1
		}
		return 1

	default:
		if a.item.UpdatedAtUnixMs != b.item.UpdatedAtUnixMs {
			if a.item.UpdatedAtUnixMs > b.item.UpdatedAtUnixMs {
				return 1
			}
			return -1
		}
		if a.version != b.version {
			if a.version > b.version {
				return 1
			}
			return -1
		}
		if a.hash != b.hash {
			if a.hash > b.hash {
				return 1
			}
			return -1
		}
		return 0
	}
}
