package server

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"

	"sshmon/mesh/aiops"
)

var teamSlugRegex = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,47}$`)

// ============================================================================
// Request Helpers & At-Rest Secret Sealing
// ============================================================================

func decodeStrictJSONBody(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) *httpStatusError {
	if r.Body == nil {
		return &httpStatusError{code: http.StatusBadRequest, message: "request body is required"}
	}
	defer r.Body.Close()
	limited := http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(limited)
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return &httpStatusError{code: http.StatusRequestEntityTooLarge, message: "request body exceeds maximum allowed size"}
		}
		return &httpStatusError{code: http.StatusBadRequest, message: "invalid json request body"}
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return &httpStatusError{code: http.StatusRequestEntityTooLarge, message: "request body exceeds maximum allowed size"}
		}
		return &httpStatusError{code: http.StatusBadRequest, message: "unexpected trailing data in json request body"}
	}
	return nil
}

func sha256HexDigest(parts ...[]byte) string {
	h := sha256.New()
	for _, p := range parts {
		_, _ = h.Write(p)
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil))
}

func isRetryableAuditTxError(err error) bool {
	if err == nil {
		return false
	}
	var se *httpStatusError
	if errors.As(err, &se) {
		return false
	}
	msg := strings.ToLower(err.Error())
	if strings.Contains(msg, "error 1213") || strings.Contains(msg, "deadlock found") {
		return true
	}
	if isUniqueConstraintError(err) && (strings.Contains(msg, "idx_team_audit_team_seq") || strings.Contains(msg, "team_audit_logs")) {
		return true
	}
	return false
}

const maxSerializedTeamTxAttempts = 3

func runSerializedTeamTx(db *gorm.DB, fn func(tx *gorm.DB) error) error {
	var err error
	for attempt := 1; attempt <= maxSerializedTeamTxAttempts; attempt++ {
		err = db.Transaction(fn)
		if err == nil || !isRetryableAuditTxError(err) || attempt == maxSerializedTeamTxAttempts {
			return err
		}
		time.Sleep(time.Duration(attempt*5) * time.Millisecond)
	}
	return err
}

func writeStatusError(w http.ResponseWriter, err error, fallbackMsg string) {
	var se *httpStatusError
	if errors.As(err, &se) {
		writeError(w, se.code, se.message)
		return
	}
	writeError(w, http.StatusInternalServerError, fallbackMsg)
}

func (s *Server) connectorCipherKey() ([]byte, error) {
	if s == nil || len(s.serverPrivKey) < 32 {
		return nil, errors.New("server signing key unavailable")
	}
	h := sha256.New()
	_, _ = h.Write([]byte("airtty-connector-secret-key-v1:"))
	_, _ = h.Write(s.serverPrivKey[:32])
	return h.Sum(nil), nil
}

func (s *Server) sealConnectorSecret(teamID, provider, plaintext string) (string, error) {
	key, err := s.connectorCipherKey()
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	aad := []byte(teamID + ":" + provider)
	sealed := gcm.Seal(nonce, nonce, []byte(plaintext), aad)
	return connectorSecretEncPref + base64.StdEncoding.EncodeToString(sealed), nil
}

func (s *Server) openConnectorSecret(teamID, provider, stored string) (string, error) {
	trimmed := strings.TrimSpace(stored)
	if trimmed == "" || !strings.HasPrefix(trimmed, connectorSecretEncPref) {
		return "", errors.New("invalid connector secret format")
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(trimmed, connectorSecretEncPref))
	if err != nil {
		return "", err
	}
	key, err := s.connectorCipherKey()
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	if len(raw) < gcm.NonceSize()+gcm.Overhead() {
		return "", errors.New("truncated connector secret")
	}
	nonce := raw[:gcm.NonceSize()]
	ciphertext := raw[gcm.NonceSize():]
	aad := []byte(teamID + ":" + provider)
	plain, err := gcm.Open(nil, nonce, ciphertext, aad)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

// ============================================================================
// Transactional Serialization & Audit Hash-Chain Append
// ============================================================================

// lockTeamRowForUpdate acquires an exclusive row lock on teams.id when running on MySQL/InnoDB
// so member changes, sole-owner guards, and audit log seq appends serialize across HA replicas.
// On SQLite, OpenDB pins writeDB to MaxOpenConns(1) so transactions already serialize cleanly.
// Exact case-sensitive ID equality prevents MySQL utf8mb4_0900_ai_ci case-folding mismatches.
func lockTeamRowForUpdate(tx *gorm.DB, teamID string) error {
	var t TeamModel
	q := tx.Select("id")
	if tx.Dialector.Name() != "sqlite" {
		q = q.Clauses(clause.Locking{Strength: "UPDATE"})
	}
	if err := q.First(&t, "id = ?", teamID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return &httpStatusError{code: http.StatusNotFound, message: "team not found"}
		}
		return err
	}
	if t.ID != teamID {
		return &httpStatusError{code: http.StatusNotFound, message: "team not found"}
	}
	return nil
}

// requireTeamMemberTx enforces strict tenant isolation: both unknown teams and teams the caller
// does not belong to return 404 so callers cannot enumerate foreign team IDs.
func requireTeamMemberTx(tx *gorm.DB, teamID, userID string) (*TeamMemberModel, error) {
	var member TeamMemberModel
	if err := tx.First(&member, "team_id = ? AND user_id = ?", teamID, userID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, &httpStatusError{code: http.StatusNotFound, message: "team not found"}
		}
		return nil, err
	}
	if member.TeamID != teamID || member.UserID != userID {
		return nil, &httpStatusError{code: http.StatusNotFound, message: "team not found"}
	}
	return &member, nil
}

func countExactTeamOwnersTx(tx *gorm.DB, teamID string) (int, error) {
	var rows []TeamMemberModel
	if err := tx.Select("team_id").Where("team_id = ? AND role = ?", teamID, TeamRoleOwner).Find(&rows).Error; err != nil {
		return 0, err
	}
	count := 0
	for _, r := range rows {
		if r.TeamID == teamID {
			count++
		}
	}
	return count, nil
}

type teamAuditInput struct {
	TeamID        string
	ActorUserID   string
	ActorUsername string
	Action        string
	TargetType    string
	TargetID      string
	Summary       string
	Now           time.Time
}

func insertTeamAuditLogEntryTx(tx *gorm.DB, in teamAuditInput, seq int64, prevHash string) (*TeamAuditLogModel, error) {
	now := in.Now.UTC()
	if now.IsZero() {
		now = time.Now().UTC()
	}
	createdAtMs := now.UnixMilli()
	summaryRedacted := redactTeamAuditSummary(in.Summary)
	actorUserID := clampUTF8Bytes(strings.TrimSpace(in.ActorUserID), 64)
	actorUsername := clampUTF8Bytes(strings.TrimSpace(in.ActorUsername), 64)
	action := clampUTF8Bytes(strings.TrimSpace(in.Action), 64)
	targetType := clampUTF8Bytes(strings.TrimSpace(in.TargetType), 64)
	targetID := clampUTF8Bytes(strings.TrimSpace(in.TargetID), 64)

	entryHash, err := ComputeTeamAuditEntryHash(
		in.TeamID,
		seq,
		actorUserID,
		action,
		targetType,
		targetID,
		summaryRedacted,
		createdAtMs,
		prevHash,
	)
	if err != nil {
		return nil, err
	}

	rec := TeamAuditLogModel{
		ID:              uuid.NewString(),
		TeamID:          in.TeamID,
		Seq:             seq,
		ActorUserID:     actorUserID,
		ActorUsername:   actorUsername,
		Action:          action,
		TargetType:      targetType,
		TargetID:        targetID,
		SummaryRedacted: summaryRedacted,
		PrevHash:        prevHash,
		EntryHash:       entryHash,
		CreatedAtMs:     createdAtMs,
		CreatedAt:       now,
	}
	if err := tx.Create(&rec).Error; err != nil {
		return nil, err
	}
	return &rec, nil
}

// appendGenesisTeamAuditLogTx inserts seq=1 directly for a freshly created team without
// querying team_audit_logs ... FOR UPDATE, preventing InnoDB gap/supremum-lock deadlocks
// under MySQL 8.4 REPEATABLE-READ when concurrent teams are created.
func appendGenesisTeamAuditLogTx(tx *gorm.DB, in teamAuditInput) (*TeamAuditLogModel, error) {
	return insertTeamAuditLogEntryTx(tx, in, 1, AuditGenesisPrevHash)
}

// appendTeamAuditLogTx appends a redacted, SHA-256 hash-chained audit entry inside tx.
// Callers MUST have invoked lockTeamRowForUpdate(tx, in.TeamID) as the first statement in tx
// (before any non-locking SELECT) so InnoDB serializes writers on teams.id without gap-locking
// team_audit_logs under REPEATABLE-READ.
func appendTeamAuditLogTx(tx *gorm.DB, in teamAuditInput) (*TeamAuditLogModel, error) {
	var prevRow TeamAuditLogModel
	nextSeq := int64(1)
	prevHash := AuditGenesisPrevHash

	err := tx.Select("team_id, seq, entry_hash").
		Where("team_id = ?", in.TeamID).
		Order("seq DESC").
		Limit(1).
		Take(&prevRow).Error
	if err == nil {
		if prevRow.TeamID != in.TeamID {
			return nil, &httpStatusError{code: http.StatusNotFound, message: "team not found"}
		}
		nextSeq = prevRow.Seq + 1
		prevHash = prevRow.EntryHash
	} else if !errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, err
	}

	return insertTeamAuditLogEntryTx(tx, in, nextSeq, prevHash)
}

// ============================================================================
// 1. Teams & RBAC Handlers
// ============================================================================

func (s *Server) handleListTeams(w http.ResponseWriter, r *http.Request, user *UserModel) {
	db := s.readerDB()
	var memberships []TeamMemberModel
	if err := db.Where("user_id = ?", user.ID).Find(&memberships).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load team memberships")
		return
	}
	if len(memberships) == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"teams": []TeamSummary{}})
		return
	}

	roleByTeam := make(map[string]string, len(memberships))
	teamIDs := make([]string, 0, len(memberships))
	for _, m := range memberships {
		if m.UserID != user.ID {
			continue
		}
		roleByTeam[m.TeamID] = m.Role
		teamIDs = append(teamIDs, m.TeamID)
	}
	if len(teamIDs) == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"teams": []TeamSummary{}})
		return
	}

	var teams []TeamModel
	if err := db.Where("id IN ?", teamIDs).Order("created_at_ms ASC, id ASC").Find(&teams).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load teams")
		return
	}

	type countRow struct {
		TeamID string `gorm:"column:team_id"`
		Cnt    int    `gorm:"column:cnt"`
	}
	var counts []countRow
	if err := db.Model(&TeamMemberModel{}).
		Select("team_id, COUNT(*) AS cnt").
		Where("team_id IN ?", teamIDs).
		Group("team_id").
		Scan(&counts).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to count team members")
		return
	}
	countByTeam := make(map[string]int, len(counts))
	for _, c := range counts {
		countByTeam[c.TeamID] = c.Cnt
	}

	out := make([]TeamSummary, 0, len(teams))
	for _, t := range teams {
		myRole, ok := roleByTeam[t.ID]
		if !ok {
			continue
		}
		out = append(out, TeamSummary{
			ID:              t.ID,
			Name:            t.Name,
			Slug:            t.Slug,
			MyRole:          myRole,
			MemberCount:     countByTeam[t.ID],
			CreatedAtUnixMs: t.CreatedAtMs,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"teams": out})
}

func (s *Server) handleCreateTeam(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		Name string `json:"name"`
		Slug string `json:"slug"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" || !utf8.ValidString(name) || utf8.RuneCountInString(name) > 80 || hasUnicodeControlOrLineSep(name) {
		writeError(w, http.StatusBadRequest, "name must be 1 to 80 printable UTF-8 characters")
		return
	}
	slug := strings.TrimSpace(req.Slug)
	if !teamSlugRegex.MatchString(slug) {
		writeError(w, http.StatusBadRequest, "slug must match ^[a-z0-9][a-z0-9-]{1,47}$")
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()
	team := TeamModel{
		ID:              uuid.NewString(),
		Name:            name,
		Slug:            slug,
		CreatedByUserID: user.ID,
		CreatedAtMs:     nowMs,
		CreatedAt:       now,
		UpdatedAt:       now,
	}
	ownerMember := TeamMemberModel{
		ID:            uuid.NewString(),
		TeamID:        team.ID,
		UserID:        user.ID,
		Role:          TeamRoleOwner,
		AddedByUserID: user.ID,
		CreatedAtMs:   nowMs,
		CreatedAt:     now,
		UpdatedAt:     now,
	}

	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := tx.Create(&team).Error; err != nil {
			if isUniqueConstraintError(err) {
				return &httpStatusError{code: http.StatusConflict, message: "team slug already exists"}
			}
			return err
		}
		if err := tx.Create(&ownerMember).Error; err != nil {
			return err
		}
		_, err := appendGenesisTeamAuditLogTx(tx, teamAuditInput{
			TeamID:        team.ID,
			ActorUserID:   user.ID,
			ActorUsername: user.Username,
			Action:        "team.created",
			TargetType:    "team",
			TargetID:      team.ID,
			Summary:       fmt.Sprintf("Created team %s (%s)", team.Name, team.Slug),
			Now:           now,
		})
		return err
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to create team")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"team": TeamSummary{
			ID:              team.ID,
			Name:            team.Name,
			Slug:            team.Slug,
			MyRole:          TeamRoleOwner,
			MemberCount:     1,
			CreatedAtUnixMs: team.CreatedAtMs,
		},
	})
}

func (s *Server) handleListTeamMembers(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}
	db := s.readerDB()
	if _, err := requireTeamMemberTx(db, teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	var members []TeamMemberModel
	if err := db.Where("team_id = ?", teamID).Order("created_at_ms ASC, id ASC").Find(&members).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load team members")
		return
	}
	userIDs := make([]string, 0, len(members))
	for _, m := range members {
		userIDs = append(userIDs, m.UserID)
	}
	usernames := make(map[string]string, len(userIDs))
	if len(userIDs) > 0 {
		var users []UserModel
		if err := db.Select("id, username").Where("id IN ?", userIDs).Find(&users).Error; err != nil {
			writeError(w, http.StatusInternalServerError, "failed to load member usernames")
			return
		}
		for _, u := range users {
			usernames[u.ID] = u.Username
		}
	}

	out := make([]TeamMemberInfo, 0, len(members))
	for _, m := range members {
		if m.TeamID != teamID {
			continue
		}
		out = append(out, TeamMemberInfo{
			ID:              m.ID,
			TeamID:          m.TeamID,
			UserID:          m.UserID,
			Username:        usernames[m.UserID],
			Role:            m.Role,
			AddedByUserID:   m.AddedByUserID,
			CreatedAtUnixMs: m.CreatedAtMs,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"members": out})
}

func (s *Server) handleAddTeamMember(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}
	var req struct {
		Username string `json:"username"`
		UserID   string `json:"userId"`
		Role     string `json:"role"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}
	username := strings.TrimSpace(req.Username)
	userID := strings.TrimSpace(req.UserID)
	if username == "" && userID == "" {
		writeError(w, http.StatusBadRequest, "username is required")
		return
	}
	if len(username) > 64 || hasControlChars(username) || !utf8.ValidString(username) {
		writeError(w, http.StatusBadRequest, "invalid username")
		return
	}
	if userID != "" && !isValidTeamResourceID(userID) {
		writeError(w, http.StatusBadRequest, "invalid userId")
		return
	}
	role := strings.ToLower(strings.TrimSpace(req.Role))
	if !IsValidTeamRole(role) {
		writeError(w, http.StatusBadRequest, "role must be one of owner, admin, operator, approver, viewer")
		return
	}

	// Pre-check membership outside the write transaction to avoid non-member lock contention on teams.id.
	if _, err := requireTeamMemberTx(s.readerDB(), teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()
	var created TeamMemberInfo

	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := lockTeamRowForUpdate(tx, teamID); err != nil {
			return err
		}
		caller, err := requireTeamMemberTx(tx, teamID, user.ID)
		if err != nil {
			return err
		}
		if !CanManageTeamMembers(caller.Role) {
			return &httpStatusError{code: http.StatusForbidden, message: "owner or admin team role required"}
		}
		if !CanGrantTeamRole(caller.Role, role) {
			return &httpStatusError{code: http.StatusForbidden, message: "only a team owner may grant admin or owner roles"}
		}

		// Check license seat gate BEFORE querying target user to avoid unnecessary user probing.
		var seatCount int64
		if err := tx.Model(&TeamMemberModel{}).Where("team_id = ?", teamID).Count(&seatCount).Error; err != nil {
			return err
		}
		if seatCount >= 1 && !s.AllowsTeamFeatures() {
			return &httpStatusError{
				code:    http.StatusPaymentRequired,
				message: "adding a second team seat requires an active team or enterprise license",
			}
		}

		var target UserModel
		var qerr error
		if username != "" {
			qerr = tx.Select("id, username, disabled").Where("username = ?", username).First(&target).Error
		} else {
			qerr = tx.Select("id, username, disabled").Where("id = ?", userID).First(&target).Error
		}
		if qerr != nil {
			if errors.Is(qerr, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
			}
			return qerr
		}
		if target.Disabled || (username != "" && target.Username != username) || (username == "" && target.ID != userID) {
			// Return the same 404 message as non-existent accounts to avoid exposing account state or collation matches.
			return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
		}

		var existing TeamMemberModel
		if err := tx.Select("id, team_id, user_id").Where("team_id = ? AND user_id = ?", teamID, target.ID).First(&existing).Error; err == nil {
			if existing.TeamID == teamID && existing.UserID == target.ID {
				return &httpStatusError{code: http.StatusConflict, message: "user is already a team member"}
			}
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		rec := TeamMemberModel{
			ID:            uuid.NewString(),
			TeamID:        teamID,
			UserID:        target.ID,
			Role:          role,
			AddedByUserID: user.ID,
			CreatedAtMs:   nowMs,
			CreatedAt:     now,
			UpdatedAt:     now,
		}
		if err := tx.Create(&rec).Error; err != nil {
			if isUniqueConstraintError(err) {
				return &httpStatusError{code: http.StatusConflict, message: "user is already a team member"}
			}
			return err
		}

		if _, err := appendTeamAuditLogTx(tx, teamAuditInput{
			TeamID:        teamID,
			ActorUserID:   user.ID,
			ActorUsername: user.Username,
			Action:        "member.added",
			TargetType:    "member",
			TargetID:      rec.ID,
			Summary:       fmt.Sprintf("Added member @%s with role %s", target.Username, role),
			Now:           now,
		}); err != nil {
			return err
		}

		created = TeamMemberInfo{
			ID:              rec.ID,
			TeamID:          rec.TeamID,
			UserID:          rec.UserID,
			Username:        target.Username,
			Role:            rec.Role,
			AddedByUserID:   rec.AddedByUserID,
			CreatedAtUnixMs: rec.CreatedAtMs,
		}
		return nil
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to add team member")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{"member": created})
}

func (s *Server) handlePatchTeamMember(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	memberID := strings.TrimSpace(r.PathValue("memberId"))
	if !isValidTeamResourceID(teamID) || !isValidTeamResourceID(memberID) {
		writeError(w, http.StatusBadRequest, "invalid team or member id")
		return
	}
	var req struct {
		Role string `json:"role"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}
	newRole := strings.ToLower(strings.TrimSpace(req.Role))
	if !IsValidTeamRole(newRole) {
		writeError(w, http.StatusBadRequest, "role must be one of owner, admin, operator, approver, viewer")
		return
	}

	// Pre-check membership outside the write transaction to avoid non-member lock contention on teams.id.
	if _, err := requireTeamMemberTx(s.readerDB(), teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	now := s.nowUTC()
	var updated TeamMemberInfo

	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := lockTeamRowForUpdate(tx, teamID); err != nil {
			return err
		}
		caller, err := requireTeamMemberTx(tx, teamID, user.ID)
		if err != nil {
			return err
		}
		if !CanManageTeamMembers(caller.Role) {
			return &httpStatusError{code: http.StatusForbidden, message: "owner or admin team role required"}
		}

		var target TeamMemberModel
		if err := tx.First(&target, "id = ? AND team_id = ?", memberID, teamID).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
			}
			return err
		}
		if target.ID != memberID || target.TeamID != teamID {
			return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
		}
		if !CanModifyTeamMember(caller.Role, target.Role, newRole) {
			return &httpStatusError{code: http.StatusForbidden, message: "insufficient team role to modify member"}
		}

		oldRole := target.Role
		if oldRole == TeamRoleOwner && newRole != TeamRoleOwner {
			ownerCount, cerr := countExactTeamOwnersTx(tx, teamID)
			if cerr != nil {
				return cerr
			}
			if ownerCount <= 1 {
				return &httpStatusError{code: http.StatusConflict, message: "cannot demote the sole team owner"}
			}
		}

		var targetUser UserModel
		if err := tx.Select("id, username").First(&targetUser, "id = ?", target.UserID).Error; err != nil || targetUser.ID != target.UserID {
			targetUser.Username = ""
		}

		if oldRole != newRole {
			if err := tx.Model(&TeamMemberModel{}).
				Where("id = ? AND team_id = ?", target.ID, teamID).
				Updates(map[string]any{
					"role":       newRole,
					"updated_at": now,
				}).Error; err != nil {
				return err
			}
			target.Role = newRole
			target.UpdatedAt = now

			label := targetUser.Username
			if label == "" {
				label = target.UserID
			}
			if _, err := appendTeamAuditLogTx(tx, teamAuditInput{
				TeamID:        teamID,
				ActorUserID:   user.ID,
				ActorUsername: user.Username,
				Action:        "member.role_changed",
				TargetType:    "member",
				TargetID:      target.ID,
				Summary:       fmt.Sprintf("Changed member @%s role from %s to %s", label, oldRole, newRole),
				Now:           now,
			}); err != nil {
				return err
			}
		}

		updated = TeamMemberInfo{
			ID:              target.ID,
			TeamID:          target.TeamID,
			UserID:          target.UserID,
			Username:        targetUser.Username,
			Role:            target.Role,
			AddedByUserID:   target.AddedByUserID,
			CreatedAtUnixMs: target.CreatedAtMs,
		}
		return nil
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to update team member")
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{"member": updated})
}

func (s *Server) handleDeleteTeamMember(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	memberID := strings.TrimSpace(r.PathValue("memberId"))
	if !isValidTeamResourceID(teamID) || !isValidTeamResourceID(memberID) {
		writeError(w, http.StatusBadRequest, "invalid team or member id")
		return
	}

	// Pre-check membership outside the write transaction to avoid non-member lock contention on teams.id.
	if _, err := requireTeamMemberTx(s.readerDB(), teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	now := s.nowUTC()
	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := lockTeamRowForUpdate(tx, teamID); err != nil {
			return err
		}
		caller, err := requireTeamMemberTx(tx, teamID, user.ID)
		if err != nil {
			return err
		}
		if !CanManageTeamMembers(caller.Role) {
			return &httpStatusError{code: http.StatusForbidden, message: "owner or admin team role required"}
		}

		var target TeamMemberModel
		if err := tx.First(&target, "id = ? AND team_id = ?", memberID, teamID).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
			}
			return err
		}
		if target.ID != memberID || target.TeamID != teamID {
			return &httpStatusError{code: http.StatusNotFound, message: "member not found"}
		}
		if !CanRemoveTeamMember(caller.Role, target.Role) {
			return &httpStatusError{code: http.StatusForbidden, message: "insufficient team role to remove member"}
		}

		if target.Role == TeamRoleOwner {
			ownerCount, cerr := countExactTeamOwnersTx(tx, teamID)
			if cerr != nil {
				return cerr
			}
			if ownerCount <= 1 {
				return &httpStatusError{code: http.StatusConflict, message: "cannot remove the sole team owner"}
			}
		}

		var targetUser UserModel
		if err := tx.Select("id, username").First(&targetUser, "id = ?", target.UserID).Error; err != nil || targetUser.ID != target.UserID {
			targetUser.Username = ""
		}

		if err := tx.Delete(&TeamMemberModel{}, "id = ? AND team_id = ?", target.ID, teamID).Error; err != nil {
			return err
		}

		label := targetUser.Username
		if label == "" {
			label = target.UserID
		}
		_, err = appendTeamAuditLogTx(tx, teamAuditInput{
			TeamID:        teamID,
			ActorUserID:   user.ID,
			ActorUsername: user.Username,
			Action:        "member.removed",
			TargetType:    "member",
			TargetID:      target.ID,
			Summary:       fmt.Sprintf("Removed member @%s (role %s)", label, target.Role),
			Now:           now,
		})
		return err
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to remove team member")
		return
	}

	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

// ============================================================================
// 2. SHA-256 Hash-Chained Audit Log Handlers
// ============================================================================

func parseClampedIntQuery(raw string, defaultVal, minVal, maxVal int) (int, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return defaultVal, nil
	}
	v, err := strconv.Atoi(trimmed)
	if err != nil {
		return 0, err
	}
	if v < minVal {
		return minVal, nil
	}
	if v > maxVal {
		return maxVal, nil
	}
	return v, nil
}

func (s *Server) handleListTeamAudit(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}

	q := r.URL.Query()
	action := strings.TrimSpace(q.Get("action"))
	if len(action) > 64 || hasControlChars(action) || !utf8.ValidString(action) {
		writeError(w, http.StatusBadRequest, "invalid action filter")
		return
	}
	actor := strings.TrimSpace(q.Get("actor"))
	if len(actor) > 64 || hasControlChars(actor) || !utf8.ValidString(actor) {
		writeError(w, http.StatusBadRequest, "invalid actor filter")
		return
	}
	var beforeSeq int64
	if rawBefore := strings.TrimSpace(q.Get("beforeSeq")); rawBefore != "" {
		parsed, err := strconv.ParseInt(rawBefore, 10, 64)
		if err != nil || parsed < 0 {
			writeError(w, http.StatusBadRequest, "invalid beforeSeq")
			return
		}
		beforeSeq = parsed
	}
	limit, err := parseClampedIntQuery(q.Get("limit"), defaultAuditListLimit, 1, maxAuditListLimit)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid limit")
		return
	}

	db := s.readerDB()
	if _, err := requireTeamMemberTx(db, teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	query := db.Where("team_id = ?", teamID)
	if action != "" {
		query = query.Where("action = ?", action)
	}
	if actor != "" {
		query = query.Where("(actor_user_id = ? OR actor_username = ?)", actor, actor)
	}
	if beforeSeq > 0 {
		query = query.Where("seq < ?", beforeSeq)
	}

	var rows []TeamAuditLogModel
	if err := query.Order("seq DESC").Limit(limit + 1).Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load audit entries")
		return
	}

	var nextBeforeSeq int64
	if len(rows) > limit {
		rows = rows[:limit]
		nextBeforeSeq = rows[limit-1].Seq
	}

	entries := make([]TeamAuditEntryInfo, 0, len(rows))
	for i := range rows {
		if rows[i].TeamID != teamID {
			continue
		}
		entries = append(entries, rows[i].ToInfo())
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"entries":       entries,
		"nextBeforeSeq": nextBeforeSeq,
	})
}

func (s *Server) handleVerifyTeamAudit(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}

	db := s.readerDB()
	if _, err := requireTeamMemberTx(db, teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	res, err := verifyTeamAuditChain(db, teamID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to verify audit chain")
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func verifyTeamAuditChain(db *gorm.DB, teamID string) (AuditChainVerifyResult, error) {
	result := AuditChainVerifyResult{
		TeamID: teamID,
		Valid:  true,
	}

	rows, err := db.Model(&TeamAuditLogModel{}).
		Where("team_id = ?", teamID).
		Order("seq ASC").
		Rows()
	if err != nil {
		return AuditChainVerifyResult{}, err
	}
	defer rows.Close()

	expectedSeq := int64(1)
	expectedPrev := AuditGenesisPrevHash

	for rows.Next() {
		var rec TeamAuditLogModel
		if err := db.ScanRows(rows, &rec); err != nil {
			return AuditChainVerifyResult{}, err
		}
		if rec.TeamID != teamID {
			brokenSeq := expectedSeq
			if rec.Seq > 0 && rec.Seq < expectedSeq {
				brokenSeq = rec.Seq
			}
			result.Valid = false
			result.FirstBrokenSeq = brokenSeq
			result.Error = fmt.Sprintf("teamId mismatch at seq %d", rec.Seq)
			return result, nil
		}
		if rec.Seq != expectedSeq {
			brokenSeq := expectedSeq
			if rec.Seq > 0 && rec.Seq < expectedSeq {
				brokenSeq = rec.Seq
			}
			result.Valid = false
			result.FirstBrokenSeq = brokenSeq
			result.Error = fmt.Sprintf("sequence mismatch: expected seq %d, got %d", expectedSeq, rec.Seq)
			return result, nil
		}
		if rec.PrevHash != expectedPrev {
			result.Valid = false
			result.FirstBrokenSeq = rec.Seq
			result.Error = fmt.Sprintf("prevHash mismatch at seq %d", rec.Seq)
			return result, nil
		}
		recomputed, herr := ComputeTeamAuditEntryHash(
			rec.TeamID,
			rec.Seq,
			rec.ActorUserID,
			rec.Action,
			rec.TargetType,
			rec.TargetID,
			rec.SummaryRedacted,
			rec.CreatedAtMs,
			rec.PrevHash,
		)
		if herr != nil {
			return AuditChainVerifyResult{}, herr
		}
		if rec.EntryHash != recomputed {
			result.Valid = false
			result.FirstBrokenSeq = rec.Seq
			result.Error = fmt.Sprintf("entryHash mismatch at seq %d", rec.Seq)
			return result, nil
		}
		result.CheckedCount++
		result.HeadSeq = rec.Seq
		result.HeadHash = rec.EntryHash
		expectedPrev = rec.EntryHash
		expectedSeq++
	}
	if err := rows.Err(); err != nil {
		return AuditChainVerifyResult{}, err
	}
	return result, nil
}

func (s *Server) handleExportTeamAudit(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}
	limit, err := parseClampedIntQuery(r.URL.Query().Get("limit"), maxAuditExportLimit, 1, maxAuditExportLimit)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid limit")
		return
	}

	db := s.readerDB()
	member, err := requireTeamMemberTx(db, teamID, user.ID)
	if err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}
	if !CanExportTeamAudit(member.Role) {
		writeError(w, http.StatusForbidden, "owner or admin team role required to export audit logs")
		return
	}

	var rows []TeamAuditLogModel
	if err := db.Where("team_id = ?", teamID).Order("seq ASC").Limit(limit).Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to export audit entries")
		return
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Content-Disposition", `attachment; filename="airtty-audit.ndjson"`)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	for i := range rows {
		if rows[i].TeamID != teamID {
			continue
		}
		line, merr := json.Marshal(rows[i].ToInfo())
		if merr != nil {
			continue
		}
		_, _ = w.Write(line)
		_, _ = w.Write([]byte{'\n'})
	}
}

// ============================================================================
// 3. Collaborative Share Session Mode Handlers
// ============================================================================

func isShareCodeActive(sc *ShareCodeModel, now time.Time) bool {
	if sc == nil || sc.RevokedAt != nil {
		return false
	}
	if sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt) {
		return false
	}
	return true
}

func (s *Server) hasActiveShareGrant(db *gorm.DB, shareCodeID, userID string, now time.Time) (bool, error) {
	var grants []ShareGrantModel
	err := db.Select("share_code_id, grantee_user_id").
		Where("share_code_id = ? AND grantee_user_id = ? AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at > ?)",
			shareCodeID, userID, now).
		Find(&grants).Error
	if err != nil {
		return false, err
	}
	for _, g := range grants {
		if g.ShareCodeID == shareCodeID && g.GranteeUserID == userID {
			return true, nil
		}
	}
	return false, nil
}

func (s *Server) handleGetShareCollab(w http.ResponseWriter, r *http.Request, user *UserModel) {
	shareID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(shareID) {
		writeError(w, http.StatusBadRequest, "invalid share id")
		return
	}

	now := s.nowUTC()
	db := s.readerDB()
	var sc ShareCodeModel
	if err := db.Select("id, owner_user_id, revoked_at, expires_at").First(&sc, "id = ?", shareID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "share not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "failed to load share")
		return
	}
	if sc.ID != shareID {
		writeError(w, http.StatusNotFound, "share not found")
		return
	}

	if sc.OwnerUserID != user.ID {
		if !isShareCodeActive(&sc, now) {
			writeError(w, http.StatusNotFound, "share not found")
			return
		}
		ok, gerr := s.hasActiveShareGrant(db, sc.ID, user.ID, now)
		if gerr != nil {
			writeError(w, http.StatusInternalServerError, "failed to verify share grant")
			return
		}
		if !ok {
			// Return 404 on foreign share IDs to prevent enumeration.
			writeError(w, http.StatusNotFound, "share not found")
			return
		}
	}

	resp := ShareCollabInfo{
		ShareID:            sc.ID,
		Mode:               ShareCollabModeReadonlySpectate,
		AllowApprovalTierA: false,
		AllowApprovalTierB: false,
		AllowApprovalTierC: false,
		UpdatedAtUnixMs:    0,
	}
	var collab ShareSessionCollabModel
	if err := db.First(&collab, "share_id = ?", sc.ID).Error; err == nil {
		if collab.ShareID == sc.ID {
			mode := collab.Mode
			if mode != ShareCollabModeCollabApprove {
				mode = ShareCollabModeReadonlySpectate
			}
			resp.Mode = mode
			if mode == ShareCollabModeCollabApprove {
				resp.AllowApprovalTierA = collab.AllowApprovalTierA
				resp.AllowApprovalTierB = collab.AllowApprovalTierB
			}
			resp.AllowApprovalTierC = false // Hardcoded non-overridable Tier C invariant (N8).
			resp.UpdatedAtUnixMs = collab.UpdatedAtMs
		}
	} else if !errors.Is(err, gorm.ErrRecordNotFound) {
		writeError(w, http.StatusInternalServerError, "failed to load share collaboration mode")
		return
	}

	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePutShareCollab(w http.ResponseWriter, r *http.Request, user *UserModel) {
	shareID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(shareID) {
		writeError(w, http.StatusBadRequest, "invalid share id")
		return
	}
	var req struct {
		Mode               string `json:"mode"`
		AllowApprovalTierA bool   `json:"allowApprovalTierA"`
		AllowApprovalTierB bool   `json:"allowApprovalTierB"`
		AllowApprovalTierC bool   `json:"allowApprovalTierC"`
		TeamID             string `json:"teamId,omitempty"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}

	mode := strings.TrimSpace(req.Mode)
	if mode != ShareCollabModeReadonlySpectate && mode != ShareCollabModeCollabApprove {
		writeError(w, http.StatusBadRequest, "mode must be readonly_spectate or collab_approve")
		return
	}
	if req.AllowApprovalTierC {
		writeError(w, http.StatusBadRequest, "allowApprovalTierC cannot be enabled (Tier C approvals are non-overridable per N8)")
		return
	}
	explicitTeamID := strings.TrimSpace(req.TeamID)
	if explicitTeamID != "" && !isValidTeamResourceID(explicitTeamID) {
		writeError(w, http.StatusBadRequest, "invalid teamId")
		return
	}

	allowA := req.AllowApprovalTierA
	allowB := req.AllowApprovalTierB
	if mode == ShareCollabModeReadonlySpectate {
		allowA = false
		allowB = false
	}
	const allowC = false

	// Pre-resolve candidate audit team outside the write transaction so lockTeamRowForUpdate
	// executes BEFORE any non-locking SELECT under MySQL REPEATABLE-READ.
	candidateAuditTeamID := explicitTeamID
	if candidateAuditTeamID != "" {
		if _, err := requireTeamMemberTx(s.readerDB(), candidateAuditTeamID, user.ID); err != nil {
			writeStatusError(w, err, "failed to verify team membership")
			return
		}
	} else {
		var preMemberships []TeamMemberModel
		if err := s.readerDB().Select("team_id, user_id").Where("user_id = ?", user.ID).Find(&preMemberships).Error; err == nil {
			var exactTeams []string
			for _, m := range preMemberships {
				if m.UserID == user.ID {
					exactTeams = append(exactTeams, m.TeamID)
					if len(exactTeams) > 1 {
						break
					}
				}
			}
			if len(exactTeams) == 1 {
				candidateAuditTeamID = exactTeams[0]
			}
		}
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()
	var resp ShareCollabInfo

	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		auditTeamID := candidateAuditTeamID
		if auditTeamID != "" {
			if err := lockTeamRowForUpdate(tx, auditTeamID); err != nil {
				if explicitTeamID != "" {
					return err
				}
				// Implicit sole team was concurrently removed; skip audit without aborting share update.
				var se *httpStatusError
				if errors.As(err, &se) && se.code == http.StatusNotFound {
					auditTeamID = ""
				} else {
					return err
				}
			}
		}

		var sc ShareCodeModel
		scQ := tx.Select("id, owner_user_id, revoked_at, expires_at")
		if tx.Dialector.Name() != "sqlite" {
			scQ = scQ.Clauses(clause.Locking{Strength: "UPDATE"})
		}
		if err := scQ.First(&sc, "id = ?", shareID).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusNotFound, message: "share not found"}
			}
			return err
		}
		if sc.ID != shareID {
			return &httpStatusError{code: http.StatusNotFound, message: "share not found"}
		}

		active := isShareCodeActive(&sc, now)
		if sc.OwnerUserID != user.ID {
			if !active {
				return &httpStatusError{code: http.StatusNotFound, message: "share not found"}
			}
			ok, gerr := s.hasActiveShareGrant(tx, sc.ID, user.ID, now)
			if gerr != nil {
				return gerr
			}
			if ok {
				return &httpStatusError{code: http.StatusForbidden, message: "only the share owner may modify collaboration mode"}
			}
			// Foreign share IDs return 404 to prevent enumeration.
			return &httpStatusError{code: http.StatusNotFound, message: "share not found"}
		}
		if !active {
			return &httpStatusError{code: http.StatusGone, message: "share code has been revoked or expired"}
		}

		// Authoritatively verify team membership inside tx without ever leaking across unrelated teams.
		if explicitTeamID != "" {
			if _, err := requireTeamMemberTx(tx, auditTeamID, user.ID); err != nil {
				return err
			}
		} else if auditTeamID != "" {
			var memberships []TeamMemberModel
			mq := tx.Select("team_id, user_id").Where("user_id = ?", user.ID)
			if tx.Dialector.Name() != "sqlite" {
				mq = mq.Clauses(clause.Locking{Strength: "UPDATE"})
			}
			if err := mq.Find(&memberships).Error; err != nil {
				return err
			}
			var exactTeams []string
			for _, m := range memberships {
				if m.UserID == user.ID {
					exactTeams = append(exactTeams, m.TeamID)
				}
			}
			if len(exactTeams) != 1 || exactTeams[0] != auditTeamID {
				auditTeamID = ""
			}
		}

		var existing ShareSessionCollabModel
		qerr := tx.First(&existing, "share_id = ?", sc.ID).Error
		if qerr == nil {
			if existing.ShareID != sc.ID {
				return &httpStatusError{code: http.StatusNotFound, message: "share not found"}
			}
			existing.Mode = mode
			existing.AllowApprovalTierA = allowA
			existing.AllowApprovalTierB = allowB
			existing.AllowApprovalTierC = allowC
			existing.UpdatedAtMs = nowMs
			existing.UpdatedAt = now
			if err := tx.Save(&existing).Error; err != nil {
				return err
			}
		} else if errors.Is(qerr, gorm.ErrRecordNotFound) {
			rec := ShareSessionCollabModel{
				ID:                 uuid.NewString(),
				ShareID:            sc.ID,
				Mode:               mode,
				AllowApprovalTierA: allowA,
				AllowApprovalTierB: allowB,
				AllowApprovalTierC: allowC,
				UpdatedAtMs:        nowMs,
				CreatedAt:          now,
				UpdatedAt:          now,
			}
			if cerr := tx.Create(&rec).Error; cerr != nil {
				if isUniqueConstraintError(cerr) {
					if uerr := tx.Model(&ShareSessionCollabModel{}).
						Where("share_id = ?", sc.ID).
						Updates(map[string]any{
							"mode":                  mode,
							"allow_approval_tier_a": allowA,
							"allow_approval_tier_b": allowB,
							"allow_approval_tier_c": allowC,
							"updated_at_ms":         nowMs,
							"updated_at":            now,
						}).Error; uerr != nil {
						return uerr
					}
				} else {
					return cerr
				}
			}
		} else {
			return qerr
		}

		if auditTeamID != "" {
			if _, err := appendTeamAuditLogTx(tx, teamAuditInput{
				TeamID:        auditTeamID,
				ActorUserID:   user.ID,
				ActorUsername: user.Username,
				Action:        "share.collab_updated",
				TargetType:    "share",
				TargetID:      sc.ID,
				Summary: fmt.Sprintf(
					"Updated share %s collab mode=%s tierA=%t tierB=%t tierC=false",
					sc.ID, mode, allowA, allowB,
				),
				Now: now,
			}); err != nil {
				return err
			}
		}

		resp = ShareCollabInfo{
			ShareID:            sc.ID,
			Mode:               mode,
			AllowApprovalTierA: allowA,
			AllowApprovalTierB: allowB,
			AllowApprovalTierC: allowC,
			UpdatedAtUnixMs:    nowMs,
		}
		return nil
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to update share collaboration mode")
		return
	}

	writeJSON(w, http.StatusOK, resp)
}

// ============================================================================
// 5. Slack & Linear Bi-Directional Connector Endpoints
// ============================================================================

func isValidConnectorProvider(provider string) bool {
	return provider == ConnectorProviderSlack || provider == ConnectorProviderLinear
}

func (s *Server) handleListTeamConnectors(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}
	db := s.readerDB()
	if _, err := requireTeamMemberTx(db, teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	var rows []TeamConnectorSecretModel
	if err := db.Select("provider, team_id, last_event_at_ms, last_status, signing_secret").
		Where("team_id = ?", teamID).Find(&rows).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load team connectors")
		return
	}
	byProvider := make(map[string]TeamConnectorSecretModel, len(rows))
	for _, row := range rows {
		if row.TeamID != teamID {
			continue
		}
		byProvider[row.Provider] = row
	}

	providers := []string{ConnectorProviderSlack, ConnectorProviderLinear}
	out := make([]TeamConnectorStatusInfo, 0, len(providers))
	for _, p := range providers {
		info := TeamConnectorStatusInfo{
			Provider:          p,
			Configured:        false,
			TeamID:            teamID,
			LastEventAtUnixMs: 0,
			LastStatus:        "",
		}
		if rec, ok := byProvider[p]; ok {
			info.Configured = strings.TrimSpace(rec.SigningSecret) != ""
			info.LastEventAtUnixMs = rec.LastEventAtMs
			info.LastStatus = rec.LastStatus
		}
		out = append(out, info)
	}
	writeJSON(w, http.StatusOK, map[string]any{"connectors": out})
}

func (s *Server) handlePutTeamConnectorSecret(w http.ResponseWriter, r *http.Request, user *UserModel) {
	teamID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(teamID) {
		writeError(w, http.StatusBadRequest, "invalid team id")
		return
	}
	provider := strings.ToLower(strings.TrimSpace(r.PathValue("provider")))
	if !isValidConnectorProvider(provider) {
		writeError(w, http.StatusBadRequest, "unsupported connector provider (expected slack or linear)")
		return
	}

	var req struct {
		SigningSecret string `json:"signingSecret"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}
	secret := strings.TrimSpace(req.SigningSecret)
	if len(secret) < minConnectorSecretBytes || len(secret) > maxConnectorSecretBytes || hasControlChars(secret) || !utf8.ValidString(secret) {
		writeError(w, http.StatusBadRequest, "signingSecret must be 16 to 512 printable UTF-8 bytes")
		return
	}

	// Pre-check membership outside the write transaction to avoid non-member lock contention on teams.id.
	if _, err := requireTeamMemberTx(s.readerDB(), teamID, user.ID); err != nil {
		writeStatusError(w, err, "failed to verify team membership")
		return
	}

	sealed, err := s.sealConnectorSecret(teamID, provider, secret)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to protect signing secret")
		return
	}

	now := s.nowUTC()
	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := lockTeamRowForUpdate(tx, teamID); err != nil {
			return err
		}
		caller, err := requireTeamMemberTx(tx, teamID, user.ID)
		if err != nil {
			return err
		}
		if !CanManageTeamConnectors(caller.Role) {
			return &httpStatusError{code: http.StatusForbidden, message: "owner or admin team role required"}
		}

		var existing TeamConnectorSecretModel
		qerr := tx.First(&existing, "team_id = ? AND provider = ?", teamID, provider).Error
		if qerr == nil {
			if existing.TeamID != teamID || existing.Provider != provider {
				return &httpStatusError{code: http.StatusNotFound, message: "team not found"}
			}
			if err := tx.Model(&TeamConnectorSecretModel{}).
				Where("id = ?", existing.ID).
				Updates(map[string]any{
					"signing_secret": sealed,
					"updated_at":     now,
				}).Error; err != nil {
				return err
			}
		} else if errors.Is(qerr, gorm.ErrRecordNotFound) {
			rec := TeamConnectorSecretModel{
				ID:            uuid.NewString(),
				TeamID:        teamID,
				Provider:      provider,
				SigningSecret: sealed,
				CreatedAt:     now,
				UpdatedAt:     now,
			}
			if cerr := tx.Create(&rec).Error; cerr != nil {
				if isUniqueConstraintError(cerr) {
					if uerr := tx.Model(&TeamConnectorSecretModel{}).
						Where("team_id = ? AND provider = ?", teamID, provider).
						Updates(map[string]any{
							"signing_secret": sealed,
							"updated_at":     now,
						}).Error; uerr != nil {
						return uerr
					}
				} else {
					return cerr
				}
			}
		} else {
			return qerr
		}

		_, err = appendTeamAuditLogTx(tx, teamAuditInput{
			TeamID:        teamID,
			ActorUserID:   user.ID,
			ActorUsername: user.Username,
			Action:        "connector.secret_updated",
			TargetType:    "connector",
			TargetID:      provider,
			Summary:       fmt.Sprintf("Updated signing secret for %s connector", provider),
			Now:           now,
		})
		return err
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to store connector secret")
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"provider":   provider,
		"configured": true,
	})
}

func isASCIIUnsignedInt(s string) bool {
	if s == "" || len(s) > 20 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func absInt64Diff(a, b int64) uint64 {
	if a >= b {
		return uint64(a) - uint64(b)
	}
	return uint64(b) - uint64(a)
}

// VerifySlackWebhookSignature checks X-Slack-Request-Timestamp (strict unsigned ASCII digits,
// no leading/trailing whitespace, <= 300s skew) and X-Slack-Signature ("v0=<64 hex>")
// using hmac.Equal over "v0:<ts>:<body>".
func VerifySlackWebhookSignature(secret, rawTimestamp, rawSignature string, body []byte, now time.Time) (int64, error) {
	if !isASCIIUnsignedInt(rawTimestamp) {
		return 0, errors.New("invalid slack timestamp")
	}
	ts, err := strconv.ParseInt(rawTimestamp, 10, 64)
	if err != nil || ts <= 0 {
		return 0, errors.New("invalid slack timestamp")
	}
	if absInt64Diff(now.UTC().Unix(), ts) > uint64(maxConnectorReplaySkew.Seconds()) {
		return 0, aiops.ErrWebhookTimestampSkew
	}

	sigStr := strings.TrimSpace(rawSignature)
	if !strings.HasPrefix(sigStr, "v0=") {
		return 0, aiops.ErrWebhookSignatureBad
	}
	hexPart := sigStr[3:]
	if len(hexPart) != 64 {
		return 0, aiops.ErrWebhookSignatureBad
	}
	gotSig, err := hex.DecodeString(hexPart)
	if err != nil || len(gotSig) != sha256.Size {
		return 0, aiops.ErrWebhookSignatureBad
	}

	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte("v0:"))
	_, _ = mac.Write([]byte(rawTimestamp))
	_, _ = mac.Write([]byte{':'})
	_, _ = mac.Write(body)
	expected := mac.Sum(nil)
	if !hmac.Equal(expected, gotSig) {
		return 0, aiops.ErrWebhookSignatureBad
	}
	return ts, nil
}

// VerifyLinearWebhookSignature verifies the hex HMAC-SHA256 Linear-Signature header in constant time.
func VerifyLinearWebhookSignature(secret, rawSignature string, body []byte) error {
	hexPart := strings.TrimSpace(rawSignature)
	if len(hexPart) != 64 {
		return aiops.ErrWebhookSignatureBad
	}
	gotSig, err := hex.DecodeString(hexPart)
	if err != nil || len(gotSig) != sha256.Size {
		return aiops.ErrWebhookSignatureBad
	}
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	if !hmac.Equal(mac.Sum(nil), gotSig) {
		return aiops.ErrWebhookSignatureBad
	}
	return nil
}

// verifyLinearWebhookTimestamp enforces a <= 300s replay window supporting both Linear's
// standard Unix-millisecond webhookTimestamp and Unix-second timestamps.
func verifyLinearWebhookTimestamp(rawTS int64, now time.Time) (int64, error) {
	if rawTS <= 0 {
		return 0, aiops.ErrWebhookTimestampSkew
	}
	maxSkewSec := uint64(maxConnectorReplaySkew.Seconds())
	if rawTS >= 1_000_000_000_000 {
		if absInt64Diff(now.UTC().UnixMilli(), rawTS) > maxSkewSec*1000 {
			return 0, aiops.ErrWebhookTimestampSkew
		}
		return rawTS / 1000, nil
	}
	if absInt64Diff(now.UTC().Unix(), rawTS) > maxSkewSec {
		return 0, aiops.ErrWebhookTimestampSkew
	}
	return rawTS, nil
}

func (s *Server) loadConnectorSecret(teamID, provider string) (string, bool) {
	if !isValidTeamResourceID(teamID) || !isValidConnectorProvider(provider) {
		return "", false
	}
	var rec TeamConnectorSecretModel
	if err := s.readerDB().Select("team_id, provider, signing_secret").First(&rec, "team_id = ? AND provider = ?", teamID, provider).Error; err != nil {
		return "", false
	}
	if rec.TeamID != teamID || rec.Provider != provider {
		return "", false
	}
	plain, err := s.openConnectorSecret(teamID, provider, rec.SigningSecret)
	if err != nil || plain == "" {
		return "", false
	}
	return plain, true
}

func readBoundedConnectorBody(r *http.Request) ([]byte, *httpStatusError) {
	if r.Body == nil {
		return nil, &httpStatusError{code: http.StatusBadRequest, message: "request body is required"}
	}
	defer r.Body.Close()
	body, err := io.ReadAll(io.LimitReader(r.Body, maxConnectorBodyBytes+1))
	if err != nil {
		return nil, &httpStatusError{code: http.StatusBadRequest, message: "failed to read request body"}
	}
	if len(body) > maxConnectorBodyBytes {
		return nil, &httpStatusError{code: http.StatusRequestEntityTooLarge, message: "connector payload exceeds 256 KiB limit"}
	}
	return body, nil
}

func isSlackApprovalBypassAttempt(payloadType, command, action, text string) bool {
	pt := strings.ToLower(strings.TrimSpace(payloadType))
	if pt == "block_actions" || pt == "interactive_message" || pt == "view_submission" {
		return true
	}
	act := strings.ToLower(strings.TrimSpace(action))
	if act == "approve" || act == "approve_gate" || act == "gate.decide" || act == "approval.decide" {
		return true
	}
	cmd := strings.ToLower(strings.TrimSpace(command))
	if strings.Contains(cmd, "approve") {
		return true
	}
	normText := strings.ToLower(strings.Join(strings.Fields(text), " "))
	if strings.HasPrefix(normText, "/airtty approve") || strings.HasPrefix(normText, "@airtty approve") ||
		strings.HasPrefix(normText, "approve gate") || strings.HasPrefix(normText, "approve tier") {
		return true
	}
	return false
}

func (s *Server) recordConnectorAuditEvent(teamID, provider, auditAction, status, summary string, now time.Time) error {
	nowMs := now.UTC().UnixMilli()
	return runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		if err := lockTeamRowForUpdate(tx, teamID); err != nil {
			return err
		}
		if err := tx.Model(&TeamConnectorSecretModel{}).
			Where("team_id = ? AND provider = ?", teamID, provider).
			Updates(map[string]any{
				"last_event_at_ms": nowMs,
				"last_status":      clampUTF8Bytes(status, 64),
				"updated_at":       now.UTC(),
			}).Error; err != nil {
			return err
		}
		_, err := appendTeamAuditLogTx(tx, teamAuditInput{
			TeamID:        teamID,
			ActorUserID:   "connector:" + provider,
			ActorUsername: provider,
			Action:        auditAction,
			TargetType:    "connector",
			TargetID:      provider,
			Summary:       summary,
			Now:           now,
		})
		return err
	})
}

func (s *Server) handleSlackConnectorEvents(w http.ResponseWriter, r *http.Request) {
	body, berr := readBoundedConnectorBody(r)
	if berr != nil {
		writeError(w, berr.code, berr.message)
		return
	}

	teamID := strings.TrimSpace(r.PathValue("teamId"))
	secret, ok := s.loadConnectorSecret(teamID, ConnectorProviderSlack)
	if !ok {
		// Uniform 401 avoids leaking whether teamId exists or has Slack configured.
		writeError(w, http.StatusUnauthorized, "invalid connector signature")
		return
	}

	now := s.nowUTC()
	rawTS := r.Header.Get("X-Slack-Request-Timestamp")
	ts, verr := VerifySlackWebhookSignature(
		secret,
		rawTS,
		r.Header.Get("X-Slack-Signature"),
		body,
		now,
	)
	if verr != nil {
		writeError(w, http.StatusUnauthorized, "invalid connector signature")
		return
	}

	var payload struct {
		Type      string `json:"type"`
		Challenge string `json:"challenge"`
		EventID   string `json:"event_id"`
		Command   string `json:"command"`
		Action    string `json:"action"`
		Text      string `json:"text"`
		Event     struct {
			Type    string `json:"type"`
			Channel string `json:"channel"`
			User    string `json:"user"`
			Text    string `json:"text"`
		} `json:"event"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		writeError(w, http.StatusBadRequest, "invalid slack json payload")
		return
	}

	// Only answer url_verification AFTER signature & timestamp skew have been verified.
	if payload.Type == "url_verification" {
		if payload.Challenge == "" || len(payload.Challenge) > 512 || !utf8.ValidString(payload.Challenge) || hasControlChars(payload.Challenge) {
			writeError(w, http.StatusBadRequest, "invalid url_verification challenge")
			return
		}
		if err := s.recordConnectorAuditEvent(
			teamID,
			ConnectorProviderSlack,
			"connector.slack.event",
			"verified",
			"Slack url_verification challenge verified",
			now,
		); err != nil {
			writeStatusError(w, err, "failed to record slack verification audit")
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"challenge": payload.Challenge})
		return
	}

	eventID := strings.TrimSpace(payload.EventID)
	if len(eventID) > 128 || hasControlChars(eventID) {
		writeError(w, http.StatusBadRequest, "invalid slack event_id")
		return
	}
	if s.webhookReplay != nil {
		replayKey := ""
		if eventID != "" {
			replayKey = "ev:" + eventID
		} else {
			replayKey = sha256HexDigest([]byte(rawTS), []byte{':'}, body)
		}
		if rerr := s.webhookReplay.CheckAndRemember("connector:slack:"+teamID, replayKey, ts, now); rerr != nil {
			if errors.Is(rerr, aiops.ErrWebhookTimestampSkew) {
				writeError(w, http.StatusUnauthorized, "invalid connector signature")
				return
			}
			writeError(w, http.StatusConflict, "replayed slack event delivery")
			return
		}
	}

	rawText := payload.Event.Text
	if rawText == "" {
		rawText = payload.Text
	}

	// Enforce hard security invariant: Slack connector NEVER approves Tier A/B/C gates.
	if isSlackApprovalBypassAttempt(payload.Type, payload.Command, payload.Action, rawText) {
		summary := fmt.Sprintf("Blocked Slack approval attempt (type=%s): %s", payload.Type, rawText)
		_ = s.recordConnectorAuditEvent(
			teamID,
			ConnectorProviderSlack,
			"connector.slack.event",
			"approval_blocked",
			summary,
			now,
		)
		writeError(w, http.StatusForbidden, "gate approvals via Slack are not permitted; use signed device approval")
		return
	}

	evKind := strings.TrimSpace(payload.Event.Type)
	if evKind == "" {
		evKind = strings.TrimSpace(payload.Type)
	}
	if evKind == "" {
		evKind = "unknown"
	}
	summary := fmt.Sprintf("Slack event %s", evKind)
	if strings.TrimSpace(payload.Event.Channel) != "" {
		summary += " channel=" + strings.TrimSpace(payload.Event.Channel)
	}
	if strings.TrimSpace(rawText) != "" {
		summary += ": " + rawText
	}

	if err := s.recordConnectorAuditEvent(
		teamID,
		ConnectorProviderSlack,
		"connector.slack.event",
		"accepted",
		summary,
		now,
	); err != nil {
		writeStatusError(w, err, "failed to record slack event")
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"provider":  ConnectorProviderSlack,
		"eventType": evKind,
	})
}

func (s *Server) handleLinearConnectorWebhook(w http.ResponseWriter, r *http.Request) {
	body, berr := readBoundedConnectorBody(r)
	if berr != nil {
		writeError(w, berr.code, berr.message)
		return
	}

	teamID := strings.TrimSpace(r.PathValue("teamId"))
	secret, ok := s.loadConnectorSecret(teamID, ConnectorProviderLinear)
	if !ok {
		// Uniform 401 avoids leaking whether teamId exists or has Linear configured.
		writeError(w, http.StatusUnauthorized, "invalid connector signature")
		return
	}

	if verr := VerifyLinearWebhookSignature(secret, r.Header.Get("Linear-Signature"), body); verr != nil {
		writeError(w, http.StatusUnauthorized, "invalid connector signature")
		return
	}

	var payload struct {
		Action           string `json:"action"`
		Type             string `json:"type"`
		WebhookTimestamp int64  `json:"webhookTimestamp"`
		Data             struct {
			ID          string `json:"id"`
			Identifier  string `json:"identifier"`
			Title       string `json:"title"`
			Body        string `json:"body"`
			Description string `json:"description"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		writeError(w, http.StatusBadRequest, "invalid linear json payload")
		return
	}

	now := s.nowUTC()
	tsSec, terr := verifyLinearWebhookTimestamp(payload.WebhookTimestamp, now)
	if terr != nil {
		writeError(w, http.StatusUnauthorized, "invalid or stale webhook timestamp")
		return
	}

	deliveryID := strings.TrimSpace(r.Header.Get("Linear-Delivery"))
	if len(deliveryID) > 128 || hasControlChars(deliveryID) {
		writeError(w, http.StatusBadRequest, "invalid linear delivery header")
		return
	}
	if s.webhookReplay != nil {
		// Linear-Signature signs the body only (not HTTP headers), so always enforce a
		// deterministic body-digest replay key FIRST before tracking the unsigned header.
		bodyKey := sha256HexDigest(body)
		if rerr := s.webhookReplay.CheckAndRemember("connector:linear:"+teamID, bodyKey, tsSec, now); rerr != nil {
			if errors.Is(rerr, aiops.ErrWebhookTimestampSkew) {
				writeError(w, http.StatusUnauthorized, "invalid or stale webhook timestamp")
				return
			}
			writeError(w, http.StatusConflict, "replayed linear webhook delivery")
			return
		}
		if deliveryID != "" {
			if rerr := s.webhookReplay.CheckAndRemember("connector:linear:"+teamID, "hdr:"+deliveryID, tsSec, now); rerr != nil {
				if errors.Is(rerr, aiops.ErrWebhookTimestampSkew) {
					writeError(w, http.StatusUnauthorized, "invalid or stale webhook timestamp")
					return
				}
				writeError(w, http.StatusConflict, "replayed linear webhook delivery")
				return
			}
		}
	}

	actLower := strings.ToLower(strings.TrimSpace(payload.Action))
	typeLower := strings.ToLower(strings.TrimSpace(payload.Type))
	if actLower == "approve" || actLower == "approve_gate" || typeLower == "approval" || typeLower == "decisiongate" {
		_ = s.recordConnectorAuditEvent(
			teamID,
			ConnectorProviderLinear,
			"connector.linear.webhook",
			"approval_blocked",
			fmt.Sprintf("Blocked Linear approval attempt (%s/%s)", payload.Type, payload.Action),
			now,
		)
		writeError(w, http.StatusForbidden, "gate approvals via Linear are not permitted; use signed device approval")
		return
	}

	detail := strings.TrimSpace(payload.Data.Body)
	if detail == "" {
		detail = strings.TrimSpace(payload.Data.Title)
	}
	if detail == "" {
		detail = strings.TrimSpace(payload.Data.Description)
	}
	parts := []string{"Linear webhook"}
	if t := strings.TrimSpace(payload.Type); t != "" {
		parts = append(parts, t)
	}
	if a := strings.TrimSpace(payload.Action); a != "" {
		parts = append(parts, a)
	}
	if ref := strings.TrimSpace(payload.Data.Identifier); ref != "" {
		parts = append(parts, ref)
	} else if id := strings.TrimSpace(payload.Data.ID); id != "" {
		parts = append(parts, id)
	}
	summary := strings.Join(parts, " ")
	if detail != "" {
		summary += ": " + detail
	}

	if err := s.recordConnectorAuditEvent(
		teamID,
		ConnectorProviderLinear,
		"connector.linear.webhook",
		"accepted",
		summary,
		now,
	); err != nil {
		writeStatusError(w, err, "failed to record linear webhook")
		return
	}

	writeJSON(w, http.StatusAccepted, map[string]any{
		"ok":       true,
		"provider": ConnectorProviderLinear,
		"type":     strings.TrimSpace(payload.Type),
		"action":   strings.TrimSpace(payload.Action),
	})
}
