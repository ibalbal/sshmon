package server

import (
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func normalizeShareCode(raw string) string {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(strings.ToLower(s), strings.ToLower(proto.BrandURLScheme)+"://") {
		if u, err := url.Parse(s); err == nil {
			// airtty://share/AT-XXXX-XXXX?server=...
			p := strings.Trim(u.Path, "/")
			if p != "" {
				s = p
			} else if u.Host != "" && !strings.EqualFold(u.Host, "share") {
				s = u.Host
			}
		}
	}
	return strings.ToUpper(strings.TrimSpace(s))
}

func (s *Server) shareCodeToProto(sc *ShareCodeModel, nodeNames map[string]string, userNames map[string]string, publicURL string) proto.ShareCodeInfo {
	nodeName := nodeNames[sc.NodeID]
	var nodePort int
	if nodeName == "" || (sc.AllowHostSSH && sc.HostSSHPort == 0) {
		var n NodeModel
		if err := s.db.Select("name, host_ssh_port").First(&n, "id = ?", sc.NodeID).Error; err == nil {
			if nodeName == "" {
				nodeName = n.Name
				nodeNames[sc.NodeID] = nodeName
			}
			nodePort = n.EffectiveHostSSHPort()
		}
	}
	ownerName := userNames[sc.OwnerUserID]
	if ownerName == "" {
		var u UserModel
		if err := s.db.Select("username").First(&u, "id = ?", sc.OwnerUserID).Error; err == nil {
			ownerName = u.Username
			userNames[sc.OwnerUserID] = ownerName
		}
	}
	hostSSHPort := 0
	if sc.AllowHostSSH {
		if sc.HostSSHPort > 0 {
			hostSSHPort = sc.HostSSHPort
		} else if nodePort > 0 {
			hostSSHPort = nodePort
		} else {
			hostSSHPort = proto.DefaultHostSSHPort
		}
	}
	return proto.ShareCodeInfo{
		ID:                 sc.ID,
		Code:               sc.Code,
		ShareURL:           s.buildShareURL(sc.Code, publicURL),
		NodeID:             sc.NodeID,
		NodeName:           nodeName,
		OwnerUserID:        sc.OwnerUserID,
		OwnerUsername:      ownerName,
		Note:               sc.Note,
		AllowHostMetrics:   sc.AllowHostMetrics,
		AllowHostPTY:       sc.AllowHostPTY,
		AllowHostSSH:       sc.AllowHostSSH,
		HostSSHPort:        hostSSHPort,
		AllowLocalForwards: sc.AllowLocalForwards,
		LocalForwardPorts:  sc.LocalForwardPorts(),
		SubnetPolicy:       sc.SubnetPolicy(),
		MaxUses:            sc.MaxUses,
		UsedCount:          sc.UsedCount,
		MaxSessions:        sc.MaxSessions,
		ExpiresAt:          sc.ExpiresAt,
		RevokedAt:          sc.RevokedAt,
		CreatedAt:          sc.CreatedAt,
	}
}

func (s *Server) shareGrantToProto(g *ShareGrantModel, includeTicket bool, nodeNames map[string]string, userNames map[string]string, now time.Time) proto.ShareGrantInfo {
	nodeName := nodeNames[g.NodeID]
	var nodePort int
	if nodeName == "" || (g.AllowHostSSH && g.HostSSHPort == 0) {
		var n NodeModel
		if err := s.db.Select("name, host_ssh_port").First(&n, "id = ?", g.NodeID).Error; err == nil {
			if nodeName == "" {
				nodeName = n.Name
				nodeNames[g.NodeID] = nodeName
			}
			nodePort = n.EffectiveHostSSHPort()
		}
	}
	ownerName := userNames[g.OwnerUserID]
	if ownerName == "" {
		var u UserModel
		if err := s.db.Select("username").First(&u, "id = ?", g.OwnerUserID).Error; err == nil {
			ownerName = u.Username
			userNames[g.OwnerUserID] = ownerName
		}
	}
	granteeName := userNames[g.GranteeUserID]
	if granteeName == "" {
		var u UserModel
		if err := s.db.Select("username").First(&u, "id = ?", g.GranteeUserID).Error; err == nil {
			granteeName = u.Username
			userNames[g.GranteeUserID] = granteeName
		}
	}

	var ticket string
	if includeTicket && g.IsActive(now) {
		pks := s.getUserNodePubKeys(g.GranteeUserID)
		ticket, _ = s.signGrantTicketForGrant(g, pks, now)
	}
	hostSSHPort := 0
	if g.AllowHostSSH {
		if g.HostSSHPort > 0 {
			hostSSHPort = g.HostSSHPort
		} else if nodePort > 0 {
			hostSSHPort = nodePort
		} else {
			hostSSHPort = proto.DefaultHostSSHPort
		}
	}

	return proto.ShareGrantInfo{
		ID:                 g.ID,
		ShareCodeID:        g.ShareCodeID,
		Code:               g.Code,
		NodeID:             g.NodeID,
		NodeName:           nodeName,
		OwnerUserID:        g.OwnerUserID,
		OwnerUsername:      ownerName,
		GranteeUserID:      g.GranteeUserID,
		GranteeUsername:    granteeName,
		AllowHostMetrics:   g.AllowHostMetrics,
		AllowHostPTY:       g.AllowHostPTY,
		AllowHostSSH:       g.AllowHostSSH,
		HostSSHPort:        hostSSHPort,
		AllowLocalForwards: g.AllowLocalForwards,
		LocalForwardPorts:  g.LocalForwardPorts(),
		SubnetPolicy:       g.SubnetPolicy(),
		MaxSessions:        g.MaxSessions,
		UsedSessions:       g.UsedSessions,
		ExpiresAt:          g.ExpiresAt,
		RevokedAt:          g.RevokedAt,
		GrantTicket:        ticket,
		CreatedAt:          g.CreatedAt,
	}
}

func (s *Server) handleListShares(w http.ResponseWriter, r *http.Request, user *UserModel) {
	now := time.Now().UTC()
	pubURL := s.resolvePublicServerURL(r)
	nodeNames := make(map[string]string)
	userNames := map[string]string{user.ID: user.Username}

	var codes []ShareCodeModel
	_ = s.db.Where("owner_user_id = ?", user.ID).Order("created_at DESC").Find(&codes).Error
	created := make([]proto.ShareCodeInfo, 0, len(codes))
	for i := range codes {
		created = append(created, s.shareCodeToProto(&codes[i], nodeNames, userNames, pubURL))
	}

	var givenModels []ShareGrantModel
	_ = s.db.Where("owner_user_id = ?", user.ID).Order("created_at DESC").Find(&givenModels).Error
	grantsGiven := make([]proto.ShareGrantInfo, 0, len(givenModels))
	for i := range givenModels {
		grantsGiven = append(grantsGiven, s.shareGrantToProto(&givenModels[i], false, nodeNames, userNames, now))
	}

	var recvModels []ShareGrantModel
	_ = s.db.Where("grantee_user_id = ?", user.ID).Order("created_at DESC").Find(&recvModels).Error
	grantsReceived := make([]proto.ShareGrantInfo, 0, len(recvModels))
	for i := range recvModels {
		grantsReceived = append(grantsReceived, s.shareGrantToProto(&recvModels[i], true, nodeNames, userNames, now))
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"created":        created,
		"grantsGiven":    grantsGiven,
		"grantsReceived": grantsReceived,
	})
}

func (s *Server) handleCreateShare(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req proto.CreateShareRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	nodeID := strings.TrimSpace(req.NodeID)
	if nodeID == "" {
		writeError(w, http.StatusBadRequest, "nodeId is required")
		return
	}
	if req.MaxUses < 0 || req.MaxSessions < 0 || req.ExpiresInSeconds < 0 {
		writeError(w, http.StatusBadRequest, "limits and expiry cannot be negative")
		return
	}
	if _, err := proto.ValidateHostSSHPort(req.HostSSHPort); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	normLocalFwdPorts, fwdErr := proto.NormalizeLocalForwardPorts(req.LocalForwardPorts)
	if fwdErr != nil {
		writeError(w, http.StatusBadRequest, fwdErr.Error())
		return
	}
	shareHostSSHPort := 0
	if req.AllowHostSSH && req.HostSSHPort > 0 {
		shareHostSSHPort = req.HostSSHPort
	}

	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID {
		writeError(w, http.StatusForbidden, "can only create share codes for your own nodes")
		return
	}

	now := time.Now().UTC()
	var expPtr *time.Time
	if req.ExpiresInSeconds > 0 {
		t := now.Add(time.Duration(req.ExpiresInSeconds) * time.Second)
		expPtr = &t
	}

	var sc ShareCodeModel
	var created bool
	for attempt := 0; attempt < 10; attempt++ {
		code, err := GenerateShareCode()
		if err != nil {
			writeError(w, http.StatusInternalServerError, "failed to generate share code")
			return
		}
		sc = ShareCodeModel{
			ID:                 uuid.NewString(),
			Code:               code,
			NodeID:             node.ID,
			OwnerUserID:        user.ID,
			Note:               strings.TrimSpace(req.Note),
			AllowHostMetrics:   req.AllowHostMetrics,
			AllowHostPTY:       req.AllowHostPTY,
			AllowHostSSH:       req.AllowHostSSH,
			HostSSHPort:        shareHostSSHPort,
			AllowLocalForwards: req.AllowLocalForwards,
			MaxUses:            req.MaxUses,
			UsedCount:          0,
			MaxSessions:        req.MaxSessions,
			ExpiresAt:          expPtr,
			CreatedAt:          now,
			UpdatedAt:          now,
		}
		sc.SetLocalForwardPorts(normLocalFwdPorts)
		sc.SetSubnetPolicy(req.SubnetPolicy)
		if err := s.db.Create(&sc).Error; err == nil {
			created = true
			break
		}
	}
	if !created {
		writeError(w, http.StatusInternalServerError, "failed to allocate unique share code")
		return
	}

	pubURL := s.resolvePublicServerURL(r)
	nodeNames := map[string]string{node.ID: node.Name}
	userNames := map[string]string{user.ID: user.Username}
	writeJSON(w, http.StatusOK, s.shareCodeToProto(&sc, nodeNames, userNames, pubURL))
}

func (s *Server) handleRedeemShare(w http.ResponseWriter, r *http.Request, user *UserModel) {
	now := time.Now().UTC()
	clientIP := s.clientIP(r)
	if s.authLimiter != nil && !s.authLimiter.CheckRedeemAllowed(user.ID, clientIP, now) {
		writeError(w, http.StatusTooManyRequests, "共享码兑换尝试过于频繁，请 5 分钟后再试")
		return
	}

	var req proto.RedeemShareRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	code := normalizeShareCode(req.Code)
	if code == "" {
		writeError(w, http.StatusBadRequest, "code is required")
		return
	}

	s.redeemMu.Lock()
	defer s.redeemMu.Unlock()

	var grant ShareGrantModel
	var targetNode NodeModel
	var ownerUser UserModel
	var statusErr int
	var msgErr string

	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		var sc ShareCodeModel
		if err := tx.Where("code = ?", code).First(&sc).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				statusErr = http.StatusNotFound
				msgErr = "share code not found"
			} else {
				statusErr = http.StatusInternalServerError
				msgErr = "database error"
			}
			return err
		}

		if sc.RevokedAt != nil {
			statusErr = http.StatusBadRequest
			msgErr = "share code has been revoked"
			return errors.New(msgErr)
		}
		if sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt) {
			statusErr = http.StatusBadRequest
			msgErr = "share code has expired"
			return errors.New(msgErr)
		}
		if sc.OwnerUserID == user.ID {
			statusErr = http.StatusBadRequest
			msgErr = "cannot redeem your own share code"
			return errors.New(msgErr)
		}
		if sc.MaxUses > 0 && sc.UsedCount >= sc.MaxUses {
			statusErr = http.StatusBadRequest
			msgErr = "share code redemption limit reached"
			return errors.New(msgErr)
		}

		if err := tx.First(&targetNode, "id = ?", sc.NodeID).Error; err != nil {
			statusErr = http.StatusNotFound
			msgErr = "shared node no longer exists"
			return err
		}
		if err := tx.First(&ownerUser, "id = ?", sc.OwnerUserID).Error; err != nil || ownerUser.Disabled {
			statusErr = http.StatusForbidden
			msgErr = "share owner account is unavailable"
			return errors.New(msgErr)
		}

		sc.UsedCount++
		sc.UpdatedAt = now
		if err := tx.Save(&sc).Error; err != nil {
			statusErr = http.StatusInternalServerError
			msgErr = "failed to update share usage"
			return err
		}

		// Match only an active (non-revoked) grant so re-redeeming after a revocation allocates a fresh
		// grant ID while leaving the old revoked row intact to invalidate previously signed tickets.
		err := tx.Where("share_code_id = ? AND grantee_user_id = ? AND revoked_at IS NULL", sc.ID, user.ID).First(&grant).Error
		if err == nil {
			grant.Code = sc.Code
			grant.NodeID = sc.NodeID
			grant.OwnerUserID = sc.OwnerUserID
			grant.AllowHostMetrics = sc.AllowHostMetrics
			grant.AllowHostPTY = sc.AllowHostPTY
			grant.AllowHostSSH = sc.AllowHostSSH
			grant.HostSSHPort = sc.HostSSHPort
			grant.AllowLocalForwards = sc.AllowLocalForwards
			grant.LocalForwardPortsJSON = sc.LocalForwardPortsJSON
			grant.SubnetPolicyJSON = sc.SubnetPolicyJSON
			grant.MaxSessions = sc.MaxSessions
			grant.ExpiresAt = sc.ExpiresAt
			grant.RevokedAt = nil
			grant.UpdatedAt = now
			if err := tx.Save(&grant).Error; err != nil {
				statusErr = http.StatusInternalServerError
				msgErr = "failed to update share grant"
				return err
			}
		} else if errors.Is(err, gorm.ErrRecordNotFound) {
			grant = ShareGrantModel{
				ID:                    uuid.NewString(),
				ShareCodeID:           sc.ID,
				Code:                  sc.Code,
				NodeID:                sc.NodeID,
				OwnerUserID:           sc.OwnerUserID,
				GranteeUserID:         user.ID,
				AllowHostMetrics:      sc.AllowHostMetrics,
				AllowHostPTY:          sc.AllowHostPTY,
				AllowHostSSH:          sc.AllowHostSSH,
				HostSSHPort:           sc.HostSSHPort,
				AllowLocalForwards:    sc.AllowLocalForwards,
				LocalForwardPortsJSON: sc.LocalForwardPortsJSON,
				SubnetPolicyJSON:      sc.SubnetPolicyJSON,
				MaxSessions:           sc.MaxSessions,
				UsedSessions:          0,
				ExpiresAt:             sc.ExpiresAt,
				RevokedAt:             nil,
				CreatedAt:             now,
				UpdatedAt:             now,
			}
			if err := tx.Create(&grant).Error; err != nil {
				statusErr = http.StatusInternalServerError
				msgErr = "failed to create share grant"
				return err
			}
		} else {
			statusErr = http.StatusInternalServerError
			msgErr = "database error"
			return err
		}

		return nil
	})
	if txErr != nil {
		if s.authLimiter != nil {
			s.authLimiter.RecordRedeemFailure(user.ID, clientIP, now)
		}
		if statusErr == 0 {
			statusErr = http.StatusBadRequest
			msgErr = txErr.Error()
		}
		writeError(w, statusErr, msgErr)
		return
	}

	s.relay.InvalidateAuthCache()
	s.broadcastPeerUpdate(targetNode.ID)

	nodeNames := map[string]string{targetNode.ID: targetNode.Name}
	userNames := map[string]string{
		ownerUser.ID: ownerUser.Username,
		user.ID:      user.Username,
	}
	info := s.shareGrantToProto(&grant, true, nodeNames, userNames, now)
	writeJSON(w, http.StatusOK, info)
}

func (s *Server) handleRevokeShare(w http.ResponseWriter, r *http.Request, user *UserModel) {
	shareID := strings.TrimSpace(r.PathValue("id"))
	var sc ShareCodeModel
	if err := s.db.First(&sc, "id = ?", shareID).Error; err != nil {
		writeError(w, http.StatusNotFound, "share code not found")
		return
	}
	if sc.OwnerUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	if err := s.revokeShareCodeAndCascade(&sc); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to revoke share code")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleRevokeGrant(w http.ResponseWriter, r *http.Request, user *UserModel) {
	grantID := strings.TrimSpace(r.PathValue("id"))
	var grant ShareGrantModel
	if err := s.db.First(&grant, "id = ?", grantID).Error; err != nil {
		writeError(w, http.StatusNotFound, "grant not found")
		return
	}
	if grant.OwnerUserID != user.ID && grant.GranteeUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	now := time.Now().UTC()
	if grant.RevokedAt == nil {
		grant.RevokedAt = &now
		grant.UpdatedAt = now
		if err := s.db.Save(&grant).Error; err != nil {
			writeError(w, http.StatusInternalServerError, "failed to revoke grant")
			return
		}
	}

	s.relay.InvalidateAuthCache()
	s.notifyGrantRevokedWithScope(grant.NodeID, grant.GranteeUserID, grant.ID, grant.ShareCodeID, false, grant.ExpiresAt, now)

	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) revokeShareCodeAndCascade(sc *ShareCodeModel) error {
	now := time.Now().UTC()
	var affectedGrants []ShareGrantModel

	err := s.db.Transaction(func(tx *gorm.DB) error {
		if sc.RevokedAt == nil {
			sc.RevokedAt = &now
			sc.UpdatedAt = now
			if err := tx.Save(sc).Error; err != nil {
				return err
			}
		}
		if err := tx.Where("share_code_id = ? AND revoked_at IS NULL", sc.ID).Find(&affectedGrants).Error; err != nil {
			return err
		}
		if len(affectedGrants) > 0 {
			if err := tx.Model(&ShareGrantModel{}).
				Where("share_code_id = ? AND revoked_at IS NULL", sc.ID).
				Updates(map[string]any{
					"revoked_at": now,
					"updated_at": now,
				}).Error; err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}

	s.relay.InvalidateAuthCache()

	if len(affectedGrants) == 0 {
		// Still notify owner's node that the share code itself was revoked.
		s.signal.SendToNode(sc.NodeID, proto.SignalEnvelope{
			Type:             "grant_revoked",
			ToNodeID:         sc.NodeID,
			ShareID:          sc.ID,
			ShareRevoked:     true,
			RevokedExpiresAt: proto.RevocationExpiryUnix(now, sc.ExpiresAt),
			Timestamp:        now.Unix(),
		})
	} else {
		for i := range affectedGrants {
			g := &affectedGrants[i]
			expRef := sc.ExpiresAt
			if expRef != nil && (g.ExpiresAt == nil || g.ExpiresAt.After(*expRef)) {
				expRef = g.ExpiresAt
			}
			s.notifyGrantRevokedWithScope(sc.NodeID, g.GranteeUserID, g.ID, sc.ID, true, expRef, now)
		}
	}
	return nil
}

func (s *Server) notifyGrantRevoked(ownerNodeID, granteeUserID, grantID, shareID string, now time.Time) {
	s.notifyGrantRevokedWithScope(ownerNodeID, granteeUserID, grantID, shareID, false, nil, now)
}

func (s *Server) notifyGrantRevokedWithScope(ownerNodeID, granteeUserID, grantID, shareID string, shareRevoked bool, expiresAt *time.Time, now time.Time) {
	revExpUnix := proto.RevocationExpiryUnix(now, expiresAt)
	// Push grant_revoked immediately to owner's online node so active streams terminate immediately.
	s.signal.SendToNode(ownerNodeID, proto.SignalEnvelope{
		Type:             "grant_revoked",
		ToNodeID:         ownerNodeID,
		GrantID:          grantID,
		ShareID:          shareID,
		ShareRevoked:     shareRevoked,
		RevokedExpiresAt: revExpUnix,
		Timestamp:        now.Unix(),
	})

	// Also push grant_revoked to all online nodes belonging to the grantee.
	if granteeUserID != "" {
		var granteeNodes []NodeModel
		_ = s.db.Where("owner_user_id = ?", granteeUserID).Find(&granteeNodes).Error
		for i := range granteeNodes {
			gnID := granteeNodes[i].ID
			s.signal.SendToNode(gnID, proto.SignalEnvelope{
				Type:             "grant_revoked",
				ToNodeID:         gnID,
				GrantID:          grantID,
				ShareID:          shareID,
				ShareRevoked:     shareRevoked,
				RevokedExpiresAt: revExpUnix,
				Timestamp:        now.Unix(),
			})
		}
	}
}
