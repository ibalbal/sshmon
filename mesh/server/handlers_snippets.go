package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"

	"github.com/google/uuid"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

func decodeSnippetSyncBody(w http.ResponseWriter, r *http.Request, dst *SnippetSyncRequest) (int, error) {
	if r.Body == nil {
		return http.StatusBadRequest, errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, MaxSnippetSyncBodyBytes)
	defer limited.Close()

	dec := json.NewDecoder(limited)
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, fmt.Errorf("request body exceeds %d byte limit", MaxSnippetSyncBodyBytes)
		}
		return http.StatusBadRequest, errors.New("invalid json request body")
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return http.StatusBadRequest, errors.New("unexpected trailing data in json body")
	}
	return 0, nil
}

func queryUserSnippets(db *gorm.DB, userID string, sinceUnixMs int64) ([]SnippetSyncItem, []SnippetSyncTombstone, error) {
	q := db.Where("user_id = ?", userID)
	if sinceUnixMs > 0 {
		// Filter by server-assigned commit timestamp so offline or clock-skewed
		// client edits uploaded after a peer's last poll are never skipped.
		q = q.Where("server_modified_unix_ms > ?", sinceUnixMs)
	}
	var rows []UserSnippetModel
	if err := q.Order("snippet_id ASC").Find(&rows).Error; err != nil {
		return nil, nil, err
	}
	items := make([]SnippetSyncItem, 0, len(rows))
	tombstones := make([]SnippetSyncTombstone, 0)
	for i := range rows {
		if rows[i].IsTombstone() {
			tombstones = append(tombstones, rows[i].ToTombstone())
		} else {
			items = append(items, rows[i].ToSyncItem())
		}
	}
	return items, tombstones, nil
}

// handleGetSnippets serves GET /api/v1/snippets?sinceUnixMs=<int64> from readDB
// with strict same-account isolation and zero snippet content logging.
func (s *Server) handleGetSnippets(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var sinceUnixMs int64
	if raw := strings.TrimSpace(r.URL.Query().Get("sinceUnixMs")); raw != "" {
		parsed, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || parsed < 0 {
			writeError(w, http.StatusBadRequest, "invalid sinceUnixMs parameter")
			return
		}
		sinceUnixMs = parsed
	}

	items, tombstones, err := queryUserSnippets(s.readerDB(), user.ID, sinceUnixMs)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load snippets")
		return
	}
	writeJSON(w, http.StatusOK, SnippetSyncResponse{
		Items:            items,
		Tombstones:       tombstones,
		ServerTimeUnixMs: s.nowUTC().UnixMilli(),
	})
}

// handleSyncSnippets serves PUT /api/v1/snippets/sync inside a single atomic writeDB
// transaction performing deterministic LWW merge with tombstone-wins-on-tie semantics.
func (s *Server) handleSyncSnippets(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req SnippetSyncRequest
	if status, err := decodeSnippetSyncBody(w, r, &req); err != nil {
		writeError(w, status, err.Error())
		return
	}

	totalIncoming := len(req.Items) + len(req.Tombstones)
	if totalIncoming > MaxSnippetSyncBatchSize {
		writeError(w, http.StatusRequestEntityTooLarge, fmt.Sprintf("sync batch exceeds maximum %d items", MaxSnippetSyncBatchSize))
		return
	}
	var sinceUnixMs int64
	if req.SinceUnixMs != nil {
		if *req.SinceUnixMs < 0 {
			writeError(w, http.StatusBadRequest, "sinceUnixMs must be non-negative")
			return
		}
		sinceUnixMs = *req.SinceUnixMs
	}

	// Validate every entry and deterministically collapse intra-batch duplicates first.
	mergedIn := make(map[string]snippetCandidate, totalIncoming)
	for _, rawItem := range req.Items {
		norm, hash, err := validateSnippetItem(rawItem)
		if err != nil {
			// Return generic validation error without echoing snippet content.
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		cand := snippetCandidate{
			id:        norm.ID,
			tombstone: false,
			item:      norm,
			hash:      hash,
			version:   norm.Version,
		}
		if prev, exists := mergedIn[cand.id]; !exists || compareSnippetCandidates(cand, prev) > 0 {
			mergedIn[cand.id] = cand
		}
	}
	for _, rawTomb := range req.Tombstones {
		norm, err := validateSnippetTombstone(rawTomb)
		if err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		cand := snippetCandidate{
			id:        norm.ID,
			tombstone: true,
			deletedMs: norm.DeletedAtUnixMs,
			version:   norm.Version,
		}
		if prev, exists := mergedIn[cand.id]; !exists || compareSnippetCandidates(cand, prev) > 0 {
			mergedIn[cand.id] = cand
		}
	}

	sortedIDs := make([]string, 0, len(mergedIn))
	for id := range mergedIn {
		sortedIDs = append(sortedIDs, id)
	}
	sort.Strings(sortedIDs)

	nowMs := s.nowUTC().UnixMilli()
	accepted := 0
	conflicts := 0
	var (
		outItems []SnippetSyncItem
		outTombs []SnippetSyncTombstone
	)

	err := s.db.Transaction(func(tx *gorm.DB) error {
		if len(sortedIDs) > 0 {
			isNonSQLite := tx.Dialector != nil && tx.Dialector.Name() != "sqlite"
			if isNonSQLite {
				// Lock the owning user row first (consistent users -> user_snippets order)
				// so concurrent per-user syncs cannot bypass the 2000-row quota under REPEATABLE READ.
				var ownerLock struct{ ID string }
				if err := tx.Model(&UserModel{}).
					Select("id").
					Clauses(clause.Locking{Strength: "UPDATE"}).
					Where("id = ?", user.ID).
					First(&ownerLock).Error; err != nil {
					return err
				}
			}
			existingQuery := tx.Where("user_id = ? AND snippet_id IN ?", user.ID, sortedIDs).Order("snippet_id ASC")
			if isNonSQLite {
				// Serialize concurrent per-user LWW updates on MySQL/InnoDB in deterministic
				// snippet_id order to prevent lost updates, zombie resurrection, and deadlocks.
				existingQuery = existingQuery.Clauses(clause.Locking{Strength: "UPDATE"})
			}
			var existingRows []UserSnippetModel
			if err := existingQuery.Find(&existingRows).Error; err != nil {
				return err
			}
			existingByID := make(map[string]*UserSnippetModel, len(existingRows))
			for i := range existingRows {
				existingByID[existingRows[i].SnippetID] = &existingRows[i]
			}

			netNew := 0
			for _, id := range sortedIDs {
				if _, exists := existingByID[id]; !exists {
					netNew++
				}
			}
			if netNew > 0 {
				var totalExisting int64
				if err := tx.Model(&UserSnippetModel{}).Where("user_id = ?", user.ID).Count(&totalExisting).Error; err != nil {
					return err
				}
				if totalExisting+int64(netNew) > MaxSnippetsPerUser {
					return &httpStatusError{
						code:    http.StatusRequestEntityTooLarge,
						message: fmt.Sprintf("snippet quota exceeded (max %d per account)", MaxSnippetsPerUser),
					}
				}
			}

			for _, id := range sortedIDs {
				inCand := mergedIn[id]
				existing, exists := existingByID[id]
				if !exists {
					row, merr := buildSnippetModel(uuid.NewString(), user.ID, inCand, nowMs)
					if merr != nil {
						return merr
					}
					if err := tx.Create(&row).Error; err != nil {
						return err
					}
					accepted++
					continue
				}

				exCand := candidateFromModel(existing)
				cmp := compareSnippetCandidates(inCand, exCand)
				if cmp > 0 {
					row, merr := buildSnippetModel(existing.ID, user.ID, inCand, nowMs)
					if merr != nil {
						return merr
					}
					if err := tx.Model(&UserSnippetModel{}).
						Where("id = ? AND user_id = ?", existing.ID, user.ID).
						Updates(map[string]any{
							"title":                   row.Title,
							"command_template":        row.CommandTemplate,
							"category":                row.Category,
							"tags_json":               row.TagsJSON,
							"auto_execute":            row.AutoExecute,
							"server_scope_ids_json":   row.ServerScopeIDsJSON,
							"is_built_in":             row.IsBuiltIn,
							"version":                 row.Version,
							"created_at_unix_ms":      row.CreatedAtUnixMs,
							"updated_at_unix_ms":      row.UpdatedAtUnixMs,
							"deleted_at_unix_ms":      row.DeletedAtUnixMs,
							"canonical_hash":          row.CanonicalHash,
							"server_modified_unix_ms": row.ServerModifiedUnixMs,
						}).Error; err != nil {
						return err
					}
					accepted++
				} else if cmp < 0 {
					conflicts++
				}
			}
		}

		var qerr error
		outItems, outTombs, qerr = queryUserSnippets(tx, user.ID, sinceUnixMs)
		return qerr
	})
	if err != nil {
		var statusErr *httpStatusError
		if errors.As(err, &statusErr) {
			writeError(w, statusErr.code, statusErr.message)
			return
		}
		if isUniqueConstraintError(err) || isDeadlockOrLockConflictError(err) {
			writeError(w, http.StatusConflict, "concurrent snippet sync conflict; retry")
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to sync snippets")
		return
	}

	writeJSON(w, http.StatusOK, SnippetSyncResponse{
		Items:            outItems,
		Tombstones:       outTombs,
		ServerTimeUnixMs: nowMs,
		AcceptedCount:    &accepted,
		ConflictCount:    &conflicts,
	})
}

func buildSnippetModel(rowID, userID string, cand snippetCandidate, serverModMs int64) (UserSnippetModel, error) {
	if cand.tombstone {
		delMs := cand.deletedMs
		return UserSnippetModel{
			ID:                   rowID,
			UserID:               userID,
			SnippetID:            cand.id,
			Title:                "",
			CommandTemplate:      "",
			Category:             "",
			TagsJSON:             "[]",
			AutoExecute:          false,
			ServerScopeIDsJSON:   "[]",
			IsBuiltIn:            false,
			Version:              cand.version,
			CreatedAtUnixMs:      0,
			UpdatedAtUnixMs:      0,
			DeletedAtUnixMs:      &delMs,
			CanonicalHash:        "",
			ServerModifiedUnixMs: serverModMs,
		}, nil
	}
	tagsStr, err := marshalJSONNoEscapeHTML(cand.item.Tags)
	if err != nil {
		return UserSnippetModel{}, err
	}
	if len(tagsStr) > MaxSnippetEncodedListBytes {
		return UserSnippetModel{}, &httpStatusError{
			code:    http.StatusBadRequest,
			message: "encoded snippet tags exceed storage limit",
		}
	}
	scopesStr, err := marshalJSONNoEscapeHTML(cand.item.ServerScopeIDs)
	if err != nil {
		return UserSnippetModel{}, err
	}
	if len(scopesStr) > MaxSnippetEncodedListBytes {
		return UserSnippetModel{}, &httpStatusError{
			code:    http.StatusBadRequest,
			message: "encoded snippet serverScopeIds exceed storage limit",
		}
	}
	return UserSnippetModel{
		ID:                   rowID,
		UserID:               userID,
		SnippetID:            cand.id,
		Title:                cand.item.Title,
		CommandTemplate:      cand.item.CommandTemplate,
		Category:             cand.item.Category,
		TagsJSON:             tagsStr,
		AutoExecute:          cand.item.AutoExecute,
		ServerScopeIDsJSON:   scopesStr,
		IsBuiltIn:            cand.item.IsBuiltIn,
		Version:              cand.item.Version,
		CreatedAtUnixMs:      cand.item.CreatedAtUnixMs,
		UpdatedAtUnixMs:      cand.item.UpdatedAtUnixMs,
		DeletedAtUnixMs:      nil,
		CanonicalHash:        cand.hash,
		ServerModifiedUnixMs: serverModMs,
	}, nil
}

func marshalJSONNoEscapeHTML(v any) (string, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "", err
	}
	return strings.TrimSuffix(buf.String(), "\n"), nil
}

func isDeadlockOrLockConflictError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "deadlock") ||
		strings.Contains(msg, "lock wait timeout") ||
		strings.Contains(msg, "database is locked")
}
