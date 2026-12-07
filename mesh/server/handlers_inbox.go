package server

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

const (
	defaultInboxEventsLimit = 50
	maxInboxEventsLimit     = 200
	maxInboxApprovalsLimit  = 200
	maxWorkspacesListLimit  = 200
	maxNodeInboxCommands    = 200
)

var errIngestUniqueConflict = errors.New("ingest unique constraint conflict")

type httpStatusError struct {
	code    int
	message string
	status  string
}

func (e *httpStatusError) Error() string { return e.message }

func isUniqueConstraintError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, gorm.ErrDuplicatedKey) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "unique constraint") ||
		strings.Contains(msg, "duplicate entry") ||
		strings.Contains(msg, "constraint failed: unique")
}

// WorkspaceSyncRequest is the request payload for POST /api/v1/workspaces/sync.
type WorkspaceSyncRequest struct {
	ID             string `json:"id"`
	NodeID         string `json:"nodeId"`
	ProjectName    string `json:"projectName"`
	TitleRedacted  string `json:"titleRedacted"`
	Title          string `json:"title,omitempty"`
	Branch         string `json:"branch"`
	LifecycleState string `json:"lifecycleState"`
}

// ApprovalIngestPayload extends proto.ApprovalEnvelope with optional anti-replay nonce
// and high-risk lock-screen body mode without modifying mesh/proto.
type ApprovalIngestPayload struct {
	proto.ApprovalEnvelope
	Nonce                 string `json:"nonce,omitempty"`
	GenericLockScreenBody bool   `json:"genericLockScreenBody,omitempty"`
}

// EventIngestRequest is the canonical wire request for POST /api/v1/events/ingest.
type EventIngestRequest struct {
	EventID          string                 `json:"eventId"`
	SessionID        string                 `json:"sessionId"`
	WorkspaceID      string                 `json:"workspaceId,omitempty"`
	NodeID           string                 `json:"nodeId,omitempty"`
	Seq              int64                  `json:"seq"`
	Kind             proto.AgentEventKind   `json:"kind"`
	AgentKind        proto.AgentKind        `json:"agentKind"`
	Source           proto.IntegrationTier  `json:"source"`
	TurnState        proto.TurnState        `json:"turnState"`
	SummaryRedacted  string                 `json:"summaryRedacted,omitempty"`
	OccurredAtUnixMs int64                  `json:"occurredAtUnixMs"`
	Approval         *ApprovalIngestPayload `json:"approval,omitempty"`
}

// ApprovalDecideRequest is the signed decision request for POST /api/v1/approvals/{id}/decide.
type ApprovalDecideRequest struct {
	Allow           bool                 `json:"allow"`
	Scope           proto.ApprovalScope  `json:"scope,omitempty"`
	Nonce           string               `json:"nonce,omitempty"`
	Reason          string               `json:"reason,omitempty"`
	Source          proto.DecisionSource `json:"source,omitempty"`
	ActorDeviceID   string               `json:"actorDeviceId"`
	Signature       string               `json:"signature"`
	DecidedAtUnixMs int64                `json:"decidedAtUnixMs"`
}

func (s *Server) verifyOptionalNodeOwnership(tx *gorm.DB, userID, nodeID string) error {
	if nodeID == "" {
		return nil
	}
	var node NodeModel
	err := tx.Select("id, owner_user_id").First(&node, "id = ?", nodeID).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	if node.OwnerUserID != userID {
		return &httpStatusError{code: http.StatusForbidden, message: "node belongs to another account"}
	}
	return nil
}

func (s *Server) verifyOptionalWorkspaceOwnership(tx *gorm.DB, userID, workspaceID string) error {
	if workspaceID == "" {
		return nil
	}
	var ws WorkspaceModel
	err := tx.Select("id, user_id").First(&ws, "id = ?", workspaceID).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	if ws.UserID != userID {
		return &httpStatusError{code: http.StatusForbidden, message: "workspace belongs to another account"}
	}
	return nil
}

func (s *Server) handleSyncWorkspace(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req WorkspaceSyncRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	wsID := strings.TrimSpace(req.ID)
	if wsID == "" || len(wsID) > 64 || hasControlChars(wsID) {
		writeError(w, http.StatusBadRequest, "id must be 1 to 64 printable characters")
		return
	}
	nodeID := strings.TrimSpace(req.NodeID)
	if nodeID == "" || len(nodeID) > 64 || hasControlChars(nodeID) {
		writeError(w, http.StatusBadRequest, "nodeId must be 1 to 64 printable characters")
		return
	}
	lifecycle := strings.ToLower(strings.TrimSpace(req.LifecycleState))
	if lifecycle == "" {
		lifecycle = WorkspaceLifecycleActive
	}
	if !isValidWorkspaceLifecycleState(lifecycle) {
		writeError(w, http.StatusBadRequest, "invalid lifecycleState")
		return
	}

	rawTitle := req.TitleRedacted
	if rawTitle == "" {
		rawTitle = req.Title
	}
	projectName := proto.RedactPreview(req.ProjectName, 128)
	titleRedacted := proto.RedactPreview(rawTitle, proto.DefaultMaxSummaryRunes)
	branch := proto.RedactPreview(req.Branch, 128)
	now := s.nowUTC()

	var saved WorkspaceModel
	err := s.db.Transaction(func(tx *gorm.DB) error {
		if err := s.verifyOptionalNodeOwnership(tx, user.ID, nodeID); err != nil {
			return err
		}
		var existing WorkspaceModel
		qerr := tx.First(&existing, "id = ?", wsID).Error
		if qerr == nil {
			if existing.UserID != user.ID {
				return &httpStatusError{code: http.StatusForbidden, message: "workspace belongs to another account"}
			}
			existing.NodeID = nodeID
			existing.ProjectName = projectName
			existing.TitleRedacted = titleRedacted
			existing.Branch = branch
			existing.LifecycleState = lifecycle
			existing.UpdatedAt = now
			if err := tx.Save(&existing).Error; err != nil {
				return err
			}
			saved = existing
			return nil
		}
		if !errors.Is(qerr, gorm.ErrRecordNotFound) {
			return qerr
		}
		rec := WorkspaceModel{
			ID:             wsID,
			UserID:         user.ID,
			NodeID:         nodeID,
			ProjectName:    projectName,
			TitleRedacted:  titleRedacted,
			Branch:         branch,
			LifecycleState: lifecycle,
			UpdatedAt:      now,
		}
		if err := tx.Create(&rec).Error; err != nil {
			return err
		}
		saved = rec
		return nil
	})
	if err != nil {
		var se *httpStatusError
		if errors.As(err, &se) {
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to sync workspace")
		return
	}

	writeJSON(w, http.StatusOK, saved.ToInfo())
}

func (s *Server) handleListWorkspaces(w http.ResponseWriter, r *http.Request, user *UserModel) {
	q := s.readerDB().Where("user_id = ?", user.ID)
	if nodeID := strings.TrimSpace(r.URL.Query().Get("nodeId")); nodeID != "" {
		q = q.Where("node_id = ?", nodeID)
	}
	var rows []WorkspaceModel
	if err := q.Order("updated_at DESC").Limit(maxWorkspacesListLimit).Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to query workspaces")
		return
	}
	out := make([]WorkspaceInfo, 0, len(rows))
	for i := range rows {
		out = append(out, rows[i].ToInfo())
	}
	writeJSON(w, http.StatusOK, map[string]any{"workspaces": out})
}

func (s *Server) handleIngestEvent(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req EventIngestRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	eventID := strings.TrimSpace(req.EventID)
	sessionID := strings.TrimSpace(req.SessionID)
	workspaceID := strings.TrimSpace(req.WorkspaceID)
	nodeID := strings.TrimSpace(req.NodeID)
	if len(eventID) > 128 || hasControlChars(eventID) {
		writeError(w, http.StatusBadRequest, "eventId must not exceed 128 characters or contain control characters")
		return
	}
	if len(sessionID) > 64 || len(workspaceID) > 64 || len(nodeID) > 64 ||
		hasControlChars(sessionID) || hasControlChars(workspaceID) || hasControlChars(nodeID) {
		writeError(w, http.StatusBadRequest, "sessionId, workspaceId, and nodeId must not exceed 64 characters or contain control characters")
		return
	}

	canonical := proto.AgentEvent{
		EventID:          eventID,
		SessionID:        sessionID,
		WorkspaceID:      workspaceID,
		NodeID:           nodeID,
		Seq:              req.Seq,
		Kind:             req.Kind,
		AgentKind:        req.AgentKind,
		Source:           req.Source,
		TurnState:        req.TurnState,
		SummaryRedacted:  req.SummaryRedacted,
		OccurredAtUnixMs: req.OccurredAtUnixMs,
	}
	if req.Approval != nil {
		envCopy := req.Approval.ApprovalEnvelope
		envCopy.ApprovalID = strings.TrimSpace(envCopy.ApprovalID)
		envCopy.SessionID = strings.TrimSpace(envCopy.SessionID)
		envCopy.WorkspaceID = strings.TrimSpace(envCopy.WorkspaceID)
		envCopy.NodeID = strings.TrimSpace(envCopy.NodeID)
		if len(envCopy.ApprovalID) > 64 || len(envCopy.WorkspaceID) > 64 || len(envCopy.NodeID) > 64 ||
			hasControlChars(envCopy.ApprovalID) || hasControlChars(envCopy.WorkspaceID) || hasControlChars(envCopy.NodeID) ||
			hasControlChars(envCopy.SessionID) {
			writeError(w, http.StatusBadRequest, "approval identifiers must not exceed 64 characters or contain control characters")
			return
		}
		trimmedNonce := strings.TrimSpace(req.Approval.Nonce)
		if len(trimmedNonce) > 128 || hasControlChars(trimmedNonce) {
			writeError(w, http.StatusBadRequest, "approval nonce must not exceed 128 characters or contain control characters")
			return
		}
		canonical.Approval = &envCopy
	}

	if err := canonical.Validate(); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	// Defense-in-depth server-side re-redaction before persistence or push construction.
	summaryRedacted := proto.RedactPreview(canonical.SummaryRedacted, proto.DefaultMaxSummaryRunes)
	now := s.nowUTC()

	var (
		storedEvent    SessionEventModel
		storedApproval *ApprovalModel
		outboxCategory string
		outboxEnqueued bool
		deduplicated   bool
	)

	err := s.db.Transaction(func(tx *gorm.DB) error {
		if err := s.verifyOptionalNodeOwnership(tx, user.ID, nodeID); err != nil {
			return err
		}
		if err := s.verifyOptionalWorkspaceOwnership(tx, user.ID, workspaceID); err != nil {
			return err
		}
		if canonical.Approval != nil {
			if err := s.verifyOptionalNodeOwnership(tx, user.ID, canonical.Approval.NodeID); err != nil {
				return err
			}
			if err := s.verifyOptionalWorkspaceOwnership(tx, user.ID, canonical.Approval.WorkspaceID); err != nil {
				return err
			}
		}

		// 1. Idempotent lookup by globally unique event_id.
		var byEventID SessionEventModel
		if err := tx.First(&byEventID, "event_id = ?", eventID).Error; err == nil {
			if byEventID.UserID != user.ID {
				return &httpStatusError{code: http.StatusForbidden, message: "eventId belongs to another account"}
			}
			storedEvent = byEventID
			deduplicated = true
			if canonical.Approval != nil {
				var exApr ApprovalModel
				if tx.First(&exApr, "id = ? AND user_id = ?", canonical.Approval.ApprovalID, user.ID).Error == nil {
					storedApproval = &exApr
				}
			}
			return nil
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		// 2. Idempotent lookup by (user_id, session_id, seq).
		var bySeq SessionEventModel
		if err := tx.First(&bySeq, "user_id = ? AND session_id = ? AND seq = ?", user.ID, sessionID, canonical.Seq).Error; err == nil {
			storedEvent = bySeq
			deduplicated = true
			if canonical.Approval != nil {
				var exApr ApprovalModel
				if tx.First(&exApr, "id = ? AND user_id = ?", canonical.Approval.ApprovalID, user.ID).Error == nil {
					storedApproval = &exApr
				}
			}
			return nil
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		evRow := SessionEventModel{
			ID:              uuid.NewString(),
			UserID:          user.ID,
			WorkspaceID:     workspaceID,
			SessionID:       sessionID,
			Seq:             canonical.Seq,
			EventID:         eventID,
			Kind:            string(canonical.Kind),
			AgentKind:       string(canonical.AgentKind),
			Source:          string(canonical.Source),
			TurnState:       string(canonical.TurnState),
			SummaryRedacted: summaryRedacted,
			OccurredAtMs:    canonical.OccurredAtUnixMs,
			CreatedAt:       now,
		}
		if err := tx.Create(&evRow).Error; err != nil {
			if isUniqueConstraintError(err) {
				return errIngestUniqueConflict
			}
			return err
		}
		storedEvent = evRow

		// 3. For approval.requested, atomically insert approvals row + notification_outbox row.
		if canonical.Kind == proto.EventApprovalRequested && canonical.Approval != nil {
			apr := canonical.Approval
			aprNodeID := apr.NodeID
			if aprNodeID == "" {
				aprNodeID = nodeID
			}
			aprWSID := apr.WorkspaceID
			if aprWSID == "" {
				aprWSID = workspaceID
			}

			var existingApr ApprovalModel
			qerr := tx.First(&existingApr, "id = ?", apr.ApprovalID).Error
			if qerr == nil {
				if existingApr.UserID != user.ID {
					return &httpStatusError{code: http.StatusForbidden, message: "approvalId belongs to another account"}
				}
				storedApproval = &existingApr
				return nil
			}
			if !errors.Is(qerr, gorm.ErrRecordNotFound) {
				return qerr
			}

			nonce := strings.TrimSpace(req.Approval.Nonce)
			if nonce == "" {
				gen, gerr := generateApprovalNonce()
				if gerr != nil {
					return gerr
				}
				nonce = gen
			}

			toolName := proto.RedactPreview(apr.ToolName, 64)
			previewRedacted := proto.RedactPreview(apr.CommandPreviewRedacted, proto.DefaultMaxPreviewRunes)
			expiresAtMs := apr.ExpiresAtUnixMs
			if expiresAtMs <= 0 {
				expiresAtMs = now.UnixMilli() + proto.DefaultApprovalTTLMs
			}

			aprRow := ApprovalModel{
				ID:                     apr.ApprovalID,
				UserID:                 user.ID,
				WorkspaceID:            aprWSID,
				SessionID:              sessionID,
				NodeID:                 aprNodeID,
				AgentKind:              string(apr.AgentKind),
				ToolName:               toolName,
				CommandPreviewRedacted: previewRedacted,
				RiskLevel:              string(apr.RiskLevel),
				PolicyTier:             string(apr.PolicyTier),
				Nonce:                  nonce,
				Status:                 string(proto.ApprovalPending),
				ExpiresAtMs:            expiresAtMs,
				CreatedAt:              now,
				UpdatedAt:              now,
			}
			if err := tx.Create(&aprRow).Error; err != nil {
				if isUniqueConstraintError(err) {
					return errIngestUniqueConflict
				}
				return err
			}
			storedApproval = &aprRow

			apnsMsg, category, berr := BuildApprovalAPNsMessage(ApprovalAPNsInput{
				ApprovalID:            aprRow.ID,
				WorkspaceID:           aprRow.WorkspaceID,
				NodeID:                aprRow.NodeID,
				SessionID:             aprRow.SessionID,
				Nonce:                 aprRow.Nonce,
				AgentKind:             apr.AgentKind,
				ToolName:              toolName,
				CommandPreview:        previewRedacted,
				RiskLevel:             apr.RiskLevel,
				PolicyTier:            apr.PolicyTier,
				ExpiresAtMs:           aprRow.ExpiresAtMs,
				GenericLockScreenBody: req.Approval.GenericLockScreenBody,
			})
			if berr != nil {
				return &httpStatusError{code: http.StatusBadRequest, message: berr.Error()}
			}
			msgBytes, merr := json.Marshal(apnsMsg)
			if merr != nil {
				return merr
			}

			outboxRow := NotificationOutboxModel{
				ID:            uuid.NewString(),
				UserID:        user.ID,
				ApprovalID:    aprRow.ID,
				Category:      category,
				CollapseID:    apnsMsg.CollapseID,
				PayloadJSON:   string(msgBytes),
				Status:        OutboxStatusPending,
				Attempts:      0,
				NextAttemptAt: now,
				CreatedAt:     now,
			}
			if err := tx.Create(&outboxRow).Error; err != nil {
				return err
			}
			outboxCategory = category
			outboxEnqueued = true
		}

		return nil
	})
	if errors.Is(err, errIngestUniqueConflict) {
		// Re-read outside the rolled-back transaction so MySQL REPEATABLE READ sees committed rows.
		var raceEv SessionEventModel
		if qerr := s.db.First(&raceEv, "event_id = ?", eventID).Error; qerr == nil {
			if raceEv.UserID != user.ID {
				writeError(w, http.StatusForbidden, "eventId belongs to another account")
				return
			}
			storedEvent = raceEv
			deduplicated = true
			if canonical.Approval != nil {
				var exApr ApprovalModel
				if s.db.First(&exApr, "id = ? AND user_id = ?", canonical.Approval.ApprovalID, user.ID).Error == nil {
					storedApproval = &exApr
				}
			}
			err = nil
		} else if qerr := s.db.First(&raceEv, "user_id = ? AND session_id = ? AND seq = ?", user.ID, sessionID, canonical.Seq).Error; qerr == nil {
			storedEvent = raceEv
			deduplicated = true
			if canonical.Approval != nil {
				var exApr ApprovalModel
				if s.db.First(&exApr, "id = ? AND user_id = ?", canonical.Approval.ApprovalID, user.ID).Error == nil {
					storedApproval = &exApr
				}
			}
			err = nil
		} else if canonical.Approval != nil {
			var exApr ApprovalModel
			if s.db.First(&exApr, "id = ?", canonical.Approval.ApprovalID).Error == nil {
				if exApr.UserID != user.ID {
					writeError(w, http.StatusForbidden, "approvalId belongs to another account")
					return
				}
				writeError(w, http.StatusConflict, "approvalId already exists")
				return
			}
		}
	}
	if err != nil {
		var se *httpStatusError
		if errors.As(err, &se) {
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to ingest event")
		return
	}

	if outboxEnqueued && s.outbox != nil {
		s.outbox.Notify()
	}

	resp := map[string]any{
		"ok":           true,
		"deduplicated": deduplicated,
		"event":        storedEvent.ToInfo(),
	}
	if storedApproval != nil {
		resp["approval"] = storedApproval.ToInfo()
	}
	if outboxCategory != "" {
		resp["outboxCategory"] = outboxCategory
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleGetInboxPending(w http.ResponseWriter, r *http.Request, user *UserModel) {
	now := s.nowUTC()
	nowMs := now.UnixMilli()

	// Expire any past-deadline pending approvals on the single-writer pool before reading.
	expRes := s.db.Model(&ApprovalModel{}).
		Where("user_id = ? AND status = ? AND expires_at_ms <= ?", user.ID, string(proto.ApprovalPending), nowMs).
		Updates(map[string]any{
			"status":          string(proto.ApprovalExpired),
			"decision_source": string(proto.DecisionTimeoutDeny),
			"updated_at":      now,
		})
	if expRes.Error != nil {
		writeError(w, http.StatusInternalServerError, "failed to expire stale approvals")
		return
	}

	limit := defaultInboxEventsLimit
	if q := strings.TrimSpace(r.URL.Query().Get("limit")); q != "" {
		if v, err := strconv.Atoi(q); err == nil && v > 0 {
			limit = v
		}
	}
	if limit > maxInboxEventsLimit {
		limit = maxInboxEventsLimit
	}

	rdb := s.readerDB()

	var approvalRows []ApprovalModel
	if err := rdb.Where("user_id = ? AND status = ? AND expires_at_ms > ?", user.ID, string(proto.ApprovalPending), nowMs).
		Order("created_at DESC").
		Limit(maxInboxApprovalsLimit).
		Find(&approvalRows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to query pending approvals")
		return
	}

	evQuery := rdb.Where("user_id = ?", user.ID)
	if sessionID := strings.TrimSpace(r.URL.Query().Get("sessionId")); sessionID != "" {
		evQuery = evQuery.Where("session_id = ?", sessionID)
	}
	if sinceSeqStr := strings.TrimSpace(r.URL.Query().Get("sinceSeq")); sinceSeqStr != "" {
		if sinceSeq, err := strconv.ParseInt(sinceSeqStr, 10, 64); err == nil && sinceSeq >= 0 {
			evQuery = evQuery.Where("seq > ?", sinceSeq)
		}
	}
	if sinceMsStr := strings.TrimSpace(r.URL.Query().Get("sinceMs")); sinceMsStr != "" {
		if sinceMs, err := strconv.ParseInt(sinceMsStr, 10, 64); err == nil && sinceMs > 0 {
			evQuery = evQuery.Where("occurred_at_ms > ?", sinceMs)
		}
	}

	var eventRows []SessionEventModel
	if err := evQuery.Order("occurred_at_ms DESC, seq DESC").Limit(limit).Find(&eventRows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to query session events")
		return
	}

	approvals := make([]ApprovalInfo, 0, len(approvalRows))
	for i := range approvalRows {
		approvals = append(approvals, approvalRows[i].ToInfo())
	}
	events := make([]SessionEventInfo, 0, len(eventRows))
	for i := range eventRows {
		events = append(events, eventRows[i].ToInfo())
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"approvals":    approvals,
		"events":       events,
		"expiredCount": expRes.RowsAffected,
		"serverTimeMs": nowMs,
	})
}

func (s *Server) handleDecideApproval(w http.ResponseWriter, r *http.Request, user *UserModel) {
	approvalID := strings.TrimSpace(r.PathValue("id"))
	if approvalID == "" || len(approvalID) > 64 || hasControlChars(approvalID) {
		writeError(w, http.StatusBadRequest, "invalid approval id")
		return
	}

	var req ApprovalDecideRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	reqScope := req.Scope
	if reqScope == "" {
		reqScope = proto.ApprovalScopeOnce
	}
	if !reqScope.Valid() {
		writeError(w, http.StatusBadRequest, "invalid scope (expected once or workspace)")
		return
	}

	source := req.Source
	if source == "" {
		source = proto.DecisionUserMobile
	}
	if !source.Valid() || source == proto.DecisionAutoPolicy {
		writeError(w, http.StatusBadRequest, "invalid decision source")
		return
	}
	if source == proto.DecisionTimeoutDeny && req.Allow {
		writeError(w, http.StatusBadRequest, "timeout_deny decision cannot allow")
		return
	}

	actorDeviceID := strings.TrimSpace(req.ActorDeviceID)
	if actorDeviceID == "" || len(actorDeviceID) > 64 || hasControlChars(actorDeviceID) {
		writeError(w, http.StatusBadRequest, "actorDeviceId is required and must not contain control characters")
		return
	}
	reqNonce := strings.TrimSpace(req.Nonce)
	if hasControlChars(reqNonce) {
		writeError(w, http.StatusBadRequest, "nonce must not contain control characters")
		return
	}

	var approval ApprovalModel
	if err := s.db.First(&approval, "id = ?", approvalID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "approval not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}
	if approval.UserID != user.ID {
		writeError(w, http.StatusForbidden, "approval belongs to another account")
		return
	}

	// Validate actorDeviceId is an approved, non-revoked node of the same account with a valid Ed25519 key.
	var actorNode NodeModel
	if err := s.db.First(&actorNode, "id = ?", actorDeviceID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusForbidden, "actor device is not registered or has been revoked")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}
	if actorNode.OwnerUserID != user.ID {
		writeError(w, http.StatusForbidden, "actor device belongs to another account")
		return
	}
	if actorNode.PendingApproval {
		writeError(w, http.StatusForbidden, "actor device is pending approval")
		return
	}
	actorPub, actorCanonicalPub, kerr := DecodeNodeEd25519PublicKey(actorNode.PublicKey)
	if kerr != nil {
		writeError(w, http.StatusForbidden, "actor device has no valid Ed25519 public key")
		return
	}

	if reqNonce != "" && reqNonce != approval.Nonce {
		writeError(w, http.StatusUnauthorized, "approval nonce mismatch")
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()

	// Verify Ed25519 signature over the exact requested scope before downgrading or mutating state.
	canonicalSig, verr := VerifyApprovalDecisionSignature(
		actorPub,
		approval.ID,
		req.Allow,
		reqScope,
		approval.Nonce,
		req.DecidedAtUnixMs,
		req.Signature,
		now,
	)
	if verr != nil {
		writeError(w, http.StatusUnauthorized, verr.Error())
		return
	}

	// Reject fast client timestamps at or past approval expiration while the approval is still live,
	// preventing agent adapters from fail-closed rejecting an otherwise committed decision.
	if nowMs < approval.ExpiresAtMs && req.DecidedAtUnixMs >= approval.ExpiresAtMs {
		writeError(w, http.StatusBadRequest, "decidedAtUnixMs cannot be at or after approval expiration")
		return
	}

	// Enforce scope downgrade: workspace grants are never permitted on tier_c_escalate or high/critical risk.
	effectiveScope := reqScope
	scopeDowngraded := false
	if effectiveScope == proto.ApprovalScopeWorkspace &&
		(approval.PolicyTier == string(proto.PolicyTierCEscalate) ||
			approval.RiskLevel == string(proto.RiskHigh) ||
			approval.RiskLevel == string(proto.RiskCritical)) {
		effectiveScope = proto.ApprovalScopeOnce
		scopeDowngraded = true
	}

	nextStatus := string(proto.ApprovalDenied)
	if req.Allow {
		nextStatus = string(proto.ApprovalApproved)
	}
	reasonRedacted := proto.RedactPreview(req.Reason, proto.DefaultMaxSummaryRunes)

	var (
		updatedApproval ApprovalModel
		cmdModel        *NodeInboxCommandModel
		cmdPayload      ApprovalCommandPayload
		casErr          *httpStatusError
	)

	err := s.db.Transaction(func(tx *gorm.DB) error {
		// Re-verify actor device inside the CAS transaction to close revocation/key-rotation TOCTOU.
		var liveActor NodeModel
		if aerr := tx.Select("id, owner_user_id, pending_approval, public_key").First(&liveActor, "id = ?", actorNode.ID).Error; aerr != nil {
			if errors.Is(aerr, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusForbidden, message: "actor device is not registered or has been revoked"}
			}
			return aerr
		}
		if liveActor.OwnerUserID != user.ID || liveActor.PendingApproval {
			return &httpStatusError{code: http.StatusForbidden, message: "actor device is not authorized"}
		}
		_, liveCanonicalPub, pkErr := DecodeNodeEd25519PublicKey(liveActor.PublicKey)
		if pkErr != nil || liveCanonicalPub != actorCanonicalPub {
			return &httpStatusError{code: http.StatusForbidden, message: "actor device key changed or is invalid"}
		}

		res := tx.Model(&ApprovalModel{}).
			Where("id = ? AND user_id = ? AND status = ? AND expires_at_ms > ?",
				approval.ID, user.ID, string(proto.ApprovalPending), nowMs).
			Updates(map[string]any{
				"status":             nextStatus,
				"decision_source":    string(source),
				"requested_scope":    string(reqScope),
				"effective_scope":    string(effectiveScope),
				"actor_device_id":    actorNode.ID,
				"decision_signature": canonicalSig,
				"reason_redacted":    reasonRedacted,
				"decided_at_ms":      req.DecidedAtUnixMs,
				"updated_at":         now,
			})
		if res.Error != nil {
			return res.Error
		}
		if res.RowsAffected == 0 {
			var latest ApprovalModel
			if qerr := tx.First(&latest, "id = ? AND user_id = ?", approval.ID, user.ID).Error; qerr != nil {
				return qerr
			}
			if latest.Status == string(proto.ApprovalExpired) ||
				(latest.Status == string(proto.ApprovalPending) && latest.ExpiresAtMs <= nowMs) {
				if latest.Status == string(proto.ApprovalPending) {
					if uerr := tx.Model(&ApprovalModel{}).
						Where("id = ? AND user_id = ? AND status = ?", approval.ID, user.ID, string(proto.ApprovalPending)).
						Updates(map[string]any{
							"status":          string(proto.ApprovalExpired),
							"decision_source": string(proto.DecisionTimeoutDeny),
							"updated_at":      now,
						}).Error; uerr != nil {
						return uerr
					}
				}
				// Record casErr and return nil so the expired status UPDATE commits instead of rolling back.
				casErr = &httpStatusError{
					code:    http.StatusGone,
					message: "approval has expired",
					status:  string(proto.ApprovalExpired),
				}
				return nil
			}
			casErr = &httpStatusError{
				code:    http.StatusConflict,
				message: "approval already decided",
				status:  latest.Status,
			}
			return nil
		}

		if err := tx.First(&updatedApproval, "id = ? AND user_id = ?", approval.ID, user.ID).Error; err != nil {
			return err
		}

		if updatedApproval.NodeID != "" {
			// Re-verify target node ownership inside the tx so an unregistered nodeId later claimed by
			// another user can never receive a cross-account queued command or WS approval_decision frame.
			targetErr := s.verifyOptionalNodeOwnership(tx, user.ID, updatedApproval.NodeID)
			if targetErr != nil {
				if req.Allow {
					return targetErr
				}
				// Allow owner to safely deny/clear an orphaned approval without queuing or sending to another account's node.
			} else {
				cmdID := uuid.NewString()
				cmdPayload = ApprovalCommandPayload{
					CommandID:         cmdID,
					ApprovalID:        updatedApproval.ID,
					WorkspaceID:       updatedApproval.WorkspaceID,
					SessionID:         updatedApproval.SessionID,
					NodeID:            updatedApproval.NodeID,
					Allow:             req.Allow,
					Scope:             effectiveScope,
					RequestedScope:    reqScope,
					ScopeDowngraded:   scopeDowngraded,
					Nonce:             updatedApproval.Nonce,
					Status:            updatedApproval.Status,
					DecisionSource:    updatedApproval.DecisionSource,
					ActorDeviceID:     updatedApproval.ActorDeviceID,
					DecisionSignature: updatedApproval.DecisionSignature,
					ReasonRedacted:    updatedApproval.ReasonRedacted,
					DecidedAtUnixMs:   updatedApproval.DecidedAtMs,
				}
				payloadBytes, merr := json.Marshal(cmdPayload)
				if merr != nil {
					return merr
				}
				rec := NodeInboxCommandModel{
					ID:           cmdID,
					UserID:       user.ID,
					TargetNodeID: updatedApproval.NodeID,
					Kind:         InboxCmdKindApprovalDecision,
					PayloadJSON:  string(payloadBytes),
					Status:       InboxCmdStatusQueued,
					ExpiresAtMs:  nowMs + DefaultNodeInboxCommandTTL.Milliseconds(),
					CreatedAt:    now,
				}
				if err := tx.Create(&rec).Error; err != nil {
					return err
				}
				cmdModel = &rec
			}
		}

		// Supersede any unsent approval alert retries so an old alert cannot resurrect after dismissal.
		if err := tx.Model(&NotificationOutboxModel{}).
			Where("user_id = ? AND approval_id = ? AND category IN ? AND status IN ?",
				user.ID, updatedApproval.ID,
				[]string{APNsCategoryApproval, APNsCategoryApprovalHighRisk},
				[]string{OutboxStatusPending, OutboxStatusFailed}).
			Updates(map[string]any{
				"status":     OutboxStatusDead,
				"last_error": "superseded by decision",
			}).Error; err != nil {
			return err
		}

		dismissMsg, derr := BuildApprovalDismissAPNsMessage(
			updatedApproval.ID,
			updatedApproval.SessionID,
			updatedApproval.WorkspaceID,
			updatedApproval.Status,
		)
		if derr != nil {
			return derr
		}
		dismissBytes, merr := json.Marshal(dismissMsg)
		if merr != nil {
			return merr
		}
		outboxRow := NotificationOutboxModel{
			ID:            uuid.NewString(),
			UserID:        user.ID,
			ApprovalID:    updatedApproval.ID,
			Category:      APNsCategoryApprovalDismiss,
			CollapseID:    dismissMsg.CollapseID,
			PayloadJSON:   string(dismissBytes),
			Status:        OutboxStatusPending,
			Attempts:      0,
			NextAttemptAt: now,
			CreatedAt:     now,
		}
		return tx.Create(&outboxRow).Error
	})
	if err == nil && casErr != nil {
		err = casErr
	}
	if err != nil {
		var se *httpStatusError
		if errors.As(err, &se) {
			if se.status != "" {
				writeJSON(w, se.code, map[string]string{
					"error":  se.message,
					"status": se.status,
				})
				return
			}
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to record approval decision")
		return
	}

	deliveredVia := "none"
	commandID := ""
	if cmdModel != nil {
		commandID = cmdModel.ID
		deliveredVia = "inbox"
		if s.signal != nil && s.signal.SendApprovalDecision(user.ID, cmdModel.TargetNodeID, cmdModel.ID, cmdPayload, now) {
			delAt := now
			_ = s.db.Model(&NodeInboxCommandModel{}).
				Where("id = ? AND status = ?", cmdModel.ID, InboxCmdStatusQueued).
				Updates(map[string]any{
					"status":       InboxCmdStatusDelivered,
					"delivered_at": &delAt,
				}).Error
			deliveredVia = "ws"
		}
	}

	if s.outbox != nil {
		s.outbox.Notify()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"approval":        updatedApproval.ToInfo(),
		"scope":           effectiveScope,
		"requestedScope":  reqScope,
		"scopeDowngraded": scopeDowngraded,
		"commandId":       commandID,
		"deliveredVia":    deliveredVia,
	})
}

func (s *Server) authorizeOwnedApprovedNode(user *UserModel, nodeID string) (int, string) {
	if nodeID == "" || len(nodeID) > 64 || hasControlChars(nodeID) {
		return http.StatusBadRequest, "invalid node id"
	}
	var node NodeModel
	if err := s.db.Select("id, owner_user_id, pending_approval").First(&node, "id = ?", nodeID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return http.StatusNotFound, "node not found"
		}
		return http.StatusInternalServerError, "database error"
	}
	if node.OwnerUserID != user.ID {
		return http.StatusForbidden, "node belongs to another account"
	}
	if node.PendingApproval {
		return http.StatusForbidden, "node is pending approval"
	}
	return 0, ""
}

func (s *Server) handleGetNodeInbox(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	if code, msg := s.authorizeOwnedApprovedNode(user, nodeID); code != 0 {
		writeError(w, code, msg)
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()

	// Expire past-TTL queued/delivered commands before delivering fresh ones.
	_ = s.db.Model(&NodeInboxCommandModel{}).
		Where("user_id = ? AND target_node_id = ? AND status IN ? AND expires_at_ms <= ?",
			user.ID, nodeID, []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}, nowMs).
		Update("status", InboxCmdStatusExpired).Error

	statuses := []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}
	if r.URL.Query().Get("onlyQueued") == "1" {
		statuses = []string{InboxCmdStatusQueued}
	}

	var rows []NodeInboxCommandModel
	if err := s.readerDB().
		Where("user_id = ? AND target_node_id = ? AND status IN ? AND expires_at_ms > ?",
			user.ID, nodeID, statuses, nowMs).
		Order("created_at ASC").
		Limit(maxNodeInboxCommands).
		Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load node inbox commands")
		return
	}

	queuedIDs := make([]string, 0, len(rows))
	for i := range rows {
		if rows[i].Status == InboxCmdStatusQueued {
			queuedIDs = append(queuedIDs, rows[i].ID)
			delAt := now
			rows[i].Status = InboxCmdStatusDelivered
			rows[i].DeliveredAt = &delAt
		}
	}
	if len(queuedIDs) > 0 {
		delAt := now
		_ = s.db.Model(&NodeInboxCommandModel{}).
			Where("id IN ? AND user_id = ? AND target_node_id = ? AND status = ?",
				queuedIDs, user.ID, nodeID, InboxCmdStatusQueued).
			Updates(map[string]any{
				"status":       InboxCmdStatusDelivered,
				"delivered_at": &delAt,
			}).Error
	}

	commands := make([]NodeInboxCommandInfo, 0, len(rows))
	for i := range rows {
		commands = append(commands, rows[i].ToInfo())
	}
	writeJSON(w, http.StatusOK, map[string]any{"commands": commands})
}

func (s *Server) handleAckNodeInboxCommand(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	cmdID := strings.TrimSpace(r.PathValue("cmdId"))
	if code, msg := s.authorizeOwnedApprovedNode(user, nodeID); code != 0 {
		writeError(w, code, msg)
		return
	}
	if cmdID == "" || len(cmdID) > 64 || hasControlChars(cmdID) {
		writeError(w, http.StatusBadRequest, "invalid command id")
		return
	}

	nowMs := s.nowUTC().UnixMilli()
	res := s.db.Model(&NodeInboxCommandModel{}).
		Where("id = ? AND user_id = ? AND target_node_id = ? AND status IN ? AND expires_at_ms > ?",
			cmdID, user.ID, nodeID, []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}, nowMs).
		Update("status", InboxCmdStatusAcked)
	if res.Error != nil {
		writeError(w, http.StatusInternalServerError, "failed to ack command")
		return
	}
	if res.RowsAffected == 0 {
		var cmd NodeInboxCommandModel
		if err := s.db.First(&cmd, "id = ? AND target_node_id = ? AND user_id = ?", cmdID, nodeID, user.ID).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				writeError(w, http.StatusNotFound, "command not found")
				return
			}
			writeError(w, http.StatusInternalServerError, "database error")
			return
		}
		if cmd.Status == InboxCmdStatusAcked {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":     true,
				"id":     cmd.ID,
				"status": InboxCmdStatusAcked,
			})
			return
		}
		if cmd.Status != InboxCmdStatusExpired {
			_ = s.db.Model(&NodeInboxCommandModel{}).
				Where("id = ? AND user_id = ? AND target_node_id = ? AND status IN ?",
					cmd.ID, user.ID, nodeID, []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}).
				Update("status", InboxCmdStatusExpired).Error
		}
		writeError(w, http.StatusGone, "command has expired")
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"id":     cmdID,
		"status": InboxCmdStatusAcked,
	})
}

// flushNodeInboxToWS pushes queued non-expired commands to a freshly connected approved node over /ws/signal.
func (s *Server) flushNodeInboxToWS(userID, nodeID string, sc *signalConn, now time.Time) {
	if s == nil || s.db == nil || sc == nil || userID == "" || nodeID == "" {
		return
	}
	nowMs := now.UTC().UnixMilli()
	_ = s.db.Model(&NodeInboxCommandModel{}).
		Where("user_id = ? AND target_node_id = ? AND status IN ? AND expires_at_ms <= ?",
			userID, nodeID, []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}, nowMs).
		Update("status", InboxCmdStatusExpired).Error

	var unacked []NodeInboxCommandModel
	if err := s.readerDB().
		Where("user_id = ? AND target_node_id = ? AND status IN ? AND expires_at_ms > ?",
			userID, nodeID, []string{InboxCmdStatusQueued, InboxCmdStatusDelivered}, nowMs).
		Order("created_at ASC").
		Limit(64).
		Find(&unacked).Error; err != nil || len(unacked) == 0 {
		return
	}

	newlyDeliveredIDs := make([]string, 0, len(unacked))
	for i := range unacked {
		cmd := &unacked[i]
		if cmd.Kind != InboxCmdKindApprovalDecision {
			continue
		}
		var payload ApprovalCommandPayload
		if err := json.Unmarshal([]byte(cmd.PayloadJSON), &payload); err != nil {
			continue
		}
		env := signalApprovalDecisionEnvelope{
			Type:      "approval_decision",
			ToNodeID:  nodeID,
			CommandID: cmd.ID,
			Decision:  payload,
			Timestamp: now.UTC().Unix(),
		}
		if sc.SendRaw(env) && cmd.Status == InboxCmdStatusQueued {
			newlyDeliveredIDs = append(newlyDeliveredIDs, cmd.ID)
		}
	}
	if len(newlyDeliveredIDs) > 0 {
		delAt := now.UTC()
		_ = s.db.Model(&NodeInboxCommandModel{}).
			Where("id IN ? AND user_id = ? AND target_node_id = ? AND status = ?",
				newlyDeliveredIDs, userID, nodeID, InboxCmdStatusQueued).
			Updates(map[string]any{
				"status":       InboxCmdStatusDelivered,
				"delivered_at": &delAt,
			}).Error
	}
}
