package server

import (
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func (s *Server) handleAdminStats(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	now := time.Now().UTC()

	var totalUsers, totalNodes int64
	_ = s.db.Model(&UserModel{}).Count(&totalUsers).Error
	_ = s.db.Model(&NodeModel{}).Count(&totalNodes).Error

	var activeShareCodes int64
	_ = s.db.Model(&ShareCodeModel{}).
		Where("revoked_at IS NULL AND (expires_at IS NULL OR expires_at > ?) AND (max_uses = 0 OR used_count < max_uses)", now).
		Count(&activeShareCodes).Error

	var activeGrants int64
	_ = s.db.Model(&ShareGrantModel{}).
		Where("revoked_at IS NULL AND (expires_at IS NULL OR expires_at > ?)", now).
		Count(&activeGrants).Error

	natDist := make(map[string]int)
	var allNodes []NodeModel
	_ = s.db.Select("id, nat_type").Find(&allNodes).Error
	onlineCount := 0
	for i := range allNodes {
		nt := allNodes[i].NATType
		if nt == "" {
			nt = string(proto.NATUnknown)
		}
		natDist[nt]++
		if s.signal.IsOnline(allNodes[i].ID) {
			onlineCount++
		}
	}

	stats := proto.DashboardStats{
		TotalUsers:          int(totalUsers),
		TotalNodes:          int(totalNodes),
		OnlineNodes:         onlineCount,
		ActiveShareCodes:    int(activeShareCodes),
		ActiveGrants:        int(activeGrants),
		ActiveRelaySessions: s.relay.ActiveSessions(),
		RelayBytesForwarded: s.relay.BytesForwarded(),
		NATDistribution:     natDist,
	}
	writeJSON(w, http.StatusOK, stats)
}

func (s *Server) handleAdminListUsers(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	var models []UserModel
	_ = s.db.Order("created_at ASC").Find(&models).Error

	type passkeyCountRow struct {
		UserID string `gorm:"column:user_id"`
		Count  int    `gorm:"column:cnt"`
	}
	var countRows []passkeyCountRow
	_ = s.db.Model(&PasskeyCredentialModel{}).
		Select("user_id, COUNT(*) as cnt").
		Group("user_id").
		Scan(&countRows).Error
	countByUser := make(map[string]int, len(countRows))
	for _, row := range countRows {
		countByUser[row.UserID] = row.Count
	}

	users := make([]proto.UserInfo, 0, len(models))
	for i := range models {
		info := models[i].ToProto()
		info.PasskeyCount = countByUser[models[i].ID]
		users = append(users, info)
	}
	writeJSON(w, http.StatusOK, map[string]any{"users": users})
}

func (s *Server) handleAdminCreateUser(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	var req struct {
		Username     string `json:"username"`
		Password     string `json:"password"`
		Role         string `json:"role"`
		MaxNodes     *int   `json:"maxNodes"`
		RelayKbpsCap *int   `json:"relayKbpsCap"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	username := strings.TrimSpace(req.Username)
	if username == "" || len(username) > 64 {
		writeError(w, http.StatusBadRequest, "username must be 1 to 64 characters")
		return
	}
	if err := ValidatePasswordStrength(req.Password, s.cfg.MinPasswordLength); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	role := strings.TrimSpace(req.Role)
	if role == "" {
		role = proto.RoleUser
	}
	if role != proto.RoleUser && role != proto.RoleAdmin {
		writeError(w, http.StatusBadRequest, "role must be 'user' or 'admin'")
		return
	}

	var existing UserModel
	if err := s.db.Where("username = ?", username).First(&existing).Error; err == nil {
		writeError(w, http.StatusConflict, "username already exists")
		return
	}

	st := s.getSettings()
	maxNodes := st.DefaultMaxNodes
	if req.MaxNodes != nil {
		if *req.MaxNodes < 0 {
			writeError(w, http.StatusBadRequest, "maxNodes cannot be negative")
			return
		}
		maxNodes = *req.MaxNodes
	}
	relayCap := st.DefaultRelayKbpsCap
	if req.RelayKbpsCap != nil {
		if *req.RelayKbpsCap < 0 {
			writeError(w, http.StatusBadRequest, "relayKbpsCap cannot be negative")
			return
		}
		relayCap = *req.RelayKbpsCap
	}

	pwHash, err := HashPassword(req.Password)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to hash password")
		return
	}

	now := time.Now().UTC()
	u := UserModel{
		ID:           uuid.NewString(),
		Username:     username,
		PasswordHash: pwHash,
		Role:         role,
		Disabled:     false,
		MaxNodes:     maxNodes,
		RelayKbpsCap: relayCap,
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	if err := s.db.Create(&u).Error; err != nil {
		writeError(w, http.StatusConflict, "failed to create user")
		return
	}
	writeJSON(w, http.StatusOK, s.userToProto(&u))
}

func (s *Server) handleAdminPatchUser(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	userID := strings.TrimSpace(r.PathValue("id"))
	var target UserModel
	if err := s.db.First(&target, "id = ?", userID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}

	var req struct {
		Disabled     *bool   `json:"disabled"`
		Role         *string `json:"role"`
		MaxNodes     *int    `json:"maxNodes"`
		RelayKbpsCap *int    `json:"relayKbpsCap"`
		NewPassword  *string `json:"newPassword"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	if req.Role != nil {
		role := strings.TrimSpace(*req.Role)
		if role != proto.RoleUser && role != proto.RoleAdmin {
			writeError(w, http.StatusBadRequest, "role must be 'user' or 'admin'")
			return
		}
		target.Role = role
	}
	if req.Disabled != nil {
		target.Disabled = *req.Disabled
	}
	if req.MaxNodes != nil {
		if *req.MaxNodes < 0 {
			writeError(w, http.StatusBadRequest, "maxNodes cannot be negative")
			return
		}
		target.MaxNodes = *req.MaxNodes
	}
	if req.RelayKbpsCap != nil {
		if *req.RelayKbpsCap < 0 {
			writeError(w, http.StatusBadRequest, "relayKbpsCap cannot be negative")
			return
		}
		target.RelayKbpsCap = *req.RelayKbpsCap
	}
	passwordChanged := false
	if req.NewPassword != nil && *req.NewPassword != "" {
		if err := ValidatePasswordStrength(*req.NewPassword, s.cfg.MinPasswordLength); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		pwHash, err := HashPassword(*req.NewPassword)
		if err != nil {
			writeError(w, http.StatusInternalServerError, "failed to hash password")
			return
		}
		target.PasswordHash = pwHash
		target.TokenVersion = effectiveTokenVersion(target.TokenVersion) + 1
		passwordChanged = true
	}

	target.UpdatedAt = time.Now().UTC()
	if err := s.db.Save(&target).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update user")
		return
	}

	if req.RelayKbpsCap != nil {
		s.relay.UpdateUserLimiter(target.ID, target.RelayKbpsCap)
	}
	if passwordChanged {
		_ = s.db.Model(&RefreshTokenModel{}).Where("user_id = ?", target.ID).Update("revoked", true).Error
		s.signal.DisconnectUserNodes(target.ID)
		s.relay.DisconnectUserNodes(target.ID)
	}
	if target.Disabled {
		_ = s.db.Model(&RefreshTokenModel{}).Where("user_id = ?", target.ID).Update("revoked", true).Error
		_ = s.db.Model(&WatchTokenModel{}).Where("user_id = ?", target.ID).Update("revoked", true).Error
		s.relay.InvalidateAuthCache()
		s.signal.DisconnectUserNodes(target.ID)
		s.relay.DisconnectUserNodes(target.ID)
		if s.alerts != nil {
			s.alerts.RemoveUser(target.ID)
		}
	}

	writeJSON(w, http.StatusOK, s.userToProto(&target))
}

func (s *Server) handleAdminResetUserTOTP(w http.ResponseWriter, r *http.Request, adminUser *UserModel) {
	if r.Body != nil {
		_ = r.Body.Close()
	}
	userID := strings.TrimSpace(r.PathValue("id"))
	var target UserModel
	if err := s.db.First(&target, "id = ?", userID).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "user not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}

	now := time.Now().UTC()
	if err := s.db.Model(&UserModel{}).Where("id = ?", target.ID).Updates(map[string]any{
		"totp_enabled":              false,
		"totp_secret":               "",
		"totp_pending_secret":       "",
		"totp_recovery_hashes_json": "",
		"updated_at":                now,
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to reset user TOTP")
		return
	}

	target.TOTPEnabled = false
	target.TOTPSecret = ""
	target.TOTPPendingSecret = ""
	target.TOTPRecoveryHashesJSON = ""
	target.UpdatedAt = now

	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			target.ID,
			"",
			"账号安全中心",
			"管理员已重置两步验证（2FA）",
			fmt.Sprintf("平台管理员 @%s 已为账号 @%s 紧急重置两步验证（2FA），请登录后尽快重新绑定验证器或通行密钥。", adminUser.Username, target.Username),
			now,
		)
	}

	writeJSON(w, http.StatusOK, s.userToProto(&target))
}

func (s *Server) handleAdminDeleteUser(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	userID := strings.TrimSpace(r.PathValue("id"))
	var target UserModel
	if err := s.db.First(&target, "id = ?", userID).Error; err != nil {
		writeError(w, http.StatusNotFound, "user not found")
		return
	}

	var userNodes []NodeModel
	_ = s.db.Where("owner_user_id = ?", target.ID).Find(&userNodes).Error

	var activeGrants []ShareGrantModel
	_ = s.db.Where("(owner_user_id = ? OR grantee_user_id = ?) AND revoked_at IS NULL", target.ID, target.ID).
		Find(&activeGrants).Error

	err := s.db.Transaction(func(tx *gorm.DB) error {
		_ = tx.Where("user_id = ?", target.ID).Delete(&PasskeyCredentialModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&RefreshTokenModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&WatchTokenModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&PushDeviceTokenModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&AlertRuleConfigModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&AlertEventModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&NotificationOutboxModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&NodeInboxCommandModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&ApprovalModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&SessionEventModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&WorkspaceModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&UserSnippetModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&DecisionGateModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&WebhookSecretModel{}).Error
		_ = tx.Where("user_id = ?", target.ID).Delete(&WebhookEventModel{}).Error
		_ = tx.Where("owner_user_id = ? OR grantee_user_id = ?", target.ID, target.ID).Delete(&ShareGrantModel{}).Error
		_ = tx.Where("owner_user_id = ?", target.ID).Delete(&ShareCodeModel{}).Error
		_ = tx.Where("owner_user_id = ?", target.ID).Delete(&NodeModel{}).Error
		return tx.Delete(&UserModel{}, "id = ?", target.ID).Error
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to delete user")
		return
	}

	s.relay.InvalidateAuthCache()
	s.signal.DisconnectUserNodes(target.ID)
	s.relay.DisconnectUserNodes(target.ID)
	for i := range userNodes {
		s.signal.DisconnectNode(userNodes[i].ID)
		s.relay.DisconnectNode(userNodes[i].ID)
	}
	if s.snapshots != nil {
		s.snapshots.RemoveUser(target.ID)
	}
	if s.alerts != nil {
		s.alerts.RemoveUser(target.ID)
	}
	s.removeWebhookTriggerUser(target.ID)

	now := time.Now().UTC()
	for i := range activeGrants {
		g := &activeGrants[i]
		s.notifyGrantRevoked(g.NodeID, g.GranteeUserID, g.ID, g.ShareCodeID, now)
	}

	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAdminListNodes(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	var models []NodeModel
	_ = s.db.Order("created_at DESC").Find(&models).Error

	var users []UserModel
	_ = s.db.Select("id, username").Find(&users).Error
	userMap := make(map[string]string, len(users))
	for i := range users {
		userMap[users[i].ID] = users[i].Username
	}

	nodes := make([]proto.NodeInfo, 0, len(models))
	for i := range models {
		n := &models[i]
		nodes = append(nodes, n.ToProto(userMap[n.OwnerUserID], s.signal.IsOnline(n.ID)))
	}
	writeJSON(w, http.StatusOK, map[string]any{"nodes": nodes})
}

func (s *Server) handleAdminDeleteNode(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if err := s.deleteNodeAndCascade(&node); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to delete node")
		return
	}
	s.broadcastOwnerPeersSnapshot(node.OwnerUserID)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAdminListShares(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	now := time.Now().UTC()
	pubURL := s.resolvePublicServerURL(r)
	nodeNames := make(map[string]string)
	userNames := make(map[string]string)

	var codeModels []ShareCodeModel
	_ = s.db.Order("created_at DESC").Find(&codeModels).Error
	shares := make([]proto.ShareCodeInfo, 0, len(codeModels))
	for i := range codeModels {
		shares = append(shares, s.shareCodeToProto(&codeModels[i], nodeNames, userNames, pubURL))
	}

	var grantModels []ShareGrantModel
	_ = s.db.Order("created_at DESC").Find(&grantModels).Error
	grants := make([]proto.ShareGrantInfo, 0, len(grantModels))
	for i := range grantModels {
		grants = append(grants, s.shareGrantToProto(&grantModels[i], false, nodeNames, userNames, now))
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"shares": shares,
		"grants": grants,
	})
}

func (s *Server) handleAdminRevokeShare(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	shareID := strings.TrimSpace(r.PathValue("id"))
	var sc ShareCodeModel
	if err := s.db.First(&sc, "id = ?", shareID).Error; err != nil {
		writeError(w, http.StatusNotFound, "share code not found")
		return
	}
	if err := s.revokeShareCodeAndCascade(&sc); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to revoke share code")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAdminGetSettings(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	st := s.getSettings()
	writeJSON(w, http.StatusOK, st.ToProto())
}

func (s *Server) handleAdminPutSettings(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	var req proto.ServerSettings
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if req.DefaultMaxNodes < 0 || req.DefaultRelayKbpsCap < 0 {
		writeError(w, http.StatusBadRequest, "default limits cannot be negative")
		return
	}

	apnsEnv := strings.ToLower(strings.TrimSpace(req.APNsEnvironment))
	if apnsEnv == "" {
		apnsEnv = "production"
	}
	if apnsEnv != "production" && apnsEnv != "sandbox" {
		writeError(w, http.StatusBadRequest, "apnsEnvironment must be 'production' or 'sandbox'")
		return
	}

	st := s.getSettings()
	newPrivKey := strings.TrimSpace(req.APNsPrivateKey)
	if newPrivKey != "" {
		if _, err := ParseAPNsPrivateKey(newPrivKey); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		st.APNsPrivateKeyPEM = newPrivKey
	}

	teamID := strings.TrimSpace(req.APNsTeamID)
	keyID := strings.TrimSpace(req.APNsKeyID)
	bundleID := strings.TrimSpace(req.APNsBundleID)

	if req.APNsEnabled {
		if teamID == "" || keyID == "" || bundleID == "" || strings.TrimSpace(st.APNsPrivateKeyPEM) == "" {
			writeError(w, http.StatusBadRequest, "apnsTeamId, apnsKeyId, apnsBundleId, and apnsPrivateKey are required when apnsEnabled is true")
			return
		}
	}

	st.AllowOpenRegistration = req.AllowOpenRegistration
	st.DefaultMaxNodes = req.DefaultMaxNodes
	st.DefaultRelayKbpsCap = req.DefaultRelayKbpsCap
	st.PublicServerURL = strings.TrimRight(strings.TrimSpace(req.PublicServerURL), "/")
	if req.STUNPort1 > 0 {
		st.STUNPort1 = req.STUNPort1
	}
	if req.STUNPort2 > 0 {
		st.STUNPort2 = req.STUNPort2
	}
	st.APNsEnabled = req.APNsEnabled
	st.APNsTeamID = teamID
	st.APNsKeyID = keyID
	st.APNsBundleID = bundleID
	st.APNsEnvironment = apnsEnv
	st.UpdatedAt = time.Now().UTC()

	if err := s.db.Save(&st).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to save settings")
		return
	}
	if s.apns != nil {
		s.apns.InvalidateTokenCache()
	}
	writeJSON(w, http.StatusOK, st.ToProto())
}
