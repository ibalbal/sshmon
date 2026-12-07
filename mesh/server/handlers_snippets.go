package server

import (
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
		q = q.Where(
			"(deleted_at_unix_ms IS NULL AND updated_at_unix_ms > ?) OR (deleted_at_unix_ms IS NOT NULL AND deleted_at_unix_ms > ?)",
			sinceUnixMs, sinceUnixMs,
		)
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
			var existingRows []UserSnippetModel
			if err := tx.Where("user_id = ? AND snippet_id IN ?", user.ID, sortedIDs).Find(&existingRows).Error; err != nil {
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
					if err := tx.Save(&row).Error; err != nil {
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
		if isUniqueConstraintError(err) {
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
	tagsBytes, err := json.Marshal(cand.item.Tags)
	if err != nil {
		return UserSnippetModel{}, err
	}
	scopesBytes, err := json.Marshal(cand.item.ServerScopeIDs)
	if err != nil {
		return UserSnippetModel{}, err
	}
	return UserSnippetModel{
		ID:                   rowID,
		UserID:               userID,
		SnippetID:            cand.id,
		Title:                cand.item.Title,
		CommandTemplate:      cand.item.CommandTemplate,
		Category:             cand.item.Category,
		TagsJSON:             string(tagsBytes),
		AutoExecute:          cand.item.AutoExecute,
		ServerScopeIDsJSON:   string(scopesBytes),
		IsBuiltIn:            cand.item.IsBuiltIn,
		Version:              cand.item.Version,
		CreatedAtUnixMs:      cand.item.CreatedAtUnixMs,
		UpdatedAtUnixMs:      cand.item.UpdatedAtUnixMs,
		DeletedAtUnixMs:      nil,
		CanonicalHash:        cand.hash,
		ServerModifiedUnixMs: serverModMs,
	}, nil
}
