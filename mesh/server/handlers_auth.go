package server

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func (s *Server) issueAuthTokens(user *UserModel) (proto.AuthResponse, error) {
	now := time.Now().UTC()
	accessTok, accessExp, err := issueAccessToken(user, s.serverPrivKey, now)
	if err != nil {
		return proto.AuthResponse{}, err
	}
	rawRefresh, hashRefresh, err := generateRefreshToken()
	if err != nil {
		return proto.AuthResponse{}, err
	}
	rt := RefreshTokenModel{
		ID:        uuid.NewString(),
		UserID:    user.ID,
		TokenHash: hashRefresh,
		ExpiresAt: now.Add(refreshTokenTTL),
		Revoked:   false,
		CreatedAt: now,
	}
	if err := s.db.Create(&rt).Error; err != nil {
		return proto.AuthResponse{}, err
	}

	return proto.AuthResponse{
		AccessToken:     accessTok,
		RefreshToken:    rawRefresh,
		ExpiresAt:       accessExp.Unix(),
		ServerPublicKey: s.serverPubB64,
		User:            s.userToProto(user),
	}, nil
}

func (s *Server) handleAuthRegister(w http.ResponseWriter, r *http.Request) {
	now := time.Now().UTC()
	clientIP := s.clientIP(r)
	if s.authLimiter != nil && !s.authLimiter.AllowRegister(clientIP, now) {
		writeError(w, http.StatusTooManyRequests, "注册请求过于频繁，请稍后再试")
		return
	}

	var req proto.AuthRequest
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

	pwHash, err := HashPassword(req.Password)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to hash password")
		return
	}

	var createdUser UserModel
	var statusErr int
	var msgErr string

	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		var existing UserModel
		if err := tx.Where("username = ?", username).First(&existing).Error; err == nil {
			statusErr = http.StatusConflict
			msgErr = "username already exists"
			return errors.New(msgErr)
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			statusErr = http.StatusInternalServerError
			msgErr = "database error"
			return err
		}

		var adminCount int64
		if err := tx.Model(&UserModel{}).Where("role = ?", proto.RoleAdmin).Count(&adminCount).Error; err != nil {
			statusErr = http.StatusInternalServerError
			msgErr = "database error"
			return err
		}

		var settings ServerSettingModel
		if err := tx.First(&settings, "id = ?", 1).Error; err != nil {
			settings = ServerSettingModel{
				AllowOpenRegistration: true,
				DefaultMaxNodes:       20,
				DefaultRelayKbpsCap:   4096,
			}
		}

		role := proto.RoleUser
		if adminCount == 0 {
			role = proto.RoleAdmin
		} else if !settings.AllowOpenRegistration {
			statusErr = http.StatusForbidden
			msgErr = "open registration is disabled by administrator"
			return errors.New(msgErr)
		}

		createdUser = UserModel{
			ID:           uuid.NewString(),
			Username:     username,
			PasswordHash: pwHash,
			Role:         role,
			Disabled:     false,
			MaxNodes:     settings.DefaultMaxNodes,
			RelayKbpsCap: settings.DefaultRelayKbpsCap,
			TokenVersion: 1,
			CreatedAt:    now,
			UpdatedAt:    now,
		}
		if err := tx.Create(&createdUser).Error; err != nil {
			statusErr = http.StatusConflict
			msgErr = "username already exists"
			return err
		}
		return nil
	})
	if txErr != nil {
		if statusErr == 0 {
			statusErr = http.StatusBadRequest
			msgErr = txErr.Error()
		}
		writeError(w, statusErr, msgErr)
		return
	}

	resp, err := s.issueAuthTokens(&createdUser)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to issue tokens")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) verifyUserTOTPOrRecovery(user *UserModel, code string, now time.Time) bool {
	if VerifyTOTPCode(user.TOTPSecret, code, now) {
		return true
	}
	if matched, updatedJSON := ConsumeRecoveryCode(user.TOTPRecoveryHashesJSON, code); matched {
		user.TOTPRecoveryHashesJSON = updatedJSON
		_ = s.db.Model(&UserModel{}).Where("id = ?", user.ID).Update("totp_recovery_hashes_json", updatedJSON).Error
		return true
	}
	return false
}

func (s *Server) handleAuthLogin(w http.ResponseWriter, r *http.Request) {
	var req proto.AuthRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	username := strings.TrimSpace(req.Username)
	if username == "" || req.Password == "" {
		writeError(w, http.StatusBadRequest, "username and password are required")
		return
	}
	if len(req.Password) > maxPasswordBytes {
		writeError(w, http.StatusUnauthorized, "invalid username or password")
		return
	}

	now := time.Now().UTC()
	clientIP := s.clientIP(r)
	if s.authLimiter != nil && !s.authLimiter.CheckLoginAllowed(clientIP, username, now) {
		writeError(w, http.StatusTooManyRequests, "登录尝试过于频繁，已触发防爆破保护，请 5 分钟后再试")
		return
	}

	var user UserModel
	if err := s.db.Where("username = ?", username).First(&user).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			var matches []UserModel
			if ciErr := s.db.Where("LOWER(username) = LOWER(?)", username).Limit(2).Find(&matches).Error; ciErr == nil && len(matches) == 1 {
				user = matches[0]
				err = nil
			}
		}
		if err != nil {
			if s.authLimiter != nil {
				s.authLimiter.RecordLoginFailure(clientIP, username, now)
			}
			writeError(w, http.StatusUnauthorized, "invalid username or password")
			return
		}
	}

	ok, err := VerifyPassword(req.Password, user.PasswordHash)
	if err != nil || !ok {
		streak := 0
		if s.authLimiter != nil {
			streak = s.authLimiter.RecordLoginFailure(clientIP, username, now)
		}
		if streak == 5 && s.alerts != nil {
			s.alerts.EmitSecurityEvent(
				user.ID,
				"",
				"账号安全中心",
				"检测到异常密码爆破尝试",
				fmt.Sprintf("账号 @%s 连续多次密码验证失败（来源 %s），系统已启动限流防护。", user.Username, clientIP),
				now,
			)
		}
		writeError(w, http.StatusUnauthorized, "invalid username or password")
		return
	}
	if user.Disabled {
		writeError(w, http.StatusForbidden, "account is disabled")
		return
	}

	if user.TOTPEnabled {
		totpCode := strings.TrimSpace(req.TOTPCode)
		if totpCode == "" {
			writeJSON(w, http.StatusUnauthorized, map[string]any{
				"error":        "该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码",
				"totpRequired": true,
			})
			return
		}
		if !s.verifyUserTOTPOrRecovery(&user, totpCode, now) {
			if s.authLimiter != nil {
				s.authLimiter.RecordLoginFailure(clientIP, username, now)
			}
			writeJSON(w, http.StatusUnauthorized, map[string]any{
				"error":        "两步验证码或恢复码无效",
				"totpRequired": true,
			})
			return
		}
	}

	if s.authLimiter != nil {
		s.authLimiter.ClearLoginFailures(clientIP, username)
	}

	resp, err := s.issueAuthTokens(&user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to issue tokens")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAuthLogout(w http.ResponseWriter, r *http.Request) {
	var req struct {
		RefreshToken string `json:"refreshToken"`
	}
	_ = decodeJSONBody(r, &req)
	raw := strings.TrimSpace(req.RefreshToken)
	if raw != "" {
		hash := hashRefreshToken(raw)
		_ = s.db.Model(&RefreshTokenModel{}).Where("token_hash = ?", hash).Update("revoked", true).Error
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAuthRefresh(w http.ResponseWriter, r *http.Request) {
	var req struct {
		RefreshToken string `json:"refreshToken"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	raw := strings.TrimSpace(req.RefreshToken)
	if raw == "" {
		writeError(w, http.StatusBadRequest, "refreshToken is required")
		return
	}

	hash := hashRefreshToken(raw)
	now := time.Now().UTC()

	var rt RefreshTokenModel
	if err := s.db.Where("token_hash = ?", hash).First(&rt).Error; err != nil {
		writeError(w, http.StatusUnauthorized, "invalid refresh token")
		return
	}
	if rt.Revoked || !now.Before(rt.ExpiresAt) {
		writeError(w, http.StatusUnauthorized, "refresh token expired or revoked")
		return
	}

	var user UserModel
	if err := s.db.First(&user, "id = ?", rt.UserID).Error; err != nil {
		writeError(w, http.StatusUnauthorized, "account not found")
		return
	}
	if user.Disabled {
		writeError(w, http.StatusForbidden, "account is disabled")
		return
	}

	// Rotate refresh token atomically so a token cannot be replayed.
	res := s.db.Model(&RefreshTokenModel{}).Where("id = ? AND revoked = ?", rt.ID, false).Update("revoked", true)
	if res.Error != nil || res.RowsAffected == 0 {
		writeError(w, http.StatusUnauthorized, "refresh token already used")
		return
	}

	resp, err := s.issueAuthTokens(&user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to issue tokens")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAuthMe(w http.ResponseWriter, r *http.Request, user *UserModel) {
	writeJSON(w, http.StatusOK, s.userToProto(user))
}

func (s *Server) handleAuthPassword(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		CurrentPassword string `json:"currentPassword"`
		NewPassword     string `json:"newPassword"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := ValidatePasswordStrength(req.NewPassword, s.cfg.MinPasswordLength); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	ok, err := VerifyPassword(req.CurrentPassword, user.PasswordHash)
	if err != nil || !ok {
		writeError(w, http.StatusUnauthorized, "currentPassword is incorrect")
		return
	}

	newHash, err := HashPassword(req.NewPassword)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to hash password")
		return
	}

	now := time.Now().UTC()
	nextVer := effectiveTokenVersion(user.TokenVersion) + 1

	err = s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
			"password_hash": newHash,
			"token_version": nextVer,
			"updated_at":    now,
		}).Error; err != nil {
			return err
		}
		// Revoke all previously issued refresh tokens so stolen sessions cannot refresh!
		return tx.Model(&RefreshTokenModel{}).Where("user_id = ? AND revoked = ?", user.ID, false).Update("revoked", true).Error
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update password")
		return
	}

	user.PasswordHash = newHash
	user.TokenVersion = nextVer
	user.UpdatedAt = now

	// Disconnect existing signaling/relay sockets so nodes must re-authenticate with fresh credentials.
	s.signal.DisconnectUserNodes(user.ID)
	s.relay.DisconnectUserNodes(user.ID)

	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			user.ID,
			"",
			"账号安全中心",
			"账号密码已更新并吊销旧会话",
			fmt.Sprintf("账号 @%s 登录密码已修改，所有旧设备刷新令牌与访问凭证已立即作废。", user.Username),
			now,
		)
	}

	freshTokens, terr := s.issueAuthTokens(user)
	if terr != nil {
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"accessToken":     freshTokens.AccessToken,
		"refreshToken":    freshTokens.RefreshToken,
		"expiresAt":       freshTokens.ExpiresAt,
		"serverPublicKey": freshTokens.ServerPublicKey,
		"user":            freshTokens.User,
	})
}

func (s *Server) handleAuthTOTPSetup(w http.ResponseWriter, r *http.Request, user *UserModel) {
	if r.Body != nil {
		_ = r.Body.Close()
	}
	secret, err := GenerateTOTPSecret()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to generate TOTP secret")
		return
	}
	if err := s.db.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
		"totp_pending_secret": secret,
		"updated_at":          time.Now().UTC(),
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to save pending TOTP secret")
		return
	}
	writeJSON(w, http.StatusOK, proto.TOTPSetupResponse{
		Secret:     secret,
		OTPAuthURL: BuildOTPAuthURL("SSHMon", user.Username, secret),
		Account:    user.Username,
		Issuer:     "SSHMon",
	})
}

func (s *Server) handleAuthTOTPEnable(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		Password string `json:"password"`
		Code     string `json:"code"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	ok, err := VerifyPassword(req.Password, user.PasswordHash)
	if err != nil || !ok {
		writeError(w, http.StatusUnauthorized, "当前登录密码验证失败")
		return
	}
	pending := strings.TrimSpace(user.TOTPPendingSecret)
	if pending == "" {
		writeError(w, http.StatusBadRequest, "请先生成两步验证密钥再进行绑定验证")
		return
	}
	now := time.Now().UTC()
	if !VerifyTOTPCode(pending, req.Code, now) {
		writeError(w, http.StatusBadRequest, "6 位动态验证码不正确或已过期，请核对手机验证器时间")
		return
	}
	plainCodes, hashesJSON, err := GenerateRecoveryCodes()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to generate recovery codes")
		return
	}
	if err := s.db.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
		"totp_enabled":              true,
		"totp_secret":               pending,
		"totp_pending_secret":       "",
		"totp_recovery_hashes_json": hashesJSON,
		"updated_at":                now,
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to enable TOTP")
		return
	}
	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			user.ID,
			"",
			"账号安全中心",
			"已开启两步验证（2FA）",
			fmt.Sprintf("账号 @%s 已绑定动态口令两步验证，新设备登录须校验动态码。", user.Username),
			now,
		)
	}
	writeJSON(w, http.StatusOK, proto.TOTPEnableResponse{
		OK:            true,
		RecoveryCodes: plainCodes,
	})
}

func (s *Server) handleAuthTOTPDisable(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		Password string `json:"password"`
		Code     string `json:"code"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	ok, err := VerifyPassword(req.Password, user.PasswordHash)
	if err != nil || !ok {
		writeError(w, http.StatusUnauthorized, "当前登录密码验证失败")
		return
	}
	now := time.Now().UTC()
	if user.TOTPEnabled && !s.verifyUserTOTPOrRecovery(user, req.Code, now) {
		writeError(w, http.StatusUnauthorized, "两步验证码或恢复码错误")
		return
	}
	if err := s.db.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
		"totp_enabled":              false,
		"totp_secret":               "",
		"totp_pending_secret":       "",
		"totp_recovery_hashes_json": "",
		"updated_at":                now,
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to disable TOTP")
		return
	}
	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			user.ID,
			"",
			"账号安全中心",
			"两步验证（2FA）已关闭",
			fmt.Sprintf("账号 @%s 已关闭两步验证防护。", user.Username),
			now,
		)
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAuthUpdateSecurity(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		RequireNodeApproval *bool `json:"requireNodeApproval"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if req.RequireNodeApproval != nil {
		user.RequireNodeApproval = *req.RequireNodeApproval
		user.UpdatedAt = time.Now().UTC()
		if err := s.db.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
			"require_node_approval": user.RequireNodeApproval,
			"updated_at":            user.UpdatedAt,
		}).Error; err != nil {
			writeError(w, http.StatusInternalServerError, "failed to update security preferences")
			return
		}
	}
	writeJSON(w, http.StatusOK, s.userToProto(user))
}

func (s *Server) handleAuthListPasskeys(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var models []PasskeyCredentialModel
	_ = s.db.Where("user_id = ?", user.ID).Order("created_at DESC").Find(&models).Error
	out := make([]proto.PasskeyInfo, 0, len(models))
	for i := range models {
		out = append(out, models[i].ToProto())
	}
	writeJSON(w, http.StatusOK, map[string]any{"passkeys": out})
}

func (s *Server) handleAuthPasskeyRegisterBegin(w http.ResponseWriter, r *http.Request, user *UserModel) {
	pubURL := s.getSettings().PublicServerURL
	rpID, err := deriveWebAuthnRPID(r, pubURL, s.cfg.AllowedOrigins...)
	if err != nil {
		writeError(w, http.StatusForbidden, "当前浏览器访问来源未被允许进行通行密钥注册")
		return
	}

	var req struct {
		Name string `json:"name"`
	}
	if err := decodeOptionalJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	now := time.Now().UTC()
	challengeID, challengeB64, err := s.webauthn.Issue(webAuthnCeremonyRegister, rpID, user.ID, req.Name, now)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to create WebAuthn challenge")
		return
	}

	var existing []PasskeyCredentialModel
	_ = s.db.Where("user_id = ?", user.ID).Order("created_at ASC").Find(&existing).Error
	exclude := make([]PasskeyCredentialDescriptor, 0, len(existing))
	for i := range existing {
		exclude = append(exclude, PasskeyCredentialDescriptor{
			Type:       "public-key",
			ID:         existing[i].CredentialID,
			Transports: existing[i].Transports(),
		})
	}

	resp := PasskeyRegisterBeginResponse{
		ChallengeID: challengeID,
		PublicKey: PasskeyCreationPublicKeyOptions{
			RP: PasskeyRPInfo{
				Name: "SSH Mon",
				ID:   rpID,
			},
			User: PasskeyUserEntity{
				ID:          base64.RawURLEncoding.EncodeToString([]byte(user.ID)),
				Name:        user.Username,
				DisplayName: user.Username,
			},
			Challenge: challengeB64,
			PubKeyCredParams: []PasskeyCredParam{
				{Type: "public-key", Alg: COSEAlgES256},
				{Type: "public-key", Alg: COSEAlgEdDSA},
				{Type: "public-key", Alg: COSEAlgRS256},
			},
			Timeout:     60000,
			Attestation: "none",
			AuthenticatorSelection: PasskeyAuthenticatorSelection{
				ResidentKey:        "required",
				RequireResidentKey: true,
				UserVerification:   "preferred",
			},
			ExcludeCredentials: exclude,
		},
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAuthPasskeyRegisterFinish(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req struct {
		ChallengeID string `json:"challengeId"`
		Name        string `json:"name"`
		Credential  struct {
			ID         string   `json:"id"`
			RawID      string   `json:"rawId"`
			Type       string   `json:"type"`
			Transports []string `json:"transports"`
			Response   struct {
				ClientDataJSON    string   `json:"clientDataJSON"`
				AttestationObject string   `json:"attestationObject"`
				Transports        []string `json:"transports"`
			} `json:"response"`
		} `json:"credential"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	now := time.Now().UTC()
	ch, err := s.webauthn.Consume(req.ChallengeID, webAuthnCeremonyRegister, now)
	if err != nil {
		writeError(w, http.StatusBadRequest, "通行密钥注册挑战已失效或已使用，请重试")
		return
	}
	if ch.UserID != user.ID {
		writeError(w, http.StatusForbidden, "WebAuthn challenge user mismatch")
		return
	}

	name, err := normalizePasskeyName(req.Name, ch.SuggestedName)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	pubURL := s.getSettings().PublicServerURL
	verified, err := verifyRegistrationCeremony(
		ch,
		req.Credential.ID,
		req.Credential.RawID,
		req.Credential.Type,
		req.Credential.Response.ClientDataJSON,
		req.Credential.Response.AttestationObject,
		r,
		pubURL,
		s.cfg.AllowedOrigins...,
	)
	if err != nil {
		if errors.Is(err, errWebAuthnOriginNotAllowed) {
			writeError(w, http.StatusForbidden, err.Error())
			return
		}
		writeError(w, http.StatusBadRequest, fmt.Sprintf("通行密钥验证失败: %v", err))
		return
	}

	var dup PasskeyCredentialModel
	if err := s.db.Where("credential_id = ?", verified.CredentialID).First(&dup).Error; err == nil {
		writeError(w, http.StatusConflict, "该通行密钥已绑定，请勿重复注册")
		return
	}

	rawTransports := req.Credential.Response.Transports
	if len(rawTransports) == 0 {
		rawTransports = req.Credential.Transports
	}
	transports := sanitizeTransports(rawTransports)

	rec := PasskeyCredentialModel{
		ID:             uuid.NewString(),
		UserID:         user.ID,
		CredentialID:   verified.CredentialID,
		Name:           name,
		Algorithm:      verified.Algorithm,
		PublicKeyB64:   verified.PublicKeyB64,
		SignCount:      verified.SignCount,
		AAGUID:         verified.AAGUID,
		BackupEligible: verified.BackupEligible,
		BackupState:    verified.BackupState,
		CreatedAt:      now,
		UpdatedAt:      now,
	}
	rec.SetTransports(transports)

	if err := s.db.Create(&rec).Error; err != nil {
		writeError(w, http.StatusConflict, "保存通行密钥失败，可能已被绑定")
		return
	}

	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			user.ID,
			"",
			"账号安全中心",
			"已绑定新的通行密钥（Passkey）",
			fmt.Sprintf("账号 @%s 新增通行密钥「%s」（来源 %s）。", user.Username, rec.Name, s.clientIP(r)),
			now,
		)
	}

	writeJSON(w, http.StatusOK, rec.ToProto())
}

func (s *Server) handleAuthRenamePasskey(w http.ResponseWriter, r *http.Request, user *UserModel) {
	passkeyID := strings.TrimSpace(r.PathValue("id"))
	if passkeyID == "" {
		writeError(w, http.StatusBadRequest, "missing passkey id")
		return
	}

	var req struct {
		Name string `json:"name"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	trimmed := strings.TrimSpace(req.Name)
	if trimmed == "" {
		writeError(w, http.StatusBadRequest, "通行密钥名称不能为空")
		return
	}
	name, err := normalizePasskeyName(trimmed, "")
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	var rec PasskeyCredentialModel
	if err := s.db.Where("id = ? AND user_id = ?", passkeyID, user.ID).First(&rec).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "passkey not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}

	rec.Name = name
	rec.UpdatedAt = time.Now().UTC()
	if err := s.db.Save(&rec).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update passkey")
		return
	}
	writeJSON(w, http.StatusOK, rec.ToProto())
}

func (s *Server) handleAuthDeletePasskey(w http.ResponseWriter, r *http.Request, user *UserModel) {
	passkeyID := strings.TrimSpace(r.PathValue("id"))
	if passkeyID == "" {
		writeError(w, http.StatusBadRequest, "missing passkey id")
		return
	}

	var rec PasskeyCredentialModel
	if err := s.db.Where("id = ? AND user_id = ?", passkeyID, user.ID).First(&rec).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusNotFound, "passkey not found")
			return
		}
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}

	if err := s.db.Delete(&rec).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to delete passkey")
		return
	}

	now := time.Now().UTC()
	if s.alerts != nil {
		s.alerts.EmitSecurityEvent(
			user.ID,
			"",
			"账号安全中心",
			"通行密钥（Passkey）已移除",
			fmt.Sprintf("账号 @%s 已移除通行密钥「%s」（来源 %s）。", user.Username, rec.Name, s.clientIP(r)),
			now,
		)
	}

	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAuthPasskeyLoginBegin(w http.ResponseWriter, r *http.Request) {
	now := time.Now().UTC()
	clientIP := s.clientIP(r)

	var req struct {
		Username string `json:"username"`
	}
	if err := decodeOptionalJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	username := strings.TrimSpace(req.Username)

	if s.authLimiter != nil && !s.authLimiter.CheckLoginAllowed(clientIP, username, now) {
		writeError(w, http.StatusTooManyRequests, "登录尝试过于频繁，已触发防爆破保护，请 5 分钟后再试")
		return
	}
	if s.webauthn != nil && !s.webauthn.AllowBegin(clientIP, now) {
		writeError(w, http.StatusTooManyRequests, "通行密钥请求过于频繁，请稍后再试")
		return
	}

	pubURL := s.getSettings().PublicServerURL
	rpID, err := deriveWebAuthnRPID(r, pubURL, s.cfg.AllowedOrigins...)
	if err != nil {
		writeError(w, http.StatusForbidden, "当前浏览器访问来源未被允许进行通行密钥登录")
		return
	}

	scopedUserID := ""
	var allowCreds []PasskeyCredentialDescriptor
	if username != "" {
		var user UserModel
		if err := s.db.Where("username = ?", username).First(&user).Error; err == nil && !user.Disabled {
			var creds []PasskeyCredentialModel
			_ = s.db.Where("user_id = ?", user.ID).Order("created_at ASC").Find(&creds).Error
			if len(creds) > 0 {
				scopedUserID = user.ID
				allowCreds = make([]PasskeyCredentialDescriptor, 0, len(creds))
				for i := range creds {
					allowCreds = append(allowCreds, PasskeyCredentialDescriptor{
						Type:       "public-key",
						ID:         creds[i].CredentialID,
						Transports: creds[i].Transports(),
					})
				}
			}
		}
	}

	challengeID, challengeB64, err := s.webauthn.Issue(webAuthnCeremonyLogin, rpID, scopedUserID, "", now)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to create WebAuthn challenge")
		return
	}

	writeJSON(w, http.StatusOK, PasskeyLoginBeginResponse{
		ChallengeID: challengeID,
		PublicKey: PasskeyRequestPublicKeyOptions{
			Challenge:        challengeB64,
			RPID:             rpID,
			Timeout:          60000,
			UserVerification: "preferred",
			AllowCredentials: allowCreds,
		},
	})
}

func (s *Server) handleAuthPasskeyLoginFinish(w http.ResponseWriter, r *http.Request) {
	now := time.Now().UTC()
	clientIP := s.clientIP(r)

	if s.authLimiter != nil && !s.authLimiter.CheckLoginAllowed(clientIP, "", now) {
		writeError(w, http.StatusTooManyRequests, "登录尝试过于频繁，已触发防爆破保护，请 5 分钟后再试")
		return
	}

	var req struct {
		ChallengeID string `json:"challengeId"`
		Credential  struct {
			ID       string `json:"id"`
			RawID    string `json:"rawId"`
			Type     string `json:"type"`
			Response struct {
				ClientDataJSON    string `json:"clientDataJSON"`
				AuthenticatorData string `json:"authenticatorData"`
				Signature         string `json:"signature"`
				UserHandle        string `json:"userHandle"`
			} `json:"response"`
		} `json:"credential"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	ch, err := s.webauthn.Consume(req.ChallengeID, webAuthnCeremonyLogin, now)
	if err != nil {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, "", now)
		}
		writeError(w, http.StatusUnauthorized, "通行密钥登录挑战无效或已过期，请重试")
		return
	}

	if req.Credential.Type != "" && req.Credential.Type != "public-key" {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, "", now)
		}
		writeError(w, http.StatusBadRequest, "unsupported credential type")
		return
	}

	rawCredIDStr := strings.TrimSpace(req.Credential.RawID)
	if rawCredIDStr == "" {
		rawCredIDStr = strings.TrimSpace(req.Credential.ID)
	}
	rawCredIDBytes, err := decodeWebAuthnB64(rawCredIDStr)
	if err != nil || len(rawCredIDBytes) == 0 || len(rawCredIDBytes) > 1023 {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, "", now)
		}
		writeError(w, http.StatusUnauthorized, "invalid passkey credential id")
		return
	}
	if idStr := strings.TrimSpace(req.Credential.ID); idStr != "" && strings.TrimSpace(req.Credential.RawID) != "" {
		idBytes, derr := decodeWebAuthnB64(idStr)
		if derr != nil || string(idBytes) != string(rawCredIDBytes) {
			if s.authLimiter != nil {
				s.authLimiter.RecordLoginFailure(clientIP, "", now)
			}
			writeError(w, http.StatusUnauthorized, "credential id mismatch")
			return
		}
	}
	canonicalCredID := base64.RawURLEncoding.EncodeToString(rawCredIDBytes)

	var cred PasskeyCredentialModel
	if err := s.db.Where("credential_id = ?", canonicalCredID).First(&cred).Error; err != nil {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, "", now)
		}
		writeError(w, http.StatusUnauthorized, "未找到匹配的通行密钥，请先登录账号并在安全中心绑定")
		return
	}

	var user UserModel
	if err := s.db.First(&user, "id = ?", cred.UserID).Error; err != nil {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, "", now)
		}
		writeError(w, http.StatusUnauthorized, "account not found")
		return
	}

	if s.authLimiter != nil && !s.authLimiter.CheckLoginAllowed(clientIP, user.Username, now) {
		writeError(w, http.StatusTooManyRequests, "登录尝试过于频繁，已触发防爆破保护，请 5 分钟后再试")
		return
	}

	if ch.UserID != "" && ch.UserID != user.ID {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, user.Username, now)
		}
		writeError(w, http.StatusUnauthorized, "通行密钥与当前指定登录账号不匹配")
		return
	}

	if !matchesWebAuthnUserHandle(req.Credential.Response.UserHandle, user.ID) {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, user.Username, now)
		}
		writeError(w, http.StatusUnauthorized, "passkey userHandle mismatch")
		return
	}

	if user.Disabled {
		writeError(w, http.StatusForbidden, "account is disabled")
		return
	}

	pubURL := s.getSettings().PublicServerURL
	assertion, err := verifyAssertionCeremony(
		ch,
		cred.Algorithm,
		cred.PublicKeyB64,
		cred.SignCount,
		req.Credential.Response.ClientDataJSON,
		req.Credential.Response.AuthenticatorData,
		req.Credential.Response.Signature,
		r,
		pubURL,
		s.cfg.AllowedOrigins...,
	)
	if err != nil {
		if s.authLimiter != nil {
			s.authLimiter.RecordLoginFailure(clientIP, user.Username, now)
		}
		if errors.Is(err, errWebAuthnClonedCredential) && s.alerts != nil {
			s.alerts.EmitSecurityEvent(
				user.ID,
				"",
				"账号安全中心",
				"拦截疑似克隆的通行密钥登录",
				fmt.Sprintf("通行密钥「%s」签名计数器异常回退（来源 %s），登录已被拒绝。", cred.Name, clientIP),
				now,
			)
		}
		if errors.Is(err, errWebAuthnOriginNotAllowed) {
			writeError(w, http.StatusForbidden, err.Error())
			return
		}
		writeError(w, http.StatusUnauthorized, fmt.Sprintf("通行密钥签名校验失败: %v", err))
		return
	}

	_ = s.db.Model(&PasskeyCredentialModel{}).Where("id = ?", cred.ID).Updates(map[string]any{
		"sign_count":      assertion.NewSignCount,
		"backup_eligible": assertion.BackupEligible,
		"backup_state":    assertion.BackupState,
		"last_used_at":    &now,
		"last_used_ip":    clientIP,
		"updated_at":      now,
	}).Error

	if s.authLimiter != nil {
		s.authLimiter.ClearLoginFailures(clientIP, user.Username)
	}

	resp, err := s.issueAuthTokens(&user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to issue tokens")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
