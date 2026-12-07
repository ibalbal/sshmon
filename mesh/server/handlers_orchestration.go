package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"

	"sshmon/mesh/aiops"
	"sshmon/mesh/dispatch"
	"sshmon/mesh/proto"
)

// GateCreateRequest is the wire payload for POST /api/v1/gates.
type GateCreateRequest struct {
	ID              string   `json:"id,omitempty"`
	RunID           string   `json:"runId"`
	NodeID          string   `json:"nodeId,omitempty"`
	Question        string   `json:"question"`
	ContextRedacted string   `json:"contextRedacted,omitempty"`
	Options         []string `json:"options,omitempty"`
	TimeoutSec      int64    `json:"timeoutSec,omitempty"`
	Nonce           string   `json:"nonce,omitempty"`
}

// GateDecideRequest is the Ed25519-signed decision request for POST /api/v1/gates/{id}/decide.
type GateDecideRequest struct {
	Allow           bool   `json:"allow"`
	SelectedOption  string `json:"selectedOption,omitempty"`
	Option          string `json:"option,omitempty"`
	Nonce           string `json:"nonce,omitempty"`
	Reason          string `json:"reason,omitempty"`
	ActorDeviceID   string `json:"actorDeviceId"`
	Signature       string `json:"signature"`
	DecidedAtUnixMs int64  `json:"decidedAtUnixMs"`
}

type webhookSecretPutRequest struct {
	Secret string `json:"secret"`
}

func (s *Server) handleCreateGate(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req GateCreateRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	gateID := strings.TrimSpace(req.ID)
	if gateID == "" {
		gateID = "gate-" + uuid.NewString()[:12]
	}
	if len(gateID) > 64 || hasControlChars(gateID) {
		writeError(w, http.StatusBadRequest, "id must be 1 to 64 printable characters")
		return
	}
	runID := strings.TrimSpace(req.RunID)
	if runID == "" || len(runID) > 64 || hasControlChars(runID) {
		writeError(w, http.StatusBadRequest, "runId must be 1 to 64 printable characters")
		return
	}
	nodeID := strings.TrimSpace(req.NodeID)
	if len(nodeID) > 64 || hasControlChars(nodeID) {
		writeError(w, http.StatusBadRequest, "nodeId must not exceed 64 printable characters")
		return
	}
	if !utf8.ValidString(req.Question) || strings.TrimSpace(req.Question) == "" {
		writeError(w, http.StatusBadRequest, "question is required")
		return
	}
	if len(req.Options) > dispatch.MaxGateOptions {
		writeError(w, http.StatusBadRequest, "too many gate options")
		return
	}
	opts := make([]string, 0, len(req.Options))
	for _, o := range req.Options {
		if !utf8.ValidString(o) {
			writeError(w, http.StatusBadRequest, "options must be valid UTF-8")
			return
		}
		if cleaned := proto.RedactPreview(o, 128); cleaned != "" {
			opts = append(opts, cleaned)
		}
	}
	optsBytes, err := json.Marshal(opts)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to encode options")
		return
	}
	timeoutSec := req.TimeoutSec
	if timeoutSec < 0 || timeoutSec > dispatch.MaxGateTimeoutSec {
		writeError(w, http.StatusBadRequest, "timeoutSec out of allowed bounds")
		return
	}
	if timeoutSec == 0 {
		timeoutSec = dispatch.DefaultGateTimeoutSec
	}

	nonce := strings.TrimSpace(req.Nonce)
	if nonce == "" {
		gen, gerr := generateApprovalNonce()
		if gerr != nil {
			writeError(w, http.StatusInternalServerError, "failed to generate nonce")
			return
		}
		nonce = gen
	} else if len(nonce) > 128 || hasControlChars(nonce) {
		writeError(w, http.StatusBadRequest, "invalid nonce")
		return
	}

	question := proto.RedactPreview(req.Question, 400)
	ctxRedacted := proto.RedactPreview(req.ContextRedacted, 1024)
	now := s.nowUTC()
	nowMs := now.UnixMilli()
	expiresAtMs := nowMs + timeoutSec*1000

	var created DecisionGateModel
	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		if err := s.verifyOptionalNodeOwnership(tx, user.ID, nodeID); err != nil {
			return err
		}
		var existing DecisionGateModel
		if err := tx.First(&existing, "id = ?", gateID).Error; err == nil {
			if existing.UserID != user.ID {
				return &httpStatusError{code: http.StatusForbidden, message: "gate belongs to another account"}
			}
			return &httpStatusError{code: http.StatusConflict, message: "decision gate id already exists"}
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		row := DecisionGateModel{
			ID:              gateID,
			UserID:          user.ID,
			RunID:           runID,
			NodeID:          nodeID,
			Question:        question,
			ContextRedacted: ctxRedacted,
			OptionsJSON:     string(optsBytes),
			Nonce:           nonce,
			Status:          string(dispatch.GatePending),
			TimeoutSec:      timeoutSec,
			CreatedAtMs:     nowMs,
			ExpiresAtMs:     expiresAtMs,
			CreatedAt:       now,
			UpdatedAt:       now,
		}
		if err := tx.Create(&row).Error; err != nil {
			if isUniqueConstraintError(err) {
				return &httpStatusError{code: http.StatusConflict, message: "decision gate id already exists"}
			}
			return err
		}
		created = row

		apnsMsg, berr := BuildDecisionGateAPNsMessage(DecisionGateAPNsInput{
			GateID:      row.ID,
			RunID:       row.RunID,
			NodeID:      row.NodeID,
			Question:    row.Question,
			Nonce:       row.Nonce,
			ExpiresAtMs: row.ExpiresAtMs,
		})
		if berr != nil {
			return berr
		}
		payloadBytes, merr := json.Marshal(apnsMsg)
		if merr != nil {
			return merr
		}
		outboxRow := NotificationOutboxModel{
			ID:            uuid.NewString(),
			UserID:        user.ID,
			ApprovalID:    row.ID,
			Category:      APNsCategoryDecisionGate,
			CollapseID:    apnsMsg.CollapseID,
			PayloadJSON:   string(payloadBytes),
			Status:        OutboxStatusPending,
			NextAttemptAt: now,
			CreatedAt:     now,
		}
		return tx.Create(&outboxRow).Error
	})
	if txErr != nil {
		var se *httpStatusError
		if errors.As(txErr, &se) {
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to create decision gate")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{"gate": created.ToRecord()})
}

func (s *Server) handleGetPendingGates(w http.ResponseWriter, r *http.Request, user *UserModel) {
	now := s.nowUTC()
	nowMs := now.UnixMilli()

	// Fail-closed: expire overdue pending gates before listing.
	_ = s.db.Model(&DecisionGateModel{}).
		Where("user_id = ? AND status = ? AND expires_at_ms <= ?", user.ID, string(dispatch.GatePending), nowMs).
		Updates(map[string]any{
			"status":     string(dispatch.GateExpired),
			"updated_at": now,
		}).Error

	q := s.readerDB().Where("user_id = ? AND status = ? AND expires_at_ms > ?", user.ID, string(dispatch.GatePending), nowMs)
	if runID := strings.TrimSpace(r.URL.Query().Get("runId")); runID != "" {
		q = q.Where("run_id = ?", runID)
	}
	var rows []DecisionGateModel
	if err := q.Order("created_at_ms DESC").Limit(maxPendingGatesLimit).Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to query pending gates")
		return
	}
	out := make([]dispatch.DecisionGateRecord, 0, len(rows))
	for i := range rows {
		out = append(out, rows[i].ToRecord())
	}
	writeJSON(w, http.StatusOK, map[string]any{"gates": out})
}

func (s *Server) handleDecideGate(w http.ResponseWriter, r *http.Request, user *UserModel) {
	gateID := strings.TrimSpace(r.PathValue("id"))
	if gateID == "" || len(gateID) > 64 || hasControlChars(gateID) {
		writeError(w, http.StatusBadRequest, "invalid gate id")
		return
	}

	var req GateDecideRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	actorDeviceID := strings.TrimSpace(req.ActorDeviceID)
	if actorDeviceID == "" || len(actorDeviceID) > 64 || hasControlChars(actorDeviceID) {
		writeError(w, http.StatusBadRequest, "actorDeviceId is required")
		return
	}
	selectedOpt := req.SelectedOption
	if selectedOpt == "" {
		selectedOpt = req.Option
	}
	// Validate selectedOption BEFORE Ed25519 verification and persist verbatim so the stored
	// option and queued GateCommandPayload always match the signed bytes exactly.
	if len(selectedOpt) > 256 || utf8.RuneCountInString(selectedOpt) > 128 || dispatch.HasForbiddenControlRunes(selectedOpt) {
		writeError(w, http.StatusBadRequest, "invalid selectedOption (max 128 runes, no control chars)")
		return
	}
	reqNonce := strings.TrimSpace(req.Nonce)
	if len(reqNonce) > 128 || hasControlChars(reqNonce) {
		writeError(w, http.StatusBadRequest, "invalid nonce")
		return
	}

	var gate DecisionGateModel
	if err := s.db.First(&gate, "id = ?", gateID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "decision gate not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}
	if gate.UserID != user.ID {
		writeError(w, http.StatusForbidden, "decision gate belongs to another account")
		return
	}

	// Verify actorDeviceId is an approved, non-revoked same-account device with a valid Ed25519 key.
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

	if reqNonce != "" && reqNonce != gate.Nonce {
		writeError(w, http.StatusUnauthorized, "decision gate nonce mismatch")
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()

	// Verify Ed25519 signature over canonical "airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>".
	canonicalSig, verr := VerifyGateDecisionSignature(
		actorPub,
		gate.ID,
		req.Allow,
		selectedOpt,
		gate.Nonce,
		req.DecidedAtUnixMs,
		req.Signature,
		now,
	)
	if verr != nil {
		writeError(w, http.StatusUnauthorized, verr.Error())
		return
	}

	if nowMs < gate.ExpiresAtMs && req.DecidedAtUnixMs >= gate.ExpiresAtMs {
		writeError(w, http.StatusBadRequest, "decidedAtUnixMs cannot be at or after gate expiration")
		return
	}

	nextStatus := string(dispatch.GateRejected)
	if req.Allow {
		nextStatus = string(dispatch.GateApproved)
	}
	reasonRedacted := proto.RedactPreview(req.Reason, proto.DefaultMaxSummaryRunes)

	var (
		updated       DecisionGateModel
		commandQueued bool
		casErr        *httpStatusError
	)

	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		// Re-verify actor device inside the CAS transaction to close revocation/key-rotation TOCTOU.
		var liveActor NodeModel
		actorQ := tx.Select("id, owner_user_id, pending_approval, public_key")
		if tx.Dialector.Name() != "sqlite" {
			actorQ = actorQ.Clauses(clause.Locking{Strength: "UPDATE"})
		}
		if aerr := actorQ.First(&liveActor, "id = ?", actorNode.ID).Error; aerr != nil {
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

		res := tx.Model(&DecisionGateModel{}).
			Where("id = ? AND user_id = ? AND status = ? AND expires_at_ms > ?",
				gate.ID, user.ID, string(dispatch.GatePending), nowMs).
			Updates(map[string]any{
				"status":             nextStatus,
				"selected_option":    selectedOpt,
				"reason":             reasonRedacted,
				"actor_device_id":    actorNode.ID,
				"decision_signature": canonicalSig,
				"decided_at_ms":      req.DecidedAtUnixMs,
				"updated_at":         now,
			})
		if res.Error != nil {
			return res.Error
		}
		if res.RowsAffected == 0 {
			var latest DecisionGateModel
			if qerr := tx.First(&latest, "id = ? AND user_id = ?", gate.ID, user.ID).Error; qerr != nil {
				return qerr
			}
			if latest.Status == string(dispatch.GateExpired) ||
				(latest.Status == string(dispatch.GatePending) && latest.ExpiresAtMs <= nowMs) {
				if latest.Status == string(dispatch.GatePending) {
					if uerr := tx.Model(&DecisionGateModel{}).
						Where("id = ? AND user_id = ? AND status = ? AND expires_at_ms <= ?",
							gate.ID, user.ID, string(dispatch.GatePending), nowMs).
						Updates(map[string]any{
							"status":     string(dispatch.GateExpired),
							"updated_at": now,
						}).Error; uerr != nil {
						return uerr
					}
					_ = tx.Model(&NotificationOutboxModel{}).
						Where("user_id = ? AND approval_id = ? AND category = ? AND status IN ?",
							user.ID, gate.ID, APNsCategoryDecisionGate, []string{OutboxStatusPending, OutboxStatusFailed}).
						Updates(map[string]any{
							"status":     OutboxStatusDead,
							"last_error": "gate expired",
						}).Error
				}
				casErr = &httpStatusError{
					code:    http.StatusGone,
					message: "decision gate has expired",
					status:  string(dispatch.GateExpired),
				}
				return nil
			}
			casErr = &httpStatusError{
				code:    http.StatusConflict,
				message: "decision gate already decided",
				status:  latest.Status,
			}
			return nil
		}

		if err := tx.First(&updated, "id = ? AND user_id = ?", gate.ID, user.ID).Error; err != nil {
			return err
		}

		if updated.NodeID != "" {
			if targetErr := s.verifyOptionalNodeOwnership(tx, user.ID, updated.NodeID); targetErr != nil {
				if req.Allow {
					return targetErr
				}
			} else {
				cmdID := uuid.NewString()
				payload := GateCommandPayload{
					CommandID:         cmdID,
					GateID:            updated.ID,
					RunID:             updated.RunID,
					NodeID:            updated.NodeID,
					Allow:             req.Allow,
					SelectedOption:    updated.SelectedOption,
					Nonce:             updated.Nonce,
					Status:            updated.Status,
					ActorDeviceID:     updated.ActorDeviceID,
					DecisionSignature: updated.DecisionSignature,
					Reason:            updated.Reason,
					DecidedAtUnixMs:   updated.DecidedAtMs,
				}
				pb, merr := json.Marshal(payload)
				if merr != nil {
					return merr
				}
				rec := NodeInboxCommandModel{
					ID:           cmdID,
					UserID:       user.ID,
					TargetNodeID: updated.NodeID,
					Kind:         InboxCmdKindGateDecision,
					PayloadJSON:  string(pb),
					Status:       InboxCmdStatusQueued,
					ExpiresAtMs:  nowMs + DefaultNodeInboxCommandTTL.Milliseconds(),
					CreatedAt:    now,
				}
				if err := tx.Create(&rec).Error; err != nil {
					return err
				}
				commandQueued = true
			}
		}

		// Supersede any unsent DECISION_GATE push retries.
		return tx.Model(&NotificationOutboxModel{}).
			Where("user_id = ? AND approval_id = ? AND category = ? AND status IN ?",
				user.ID, updated.ID, APNsCategoryDecisionGate, []string{OutboxStatusPending, OutboxStatusFailed}).
			Updates(map[string]any{
				"status":     OutboxStatusDead,
				"last_error": "superseded by decision",
			}).Error
	})
	if txErr != nil {
		var se *httpStatusError
		if errors.As(txErr, &se) {
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to resolve decision gate")
		return
	}
	if casErr != nil {
		writeJSON(w, casErr.code, map[string]any{
			"error":  casErr.message,
			"status": casErr.status,
		})
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"gate":          updated.ToRecord(),
		"commandQueued": commandQueued,
	})
}

func isValidWebhookProvider(provider string) bool {
	return provider == "github" || provider == "sentry"
}

func (s *Server) handlePutWebhookSecret(w http.ResponseWriter, r *http.Request, user *UserModel) {
	provider := strings.ToLower(strings.TrimSpace(r.PathValue("provider")))
	if !isValidWebhookProvider(provider) {
		writeError(w, http.StatusBadRequest, "unsupported webhook provider (expected github or sentry)")
		return
	}
	var req webhookSecretPutRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	secret := strings.TrimSpace(req.Secret)
	if len(secret) < 12 || len(secret) > maxWebhookSecretBytes || hasControlChars(secret) {
		writeError(w, http.StatusBadRequest, "secret must be 12 to 256 printable characters")
		return
	}
	now := s.nowUTC()
	err := s.db.Transaction(func(tx *gorm.DB) error {
		var existing WebhookSecretModel
		qerr := tx.First(&existing, "user_id = ? AND provider = ?", user.ID, provider).Error
		if qerr == nil {
			existing.Secret = secret
			existing.UpdatedAt = now
			return tx.Save(&existing).Error
		}
		if !errors.Is(qerr, gorm.ErrRecordNotFound) {
			return qerr
		}
		rec := WebhookSecretModel{
			ID:        uuid.NewString(),
			UserID:    user.ID,
			Provider:  provider,
			Secret:    secret,
			CreatedAt: now,
			UpdatedAt: now,
		}
		if cerr := tx.Create(&rec).Error; cerr != nil {
			if isUniqueConstraintError(cerr) {
				return tx.Model(&WebhookSecretModel{}).
					Where("user_id = ? AND provider = ?", user.ID, provider).
					Updates(map[string]any{"secret": secret, "updated_at": now}).Error
			}
			return cerr
		}
		return nil
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to store webhook secret")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"provider":   provider,
		"configured": true,
	})
}

func (s *Server) resolveWebhookSecret(provider, userID string) string {
	if userID != "" {
		var rec WebhookSecretModel
		if err := s.readerDB().First(&rec, "user_id = ? AND provider = ?", userID, provider).Error; err == nil {
			return strings.TrimSpace(rec.Secret)
		}
		return ""
	}
	switch provider {
	case "github":
		return strings.TrimSpace(s.cfg.GitHubWebhookSecret)
	case "sentry":
		return strings.TrimSpace(s.cfg.SentryWebhookSecret)
	default:
		return ""
	}
}

func (s *Server) handleInboundWebhook(w http.ResponseWriter, r *http.Request) {
	provider := strings.ToLower(strings.TrimSpace(r.PathValue("provider")))
	if !isValidWebhookProvider(provider) {
		writeError(w, http.StatusBadRequest, "unsupported webhook provider (expected github or sentry)")
		return
	}
	defer r.Body.Close()
	body, err := io.ReadAll(io.LimitReader(r.Body, maxWebhookBodyBytes+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "failed to read webhook payload")
		return
	}
	if len(body) > maxWebhookBodyBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "webhook payload exceeds 1 MiB limit")
		return
	}

	userID := strings.TrimSpace(r.URL.Query().Get("userId"))
	if len(userID) > 64 || hasControlChars(userID) {
		writeError(w, http.StatusBadRequest, "invalid userId")
		return
	}
	secret := s.resolveWebhookSecret(provider, userID)
	if secret == "" {
		// Return uniform 401 message so unauthenticated callers cannot enumerate configured userIds.
		writeError(w, http.StatusUnauthorized, "invalid webhook signature")
		return
	}

	var deliveryID string
	var sigHeader string
	var tsUnix int64
	switch provider {
	case "github":
		sigHeader = r.Header.Get("X-Hub-Signature-256")
		if verr := aiops.VerifyGitHubWebhookHMAC(secret, body, sigHeader); verr != nil {
			writeError(w, http.StatusUnauthorized, "invalid webhook signature")
			return
		}
		deliveryID = strings.TrimSpace(r.Header.Get("X-GitHub-Delivery"))
		if rawTS := strings.TrimSpace(r.Header.Get("X-Webhook-Timestamp")); rawTS != "" {
			parsed, perr := strconv.ParseInt(rawTS, 10, 64)
			if perr != nil || parsed <= 0 {
				writeError(w, http.StatusUnauthorized, "invalid webhook timestamp")
				return
			}
			tsUnix = parsed
		}
	case "sentry":
		sigHeader = r.Header.Get("Sentry-Hook-Signature")
		if verr := aiops.VerifySentryWebhookHMAC(secret, body, sigHeader); verr != nil {
			writeError(w, http.StatusUnauthorized, "invalid webhook signature")
			return
		}
		deliveryID = strings.TrimSpace(r.Header.Get("Request-ID"))
		if deliveryID == "" {
			deliveryID = strings.TrimSpace(r.Header.Get("X-Sentry-Delivery"))
		}
		if rawTS := strings.TrimSpace(r.Header.Get("Sentry-Hook-Timestamp")); rawTS != "" {
			parsed, perr := strconv.ParseInt(rawTS, 10, 64)
			if perr != nil || parsed <= 0 {
				writeError(w, http.StatusUnauthorized, "invalid Sentry webhook timestamp")
				return
			}
			tsUnix = parsed
		}
	}

	if deliveryID == "" {
		deliveryID = strings.TrimSpace(r.Header.Get("X-Webhook-Delivery"))
	}
	if deliveryID == "" {
		// Deterministic digest prevents replaying identical headerless webhook requests.
		h := sha256.New()
		_, _ = h.Write(body)
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(strings.TrimSpace(sigHeader)))
		deliveryID = "sha256:" + hex.EncodeToString(h.Sum(nil))
	}
	if len(deliveryID) > 128 || hasControlChars(deliveryID) {
		writeError(w, http.StatusBadRequest, "invalid webhook delivery id")
		return
	}

	nodeID, hasExplicitNode, metricKind, incidentID, summary := extractRedactedWebhookMeta(provider, body)
	if hasExplicitNode && (len(nodeID) > 64 || hasControlChars(nodeID)) {
		writeError(w, http.StatusBadRequest, "invalid nodeId in webhook payload")
		return
	}

	// Enforce node ownership and signed AllowReadOnlyTriageAgent policy when user webhook targets a specific nodeId.
	if userID != "" && hasExplicitNode {
		var targetNode NodeModel
		nerr := s.db.Select("id, owner_user_id, allow_read_only_triage_agent").First(&targetNode, "id = ?", nodeID).Error
		if nerr == nil {
			if targetNode.OwnerUserID != userID {
				writeError(w, http.StatusForbidden, "node belongs to another account")
				return
			}
			if !targetNode.AllowReadOnlyTriageAgent {
				writeError(w, http.StatusForbidden, "read-only triage agent is disabled by node policy")
				return
			}
		} else if !errors.Is(nerr, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusInternalServerError, "failed to verify target node policy")
			return
		}
	}

	// Verify tenant-scoped DB-level delivery replay guard before consuming replay cache or cooldown state.
	var dupCheck WebhookEventModel
	if err := s.readerDB().Select("id").First(&dupCheck, "user_id = ? AND provider = ? AND delivery_id = ?", userID, provider, deliveryID).Error; err == nil {
		writeError(w, http.StatusConflict, "replayed webhook delivery")
		return
	}

	now := s.nowUTC()
	replayScope := "srv:" + provider
	if userID != "" {
		replayScope = "u:" + userID + ":" + provider
	}
	if s.webhookReplay != nil {
		if rerr := s.webhookReplay.CheckAndRemember(replayScope, deliveryID, tsUnix, now); rerr != nil {
			if errors.Is(rerr, aiops.ErrWebhookTimestampSkew) {
				writeError(w, http.StatusUnauthorized, rerr.Error())
				return
			}
			writeError(w, http.StatusConflict, "replayed webhook delivery")
			return
		}
	}

	deduplicated := false
	incKey := aiops.IncidentKey(nodeID, metricKind, incidentID)
	if trig := s.webhookTriggerForUser(userID); trig != nil {
		acq, aerr := trig.TryAcquire(nodeID, metricKind, incidentID, false, aiops.DefaultTriageCooldown, aiops.MaxDailyBudgetCap)
		if aerr != nil {
			if errors.Is(aerr, aiops.ErrDailyBudgetExceeded) || errors.Is(aerr, aiops.ErrConcurrentTriageActive) {
				writeError(w, http.StatusTooManyRequests, aerr.Error())
				return
			}
			writeError(w, http.StatusInternalServerError, "failed to evaluate webhook trigger")
			return
		}
		incKey = acq.IncidentKey
		if acq.Deduplicated {
			deduplicated = true
		} else {
			defer acq.Release()
		}
	}

	ev := WebhookEventModel{
		ID:              "wh-" + uuid.NewString()[:12],
		UserID:          userID,
		Provider:        provider,
		DeliveryID:      deliveryID,
		NodeID:          nodeID,
		MetricKind:      metricKind,
		IncidentID:      incidentID,
		IncidentKey:     incKey,
		Deduplicated:    deduplicated,
		SummaryRedacted: summary,
		CreatedAt:       now,
	}
	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Create(&ev).Error; err != nil {
			if isUniqueConstraintError(err) {
				return &httpStatusError{code: http.StatusConflict, message: "replayed webhook delivery"}
			}
			return err
		}
		if !deduplicated && userID != "" {
			msg, berr := BuildAIOpsTriageAPNsMessage(AIOpsTriageAPNsInput{
				TriageID:   ev.ID,
				NodeID:     nodeID,
				MetricKind: metricKind,
				Summary:    summary,
			})
			if berr != nil {
				return berr
			}
			pb, merr := json.Marshal(msg)
			if merr != nil {
				return merr
			}
			return tx.Create(&NotificationOutboxModel{
				ID:            uuid.NewString(),
				UserID:        userID,
				ApprovalID:    ev.ID,
				Category:      APNsCategoryAIOpsTriage,
				CollapseID:    msg.CollapseID,
				PayloadJSON:   string(pb),
				Status:        OutboxStatusPending,
				NextAttemptAt: now,
				CreatedAt:     now,
			}).Error
		}
		return nil
	})
	if txErr != nil {
		var se *httpStatusError
		if errors.As(txErr, &se) {
			writeError(w, se.code, se.message)
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to persist webhook event")
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"eventId":      ev.ID,
		"provider":     provider,
		"deliveryId":   deliveryID,
		"deduplicated": deduplicated,
		"incidentKey":  incKey,
	})
}

func extractRedactedWebhookMeta(provider string, body []byte) (nodeID string, hasExplicitNode bool, metricKind, incidentID, summary string) {
	nodeID = provider
	metricKind = "webhook_" + provider
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err == nil && payload != nil {
		if s, ok := payload["nodeId"].(string); ok && strings.TrimSpace(s) != "" {
			nodeID = strings.TrimSpace(s)
			hasExplicitNode = true
		}
		if s, ok := payload["metricKind"].(string); ok && strings.TrimSpace(s) != "" {
			metricKind = strings.ToLower(proto.RedactPreview(s, 48))
		}
		if s, ok := payload["incidentId"].(string); ok && strings.TrimSpace(s) != "" {
			incidentID = proto.RedactPreview(s, 96)
		}
		if incidentID == "" {
			if repo, ok := payload["repository"].(map[string]any); ok {
				if fn, ok := repo["full_name"].(string); ok && fn != "" {
					incidentID = proto.RedactPreview(fn, 96)
				}
			}
		}
		if incidentID == "" {
			if data, ok := payload["data"].(map[string]any); ok {
				if issue, ok := data["issue"].(map[string]any); ok {
					if idStr, ok := issue["id"].(string); ok && idStr != "" {
						incidentID = proto.RedactPreview(idStr, 96)
					}
				}
			}
		}
		action, _ := payload["action"].(string)
		title, _ := payload["title"].(string)
		if title == "" {
			if s, ok := payload["summary"].(string); ok {
				title = s
			}
		}
		rawSummary := strings.TrimSpace(provider + " webhook " + action + " " + title)
		summary = proto.RedactPreview(rawSummary, apnsMaxPreviewRunes)
	}
	if summary == "" {
		summary = provider + " webhook event received"
	}
	return nodeID, hasExplicitNode, metricKind, incidentID, summary
}
