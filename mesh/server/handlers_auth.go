package server

import (
	"errors"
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
		User:            user.ToProto(),
	}, nil
}

func (s *Server) handleAuthRegister(w http.ResponseWriter, r *http.Request) {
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
	if req.Password == "" {
		writeError(w, http.StatusBadRequest, "password is required")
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

		now := time.Now().UTC()
		createdUser = UserModel{
			ID:           uuid.NewString(),
			Username:     username,
			PasswordHash: pwHash,
			Role:         role,
			Disabled:     false,
			MaxNodes:     settings.DefaultMaxNodes,
			RelayKbpsCap: settings.DefaultRelayKbpsCap,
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

	var user UserModel
	if err := s.db.Where("username = ?", username).First(&user).Error; err != nil {
		writeError(w, http.StatusUnauthorized, "invalid username or password")
		return
	}

	ok, err := VerifyPassword(req.Password, user.PasswordHash)
	if err != nil || !ok {
		writeError(w, http.StatusUnauthorized, "invalid username or password")
		return
	}
	if user.Disabled {
		writeError(w, http.StatusForbidden, "account is disabled")
		return
	}

	resp, err := s.issueAuthTokens(&user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to issue tokens")
		return
	}
	writeJSON(w, http.StatusOK, resp)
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
	writeJSON(w, http.StatusOK, user.ToProto())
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
	if req.NewPassword == "" {
		writeError(w, http.StatusBadRequest, "newPassword is required")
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

	if err := s.db.Model(&UserModel{}).Where("id = ?", user.ID).Updates(map[string]any{
		"password_hash": newHash,
		"updated_at":    time.Now().UTC(),
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update password")
		return
	}

	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
