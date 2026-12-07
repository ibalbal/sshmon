package server

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"gorm.io/gorm"

	"sshmon/mesh/aiops"
	"sshmon/mesh/proto"
)

// Server encapsulates the SSH Mon Mesh Control Plane, Signaling Hub, Dual-Port STUN, and Relay.
type Server struct {
	cfg           Config
	db            *gorm.DB
	readDB        *gorm.DB
	serverPubKey  ed25519.PublicKey
	serverPrivKey ed25519.PrivateKey
	serverPubB64  string

	signal            *SignalHub
	relay             *RelayHub
	udpRelay          *UDPRelayServer
	extraRelaysMu     sync.Mutex
	extraRelays       []*UDPRelayServer
	regionsMu         sync.RWMutex
	relayRegions      []proto.RelayRegion
	stun              *STUNServer
	snapshots         *SnapshotPool
	alerts            *AlertEngine
	apns              *APNsNotifier
	outbox            *NotificationOutboxDispatcher
	license           *LicenseVerifier
	authLimiter       *AuthRateLimiter
	webauthn          *WebAuthnChallengeStore
	webhookReplay     *aiops.WebhookReplayGuard
	webhookTriggersMu sync.Mutex
	webhookTriggers   map[string]*aiops.TriggerEngine
	trustedProxies    []netip.Prefix

	clockMu sync.RWMutex
	nowFn   func() time.Time

	httpHandler http.Handler
	httpServer  *http.Server
	httpLn      net.Listener

	redeemMu       sync.Mutex
	registerNodeMu sync.Mutex
}

// New initializes the database, persistent Ed25519 signing key, Dual-Port STUN listeners,
// Signaling Hub, Relay Hub, and HTTP router.
func New(cfg Config) (*Server, error) {
	db, readDB, err := OpenDBPools(cfg.DBDriver, cfg.DBDSN)
	if err != nil {
		return nil, err
	}
	closePools := func() {
		if readDB != nil && readDB != db {
			closeGormDB(readDB)
		}
		closeGormDB(db)
	}

	pub, priv, err := loadOrCreateServerKey(db)
	if err != nil {
		closePools()
		return nil, err
	}

	settings, err := ensureDefaultSettings(db, cfg)
	if err != nil {
		closePools()
		return nil, err
	}

	if err := seedBootstrapAdmin(db, cfg.AdminUser, cfg.AdminPass, settings); err != nil {
		closePools()
		return nil, fmt.Errorf("seed bootstrap admin: %w", err)
	}

	stunSrv, err := StartDualSTUN("", cfg.STUNPort1, cfg.STUNPort2)
	if err != nil {
		closePools()
		return nil, err
	}

	// Update settings with actual bound STUN ports when configured explicitly or ephemeral.
	if stunSrv.Port1() > 0 && cfg.STUNPort1 > 0 && settings.STUNPort1 != stunSrv.Port1() {
		settings.STUNPort1 = stunSrv.Port1()
		_ = db.Save(settings).Error
	}
	if stunSrv.Port2() > 0 && cfg.STUNPort2 > 0 && settings.STUNPort2 != stunSrv.Port2() {
		settings.STUNPort2 = stunSrv.Port2()
		_ = db.Save(settings).Error
	}

	s := &Server{
		cfg:             cfg,
		db:              db,
		readDB:          readDB,
		serverPubKey:    pub,
		serverPrivKey:   priv,
		serverPubB64:    base64.StdEncoding.EncodeToString(pub),
		stun:            stunSrv,
		snapshots:       NewSnapshotPool(),
		alerts:          NewAlertEngine(db, true),
		license:         NewLicenseVerifier(cfg.LicenseKey, cfg.LicensePublicKey),
		authLimiter:     newAuthRateLimiter(),
		webauthn:        NewWebAuthnChallengeStore(),
		webhookReplay:   aiops.NewWebhookReplayGuard(24*time.Hour, aiops.DefaultWebhookMaxSkew),
		webhookTriggers: make(map[string]*aiops.TriggerEngine),
		trustedProxies:  parseTrustedProxies(cfg.TrustedProxies),
		relayRegions:    sanitizeRelayRegions(cfg.RelayRegions),
		nowFn:           func() time.Time { return time.Now().UTC() },
	}
	s.apns = NewAPNsNotifier(s)
	s.outbox = NewNotificationOutboxDispatcher(db, s.apns.SendOutboxRecord)
	s.outbox.SetShouldAutoDispatch(s.apns.IsConfigured)
	s.outbox.Start()
	s.alerts.RegisterNotifier(s.apns)
	s.signal = newSignalHub(s)
	s.relay = newRelayHub(s)
	if udpRelay, uerr := StartUDPRelay(s, "", cfg.UDPRelayPort); uerr == nil {
		s.udpRelay = udpRelay
	} else {
		s.outbox.Close()
		s.alerts.Close()
		_ = stunSrv.Close()
		closePools()
		return nil, uerr
	}
	s.httpHandler = s.buildHandler()
	return s, nil
}

func (s *Server) readerDB() *gorm.DB {
	if s != nil && s.readDB != nil {
		return s.readDB
	}
	if s == nil {
		return nil
	}
	return s.db
}

func (s *Server) nowUTC() time.Time {
	s.clockMu.RLock()
	fn := s.nowFn
	s.clockMu.RUnlock()
	if fn != nil {
		return fn().UTC()
	}
	return time.Now().UTC()
}

// SetClockForTest overrides the clock used by inbox expiry and approval signature skew checks.
func (s *Server) SetClockForTest(fn func() time.Time) {
	s.clockMu.Lock()
	if fn != nil {
		s.nowFn = fn
	} else {
		s.nowFn = func() time.Time { return time.Now().UTC() }
	}
	s.clockMu.Unlock()
}

func (s *Server) webhookTriggerForUser(userID string) *aiops.TriggerEngine {
	if s == nil {
		return nil
	}
	key := strings.TrimSpace(userID)
	s.webhookTriggersMu.Lock()
	defer s.webhookTriggersMu.Unlock()
	if s.webhookTriggers == nil {
		s.webhookTriggers = make(map[string]*aiops.TriggerEngine)
	}
	if eng, ok := s.webhookTriggers[key]; ok {
		return eng
	}
	const maxWebhookTriggerTenants = 4096
	if len(s.webhookTriggers) >= maxWebhookTriggerTenants {
		for k := range s.webhookTriggers {
			if k != "" {
				delete(s.webhookTriggers, k)
				break
			}
		}
	}
	eng := aiops.NewTriggerEngine(aiops.DefaultTriageCooldown, aiops.MaxDailyBudgetCap)
	eng.SetClockForTest(s.nowUTC)
	s.webhookTriggers[key] = eng
	return eng
}

func (s *Server) removeWebhookTriggerUser(userID string) {
	if s == nil || strings.TrimSpace(userID) == "" {
		return
	}
	s.webhookTriggersMu.Lock()
	delete(s.webhookTriggers, strings.TrimSpace(userID))
	s.webhookTriggersMu.Unlock()
}

// Outbox returns the persistent notification outbox dispatcher.
func (s *Server) Outbox() *NotificationOutboxDispatcher {
	return s.outbox
}

// LicenseVerifier returns the offline Ed25519 license verifier.
func (s *Server) LicenseVerifier() *LicenseVerifier {
	return s.license
}

// SnapshotPool returns the in-memory multi-host snapshot store.
func (s *Server) SnapshotPool() *SnapshotPool {
	return s.snapshots
}

// AlertEngine returns the 7x24 alert evaluator & notifier engine.
func (s *Server) AlertEngine() *AlertEngine {
	return s.alerts
}

// APNsNotifier returns the built-in official APNs HTTP/2 notifier.
func (s *Server) APNsNotifier() *APNsNotifier {
	return s.apns
}

func (s *Server) clientIP(r *http.Request) string {
	return extractClientIP(r, s.trustedProxies)
}

func (s *Server) userToProto(u *UserModel) proto.UserInfo {
	info := u.ToProto()
	if s.db != nil && u.ID != "" {
		var cnt int64
		_ = s.db.Model(&PasskeyCredentialModel{}).Where("user_id = ?", u.ID).Count(&cnt).Error
		info.PasskeyCount = int(cnt)
	}
	return info
}

// Handler returns the root http.Handler (useful for httptest.Server or custom listeners).
func (s *Server) Handler() http.Handler {
	return s.httpHandler
}

// ServerPublicKey returns the server's persistent Ed25519 public key used to verify GrantTickets.
func (s *Server) ServerPublicKey() ed25519.PublicKey {
	return s.serverPubKey
}

// STUNPort1 returns the first active UDP STUN port.
func (s *Server) STUNPort1() int {
	if s.stun == nil {
		return 0
	}
	return s.stun.Port1()
}

// STUNPort2 returns the second active UDP STUN port.
func (s *Server) STUNPort2() int {
	if s.stun == nil {
		return 0
	}
	return s.stun.Port2()
}

// UDPRelayPort returns the active stateless UDP Relay port (0 if disabled).
func (s *Server) UDPRelayPort() int {
	if s.udpRelay == nil {
		return 0
	}
	return s.udpRelay.Port()
}

// EffectiveRelayRegions returns the ordered list of multi-region SMUR/WSS relay endpoints advertised to nodes.
func (s *Server) EffectiveRelayRegions() []proto.RelayRegion {
	s.regionsMu.RLock()
	configured := append([]proto.RelayRegion(nil), s.relayRegions...)
	s.regionsMu.RUnlock()

	primaryPort := s.UDPRelayPort()
	primaryID := strings.TrimSpace(s.cfg.RelayRegionID)
	if primaryID == "" {
		primaryID = "default"
	}
	primaryName := strings.TrimSpace(s.cfg.RelayRegionName)
	if primaryName == "" {
		primaryName = "Primary"
	}

	var out []proto.RelayRegion
	seen := make(map[string]struct{}, len(configured)+1)
	if primaryPort > 0 {
		out = append(out, proto.RelayRegion{
			ID:           primaryID,
			Name:         primaryName,
			UDPRelayPort: primaryPort,
		})
		seen[primaryID] = struct{}{}
	}
	for _, r := range configured {
		if _, dup := seen[r.ID]; dup {
			continue
		}
		seen[r.ID] = struct{}{}
		out = append(out, r)
	}
	return out
}

// SetRelayRegions dynamically updates the advertised regional relay directory.
func (s *Server) SetRelayRegions(regions []proto.RelayRegion) {
	clean := sanitizeRelayRegions(regions)
	s.regionsMu.Lock()
	s.relayRegions = clean
	s.regionsMu.Unlock()
}

// StartExtraRegionalUDPRelay starts an additional in-process regional SMUR UDP relay sharing this server's
// HMAC key and registers it in EffectiveRelayRegions (useful for multi-IP/multi-region edge deployments and tests).
func (s *Server) StartExtraRegionalUDPRelay(regionID, regionName, listenIP, advertiseHost string, port int) (*UDPRelayServer, error) {
	regionID = strings.TrimSpace(regionID)
	if regionID == "" {
		return nil, errors.New("regionID is required")
	}
	rel, err := StartUDPRelayWithKey(s, s.serverPrivKey[:32], listenIP, port)
	if err != nil {
		return nil, err
	}
	s.extraRelaysMu.Lock()
	s.extraRelays = append(s.extraRelays, rel)
	s.extraRelaysMu.Unlock()

	if strings.TrimSpace(advertiseHost) == "" {
		advertiseHost = listenIP
	}
	if strings.TrimSpace(regionName) == "" {
		regionName = regionID
	}
	s.regionsMu.Lock()
	filtered := make([]proto.RelayRegion, 0, len(s.relayRegions)+1)
	for _, r := range s.relayRegions {
		if r.ID != regionID {
			filtered = append(filtered, r)
		}
	}
	filtered = append(filtered, proto.RelayRegion{
		ID:           regionID,
		Name:         strings.TrimSpace(regionName),
		Host:         strings.Trim(strings.TrimSpace(advertiseHost), "[]"),
		UDPRelayPort: rel.Port(),
	})
	s.relayRegions = filtered
	s.regionsMu.Unlock()
	return rel, nil
}

// IssueUDPRelayToken issues a 2-hour HMAC-SHA256 SMUR token valid across all regional UDPRelayServers sharing serverPrivKey.
func (s *Server) IssueUDPRelayToken(nodeID string, now time.Time) string {
	if s == nil || nodeID == "" {
		return ""
	}
	if s.udpRelay != nil {
		return s.udpRelay.IssueToken(nodeID, now)
	}
	if len(s.serverPrivKey) < 32 {
		return ""
	}
	tmp := &UDPRelayServer{hmacKey: s.serverPrivKey[:32]}
	return tmp.IssueToken(nodeID, now)
}

// ListenAndServe starts the HTTP (or HTTPS if TLS cert/key configured) listener and blocks until closed.
func (s *Server) ListenAndServe() error {
	ln, err := net.Listen("tcp", s.cfg.ListenAddr)
	if err != nil {
		return fmt.Errorf("listen %s: %w", s.cfg.ListenAddr, err)
	}
	s.httpLn = ln
	s.httpServer = &http.Server{
		Handler:           s.httpHandler,
		ReadHeaderTimeout: 10 * time.Second,
	}
	if s.cfg.TLSCertFile != "" && s.cfg.TLSKeyFile != "" {
		err = s.httpServer.ServeTLS(ln, s.cfg.TLSCertFile, s.cfg.TLSKeyFile)
	} else {
		err = s.httpServer.Serve(ln)
	}
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// Addr returns the bound TCP listener address if ListenAndServe was started.
func (s *Server) Addr() string {
	if s.httpLn != nil {
		return s.httpLn.Addr().String()
	}
	return s.cfg.ListenAddr
}

// Shutdown gracefully closes HTTP, WebSocket hubs, STUN sockets, and database connections.
func (s *Server) Shutdown(ctx context.Context) error {
	if s.signal != nil {
		s.signal.CloseAll()
	}
	if s.relay != nil {
		s.relay.CloseAll()
	}
	if s.udpRelay != nil {
		_ = s.udpRelay.Close()
	}
	s.extraRelaysMu.Lock()
	extras := s.extraRelays
	s.extraRelays = nil
	s.extraRelaysMu.Unlock()
	for _, rel := range extras {
		_ = rel.Close()
	}
	if s.stun != nil {
		_ = s.stun.Close()
	}
	if s.httpServer != nil {
		_ = s.httpServer.Shutdown(ctx)
	}
	if s.outbox != nil {
		s.outbox.Close()
	}
	if s.alerts != nil {
		s.alerts.Close()
	}
	if s.readDB != nil && s.readDB != s.db {
		readSQL, rerr := s.readDB.DB()
		var writeSQL any
		if s.db != nil {
			if ws, werr := s.db.DB(); werr == nil {
				writeSQL = ws
			}
		}
		if rerr == nil && readSQL != nil && any(readSQL) != writeSQL {
			_ = readSQL.Close()
		}
	}
	if s.db != nil {
		if sqlDB, err := s.db.DB(); err == nil {
			_ = sqlDB.Close()
		}
	}
	return nil
}

// Close immediately shuts down all background resources.
func (s *Server) Close() error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return s.Shutdown(ctx)
}

func (s *Server) buildHandler() http.Handler {
	mux := http.NewServeMux()

	// Health probe
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	})

	// 2.2 Public & Account Auth Endpoints
	mux.HandleFunc("POST /api/v1/auth/register", s.handleAuthRegister)
	mux.HandleFunc("POST /api/v1/auth/login", s.handleAuthLogin)
	mux.HandleFunc("POST /api/v1/auth/logout", s.handleAuthLogout)
	mux.HandleFunc("POST /api/v1/auth/refresh", s.handleAuthRefresh)
	mux.HandleFunc("GET /api/v1/auth/me", s.withAuth(s.handleAuthMe))
	mux.HandleFunc("POST /api/v1/auth/password", s.withAuth(s.handleAuthPassword))
	mux.HandleFunc("POST /api/v1/auth/totp/setup", s.withAuth(s.handleAuthTOTPSetup))
	mux.HandleFunc("POST /api/v1/auth/totp/enable", s.withAuth(s.handleAuthTOTPEnable))
	mux.HandleFunc("POST /api/v1/auth/totp/disable", s.withAuth(s.handleAuthTOTPDisable))
	mux.HandleFunc("PUT /api/v1/auth/security", s.withAuth(s.handleAuthUpdateSecurity))
	mux.HandleFunc("GET /api/v1/auth/passkeys", s.withAuth(s.handleAuthListPasskeys))
	mux.HandleFunc("POST /api/v1/auth/passkeys/register/begin", s.withAuth(s.handleAuthPasskeyRegisterBegin))
	mux.HandleFunc("POST /api/v1/auth/passkeys/register/finish", s.withAuth(s.handleAuthPasskeyRegisterFinish))
	mux.HandleFunc("PATCH /api/v1/auth/passkeys/{id}", s.withAuth(s.handleAuthRenamePasskey))
	mux.HandleFunc("DELETE /api/v1/auth/passkeys/{id}", s.withAuth(s.handleAuthDeletePasskey))
	mux.HandleFunc("POST /api/v1/auth/passkeys/login/begin", s.handleAuthPasskeyLoginBegin)
	mux.HandleFunc("POST /api/v1/auth/passkeys/login/finish", s.handleAuthPasskeyLoginFinish)

	// 2.3 User & Node Endpoints
	mux.HandleFunc("GET /api/v1/nodes", s.withAuth(s.handleListNodes))
	mux.HandleFunc("POST /api/v1/nodes/register", s.withAuth(s.handleRegisterNode))
	mux.HandleFunc("POST /api/v1/nodes/{id}/approve", s.withAuth(s.handleApproveNode))
	mux.HandleFunc("PUT /api/v1/nodes/{id}/policy", s.withAuth(s.handleUpdateNodePolicy))
	mux.HandleFunc("PUT /api/v1/nodes/{id}", s.withAuth(s.handleUpdateNode))
	mux.HandleFunc("DELETE /api/v1/nodes/{id}", s.withAuth(s.handleDeleteNode))

	// 2.4 Share Codes & Grants Endpoints
	mux.HandleFunc("GET /api/v1/shares", s.withAuth(s.handleListShares))
	mux.HandleFunc("POST /api/v1/shares", s.withAuth(s.handleCreateShare))
	mux.HandleFunc("POST /api/v1/shares/redeem", s.withAuth(s.handleRedeemShare))
	mux.HandleFunc("POST /api/v1/shares/{id}/revoke", s.withAuth(s.handleRevokeShare))
	mux.HandleFunc("POST /api/v1/grants/{id}/revoke", s.withAuth(s.handleRevokeGrant))

	// Cross-Device Multi-Host Snapshots, Watch Scoped Token & 7x24 Alerts / APNs Endpoints
	mux.HandleFunc("GET /v1/snapshots", s.handleGetSnapshots)
	mux.HandleFunc("GET /api/v1/watch/snapshots", s.handleGetSnapshots)
	mux.HandleFunc("POST /api/v1/snapshots/report", s.withAuth(s.handleReportSnapshots))
	mux.HandleFunc("POST /api/v1/watch/token", s.withAuth(s.handleCreateWatchToken))
	mux.HandleFunc("DELETE /api/v1/watch/token", s.withAuth(s.handleDeleteWatchToken))
	mux.HandleFunc("POST /api/v1/devices/push-token", s.withAuth(s.handleRegisterPushToken))
	mux.HandleFunc("DELETE /api/v1/devices/push-token", s.withAuth(s.handleDeletePushToken))
	mux.HandleFunc("GET /api/v1/alerts/rules", s.withAuth(s.handleGetAlertRules))
	mux.HandleFunc("PUT /api/v1/alerts/rules", s.withAuth(s.handlePutAlertRules))
	mux.HandleFunc("GET /api/v1/alerts/events", s.withAuth(s.handleGetAlertEvents))

	// Cross-Device Task / Approval Event Inbox & Node Command Delivery Endpoints
	mux.HandleFunc("GET /api/v1/workspaces", s.withAuth(s.handleListWorkspaces))
	mux.HandleFunc("POST /api/v1/workspaces/sync", s.withAuth(s.handleSyncWorkspace))
	mux.HandleFunc("POST /api/v1/events/ingest", s.withAuth(s.handleIngestEvent))
	mux.HandleFunc("GET /api/v1/inbox/pending", s.withAuth(s.handleGetInboxPending))
	mux.HandleFunc("POST /api/v1/approvals/{id}/decide", s.withAuth(s.handleDecideApproval))
	mux.HandleFunc("GET /api/v1/nodes/{id}/inbox", s.withAuth(s.handleGetNodeInbox))
	mux.HandleFunc("POST /api/v1/nodes/{id}/inbox/{cmdId}/ack", s.withAuth(s.handleAckNodeInboxCommand))

	// Cross-Device TerminalSnippetStore LWW Sync Endpoints
	mux.HandleFunc("GET /api/v1/snippets", s.withAuth(s.handleGetSnippets))
	mux.HandleFunc("PUT /api/v1/snippets/sync", s.withAuth(s.handleSyncSnippets))

	// M4 DecisionGate Ed25519 Signed Resolution & Inbound HMAC Webhook Triggers
	mux.HandleFunc("POST /api/v1/gates", s.withAuth(s.handleCreateGate))
	mux.HandleFunc("GET /api/v1/gates/pending", s.withAuth(s.handleGetPendingGates))
	mux.HandleFunc("POST /api/v1/gates/{id}/decide", s.withAuth(s.handleDecideGate))
	mux.HandleFunc("PUT /api/v1/webhooks/{provider}/secret", s.withAuth(s.handlePutWebhookSecret))
	mux.HandleFunc("POST /api/v1/webhooks/{provider}", s.handleInboundWebhook)

	// M5 Team Governance (RBAC, SHA-256 Hash-Chained Audit Log, Collab Shares, Connectors, Multi-Region Relays)
	mux.HandleFunc("GET /api/v1/teams", s.withAuth(s.handleListTeams))
	mux.HandleFunc("POST /api/v1/teams", s.withAuth(s.handleCreateTeam))
	mux.HandleFunc("GET /api/v1/teams/{id}/members", s.withAuth(s.handleListTeamMembers))
	mux.HandleFunc("POST /api/v1/teams/{id}/members", s.withAuth(s.handleAddTeamMember))
	mux.HandleFunc("PATCH /api/v1/teams/{id}/members/{memberId}", s.withAuth(s.handlePatchTeamMember))
	mux.HandleFunc("DELETE /api/v1/teams/{id}/members/{memberId}", s.withAuth(s.handleDeleteTeamMember))
	mux.HandleFunc("GET /api/v1/teams/{id}/audit", s.withAuth(s.handleListTeamAudit))
	mux.HandleFunc("GET /api/v1/teams/{id}/audit/verify", s.withAuth(s.handleVerifyTeamAudit))
	mux.HandleFunc("GET /api/v1/teams/{id}/audit/export", s.withAuth(s.handleExportTeamAudit))
	mux.HandleFunc("GET /api/v1/shares/{id}/collab", s.withAuth(s.handleGetShareCollab))
	mux.HandleFunc("PUT /api/v1/shares/{id}/collab", s.withAuth(s.handlePutShareCollab))
	mux.HandleFunc("GET /api/v1/teams/{id}/connectors", s.withAuth(s.handleListTeamConnectors))
	mux.HandleFunc("PUT /api/v1/teams/{id}/connectors/{provider}/secret", s.withAuth(s.handlePutTeamConnectorSecret))
	mux.HandleFunc("POST /api/v1/connectors/slack/events/{teamId}", s.handleSlackConnectorEvents)
	mux.HandleFunc("POST /api/v1/connectors/linear/webhook/{teamId}", s.handleLinearConnectorWebhook)
	mux.HandleFunc("GET /api/v1/relays/recommended", s.withAuth(s.handleListRecommendedRelays))
	mux.HandleFunc("GET /api/v1/admin/relays", s.withAdmin(s.handleAdminListRelays))
	mux.HandleFunc("POST /api/v1/admin/relays", s.withAdmin(s.handleAdminCreateRelay))
	mux.HandleFunc("DELETE /api/v1/admin/relays/{id}", s.withAdmin(s.handleAdminDeleteRelay))

	// Offline Ed25519 License Status (Admin-Only, N5)
	mux.HandleFunc("GET /api/v1/license/status", s.withAdmin(s.handleGetLicenseStatus))

	// 2.5 Admin-Only Endpoints
	mux.HandleFunc("GET /api/v1/admin/stats", s.withAdmin(s.handleAdminStats))
	mux.HandleFunc("GET /api/v1/admin/users", s.withAdmin(s.handleAdminListUsers))
	mux.HandleFunc("POST /api/v1/admin/users", s.withAdmin(s.handleAdminCreateUser))
	mux.HandleFunc("PATCH /api/v1/admin/users/{id}", s.withAdmin(s.handleAdminPatchUser))
	mux.HandleFunc("POST /api/v1/admin/users/{id}/reset-totp", s.withAdmin(s.handleAdminResetUserTOTP))
	mux.HandleFunc("DELETE /api/v1/admin/users/{id}", s.withAdmin(s.handleAdminDeleteUser))
	mux.HandleFunc("GET /api/v1/admin/nodes", s.withAdmin(s.handleAdminListNodes))
	mux.HandleFunc("DELETE /api/v1/admin/nodes/{id}", s.withAdmin(s.handleAdminDeleteNode))
	mux.HandleFunc("GET /api/v1/admin/shares", s.withAdmin(s.handleAdminListShares))
	mux.HandleFunc("POST /api/v1/admin/shares/{id}/revoke", s.withAdmin(s.handleAdminRevokeShare))
	mux.HandleFunc("GET /api/v1/admin/settings", s.withAdmin(s.handleAdminGetSettings))
	mux.HandleFunc("PUT /api/v1/admin/settings", s.withAdmin(s.handleAdminPutSettings))

	// JSON 404 fallback for any unknown /api/ route
	mux.HandleFunc("/api/", func(w http.ResponseWriter, r *http.Request) {
		writeError(w, http.StatusNotFound, "api endpoint not found")
	})

	// 2.6 Signaling WebSocket & 2.8 Zero-Knowledge Encrypted Relay
	mux.HandleFunc("GET /ws/signal", s.signal.ServeWS)
	mux.HandleFunc("GET /relay", s.relay.ServeWS)

	// Optional SPA static file server
	if strings.TrimSpace(s.cfg.StaticDir) != "" {
		staticRoot := filepath.Clean(s.cfg.StaticDir)
		fileServer := http.FileServer(http.Dir(staticRoot))
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			rel := filepath.Clean(strings.TrimPrefix(r.URL.Path, "/"))
			if rel != "." && !strings.HasPrefix(rel, "..") {
				full := filepath.Join(staticRoot, rel)
				if info, err := os.Stat(full); err == nil && !info.IsDir() {
					fileServer.ServeHTTP(w, r)
					return
				}
			}
			indexFile := filepath.Join(staticRoot, "index.html")
			if _, err := os.Stat(indexFile); err == nil {
				http.ServeFile(w, r, indexFile)
				return
			}
			http.NotFound(w, r)
		})
	}

	return s.securityMiddleware(mux)
}

func (s *Server) securityMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
		}

		origin := strings.TrimSpace(r.Header.Get("Origin"))
		if origin != "" {
			if IsAllowedBrowserOrigin(r, s.getSettings().PublicServerURL, s.cfg.AllowedOrigins...) {
				w.Header().Set("Access-Control-Allow-Origin", origin)
				w.Header().Set("Vary", "Origin")
				w.Header().Set("Access-Control-Allow-Credentials", "true")
				w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
				w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Accept")
			} else if r.Method == http.MethodOptions {
				writeError(w, http.StatusForbidden, "origin not allowed")
				return
			}
		}

		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

type authedHandler func(w http.ResponseWriter, r *http.Request, user *UserModel)

func (s *Server) authenticateRequest(r *http.Request) (*UserModel, error) {
	tokenStr := ""
	authHdr := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(authHdr) > 7 && strings.EqualFold(authHdr[:7], "Bearer ") {
		tokenStr = strings.TrimSpace(authHdr[7:])
	}
	if tokenStr == "" {
		tokenStr = strings.TrimSpace(r.URL.Query().Get("token"))
	}
	if tokenStr == "" {
		return nil, errors.New("missing authorization token")
	}

	claims, err := verifyAccessToken(tokenStr, s.serverPubKey)
	if err != nil {
		return nil, errors.New("invalid or expired access token")
	}

	var user UserModel
	if err := s.db.First(&user, "id = ?", claims.Subject).Error; err != nil {
		return nil, errors.New("account no longer exists")
	}
	if user.Disabled {
		return nil, errors.New("account is disabled")
	}
	if effectiveTokenVersion(claims.TokenVersion) != effectiveTokenVersion(user.TokenVersion) {
		return nil, errors.New("access token has been revoked")
	}
	return &user, nil
}

func (s *Server) withAuth(fn authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		user, err := s.authenticateRequest(r)
		if err != nil {
			writeError(w, http.StatusUnauthorized, err.Error())
			return
		}
		fn(w, r, user)
	}
}

func (s *Server) withAdmin(fn authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		user, err := s.authenticateRequest(r)
		if err != nil {
			writeError(w, http.StatusUnauthorized, err.Error())
			return
		}
		if user.Role != proto.RoleAdmin {
			writeError(w, http.StatusForbidden, "admin role required")
			return
		}
		fn(w, r, user)
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func decodeJSONBody(r *http.Request, dst any) error {
	defer r.Body.Close()
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20))
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("invalid json request body: %w", err)
	}
	return nil
}

func (s *Server) getSettings() ServerSettingModel {
	var m ServerSettingModel
	if err := s.db.First(&m, "id = ?", 1).Error; err != nil {
		return ServerSettingModel{
			ID:                    1,
			AllowOpenRegistration: true,
			DefaultMaxNodes:       20,
			DefaultRelayKbpsCap:   4096,
			PublicServerURL:       s.cfg.PublicServerURL,
			STUNPort1:             s.STUNPort1(),
			STUNPort2:             s.STUNPort2(),
		}
	}
	if s.STUNPort1() > 0 && s.cfg.STUNPort1 == 0 {
		m.STUNPort1 = s.STUNPort1()
	}
	if s.STUNPort2() > 0 && s.cfg.STUNPort2 == 0 {
		m.STUNPort2 = s.STUNPort2()
	}
	return m
}

func (s *Server) resolvePublicServerURL(r *http.Request) string {
	st := s.getSettings()
	if strings.TrimSpace(st.PublicServerURL) != "" {
		return strings.TrimRight(strings.TrimSpace(st.PublicServerURL), "/")
	}
	if strings.TrimSpace(s.cfg.PublicServerURL) != "" {
		return strings.TrimRight(strings.TrimSpace(s.cfg.PublicServerURL), "/")
	}
	if r != nil && r.Host != "" {
		scheme := "http"
		if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
			scheme = "https"
		}
		return scheme + "://" + r.Host
	}
	return "http://localhost:8090"
}

func (s *Server) buildShareURL(code, publicURL string) string {
	return proto.BrandURLScheme + "://share/" + code + "?server=" + url.QueryEscape(publicURL)
}

func (s *Server) getUserNodePubKeys(userID string) []string {
	var nodes []NodeModel
	_ = s.db.Where("owner_user_id = ? AND pending_approval = ?", userID, false).Order("created_at ASC").Find(&nodes).Error
	pks := make([]string, 0, len(nodes))
	seen := make(map[string]struct{}, len(nodes))
	for _, n := range nodes {
		pk := strings.TrimSpace(n.PublicKey)
		if pk == "" {
			continue
		}
		if _, exists := seen[pk]; !exists {
			seen[pk] = struct{}{}
			pks = append(pks, pk)
		}
	}
	return pks
}

func (s *Server) effectiveGrantTicketTTL() time.Duration {
	ttl := s.cfg.GrantTicketTTL
	if ttl <= 0 {
		return proto.DefaultGrantTicketTTL
	}
	if ttl < time.Second {
		return time.Second
	}
	if ttl > proto.MaxGrantTicketTTL {
		return proto.MaxGrantTicketTTL
	}
	return ttl
}

func (s *Server) signGrantTicketForGrant(grant *ShareGrantModel, pubKeys []string, now time.Time) (string, error) {
	if grant == nil {
		return "", errors.New("grant is required")
	}
	if pubKeys == nil {
		pubKeys = []string{}
	}
	nowUTC := now.UTC()
	expTime := nowUTC.Add(s.effectiveGrantTicketTTL())
	if grant.ExpiresAt != nil {
		grantExp := grant.ExpiresAt.UTC()
		if !nowUTC.Before(grantExp) {
			return "", errors.New("grant has expired")
		}
		if grantExp.Before(expTime) {
			expTime = grantExp
		}
	}
	expUnix := expTime.Unix()
	if expUnix <= nowUTC.Unix() {
		return "", errors.New("grant has expired")
	}
	payload := proto.GrantTicketPayload{
		GrantID:            grant.ID,
		ShareCodeID:        grant.ShareCodeID,
		TargetNodeID:       grant.NodeID,
		OwnerUserID:        grant.OwnerUserID,
		GranteeUserID:      grant.GranteeUserID,
		AllowedPubKeys:     pubKeys,
		AllowHostMetrics:   grant.AllowHostMetrics,
		AllowHostPTY:       grant.AllowHostPTY,
		AllowHostSSH:       grant.AllowHostSSH,
		HostSSHPort:        grant.HostSSHPort,
		AllowLocalForwards: grant.AllowLocalForwards,
		LocalForwardPorts:  grant.LocalForwardPorts(),
		SubnetPolicy:       grant.SubnetPolicy(),
		MaxSessions:        grant.MaxSessions,
		IssuedAt:           nowUTC.Unix(),
		ExpiresAt:          expUnix,
	}
	return proto.SignGrantTicket(payload, s.serverPrivKey)
}

// checkNodePairAuth checks whether two nodes may exchange punch signaling and relay datagrams.
func (s *Server) checkNodePairAuth(nodeAID, nodeBID string, now time.Time) (bool, time.Time) {
	ok, until, _ := s.checkNodePairAuthWithHardLimit(nodeAID, nodeBID, now)
	return ok, until
}

// checkNodePairAuthWithHardLimit returns authorization status, soft cache expiry (<=30s),
// and any hard grant/share-code ExpiresAt boundary that async SWR grace must never cross.
func (s *Server) checkNodePairAuthWithHardLimit(nodeAID, nodeBID string, now time.Time) (bool, time.Time, time.Time) {
	if nodeAID == "" || nodeBID == "" || nodeAID == nodeBID {
		return false, time.Time{}, time.Time{}
	}
	var nodeA, nodeB NodeModel
	if err := s.db.First(&nodeA, "id = ?", nodeAID).Error; err != nil {
		return false, time.Time{}, time.Time{}
	}
	if err := s.db.First(&nodeB, "id = ?", nodeBID).Error; err != nil {
		return false, time.Time{}, time.Time{}
	}
	if nodeA.PendingApproval || nodeB.PendingApproval {
		return false, time.Time{}, time.Time{}
	}

	var ownerA UserModel
	if err := s.db.First(&ownerA, "id = ?", nodeA.OwnerUserID).Error; err != nil || ownerA.Disabled {
		return false, time.Time{}, time.Time{}
	}
	if nodeA.OwnerUserID == nodeB.OwnerUserID {
		return true, now.Add(30 * time.Second), time.Time{}
	}

	var ownerB UserModel
	if err := s.db.First(&ownerB, "id = ?", nodeB.OwnerUserID).Error; err != nil || ownerB.Disabled {
		return false, time.Time{}, time.Time{}
	}

	var grants []ShareGrantModel
	err := s.db.Where(
		"revoked_at IS NULL AND ((node_id = ? AND grantee_user_id = ?) OR (node_id = ? AND grantee_user_id = ?))",
		nodeA.ID, nodeB.OwnerUserID,
		nodeB.ID, nodeA.OwnerUserID,
	).Find(&grants).Error
	if err != nil || len(grants) == 0 {
		return false, time.Time{}, time.Time{}
	}

	for _, g := range grants {
		if !g.IsActive(now) {
			continue
		}
		var sc ShareCodeModel
		scLoaded := false
		if err := s.db.First(&sc, "id = ?", g.ShareCodeID).Error; err == nil {
			scLoaded = true
			if sc.RevokedAt != nil {
				continue
			}
			if sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt) {
				continue
			}
		}
		until := now.Add(30 * time.Second)
		var hardLimit time.Time
		if g.ExpiresAt != nil {
			hardLimit = *g.ExpiresAt
			if g.ExpiresAt.Before(until) {
				until = *g.ExpiresAt
			}
		}
		if scLoaded && sc.ExpiresAt != nil {
			if hardLimit.IsZero() || sc.ExpiresAt.Before(hardLimit) {
				hardLimit = *sc.ExpiresAt
			}
			if sc.ExpiresAt.Before(until) {
				until = *sc.ExpiresAt
			}
		}
		return true, until, hardLimit
	}
	return false, time.Time{}, time.Time{}
}

func applyGrantHostSSHProjection(info *proto.NodeInfo, target *NodeModel, g *ShareGrantModel) {
	targetPort := target.EffectiveHostSSHPort()
	portMatches := g.HostSSHPort == 0 || g.HostSSHPort == targetPort
	effective := target.AllowHostSSH && g.AllowHostSSH && portMatches
	info.AllowHostSSH = effective
	if effective {
		info.HostSSHPort = targetPort
		info.HostSSHUser = proto.SanitizeHostSSHUser(target.HostSSHUser)
	} else {
		info.HostSSHPort = 0
		info.HostSSHUser = ""
	}
	allowFwd, fwdPorts := proto.IntersectLocalForwardPorts(
		target.AllowLocalForwards,
		target.LocalForwardPorts(),
		g.AllowLocalForwards,
		g.LocalForwardPorts(),
	)
	info.AllowLocalForwards = allowFwd
	info.LocalForwardPorts = fwdPorts
}

func (s *Server) buildPeerNodeInfoForViewer(target *NodeModel, ownerUsername, viewerUserID string, now time.Time) proto.NodeInfo {
	info := target.ToProto(ownerUsername, s.signal.IsOnline(target.ID))
	if target.OwnerUserID == viewerUserID {
		return info
	}
	var grants []ShareGrantModel
	_ = s.db.Where("node_id = ? AND grantee_user_id = ? AND revoked_at IS NULL", target.ID, viewerUserID).
		Order("created_at DESC").Find(&grants).Error
	for i := range grants {
		g := &grants[i]
		if !g.IsActive(now) {
			continue
		}
		var sc ShareCodeModel
		if err := s.db.First(&sc, "id = ?", g.ShareCodeID).Error; err == nil {
			if sc.RevokedAt != nil || (sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt)) {
				continue
			}
		}
		pks := s.getUserNodePubKeys(viewerUserID)
		ticket, _ := s.signGrantTicketForGrant(g, pks, now)
		sp := g.SubnetPolicy()
		info.IsSharedWithMe = true
		info.GrantID = g.ID
		info.GrantTicket = ticket
		info.AllowHostMetrics = g.AllowHostMetrics
		info.AllowHostPTY = g.AllowHostPTY
		applyGrantHostSSHProjection(&info, target, g)
		info.SubnetPolicy = sp
		info.ActAsConnector = sp.Mode != "" && sp.Mode != proto.SubnetNone
		return info
	}
	return info
}

func (s *Server) buildAuthorizedNodesForUser(userID string, excludeNodeID string, includePendingOwn bool) []proto.NodeInfo {
	now := time.Now().UTC()
	out := make([]proto.NodeInfo, 0)

	var selfUser UserModel
	if err := s.db.First(&selfUser, "id = ?", userID).Error; err != nil || selfUser.Disabled {
		return out
	}

	var ownNodes []NodeModel
	_ = s.db.Where("owner_user_id = ?", userID).Order("created_at ASC").Find(&ownNodes).Error
	for i := range ownNodes {
		n := &ownNodes[i]
		if n.ID == excludeNodeID {
			continue
		}
		if !includePendingOwn && n.PendingApproval {
			continue
		}
		out = append(out, n.ToProto(selfUser.Username, s.signal.IsOnline(n.ID)))
	}

	var grants []ShareGrantModel
	_ = s.db.Where("grantee_user_id = ? AND revoked_at IS NULL", userID).
		Order("created_at DESC").Find(&grants).Error
	if len(grants) == 0 {
		return out
	}

	granteePubKeys := s.getUserNodePubKeys(userID)
	seenNodes := make(map[string]struct{})
	for _, n := range ownNodes {
		seenNodes[n.ID] = struct{}{}
	}
	if excludeNodeID != "" {
		seenNodes[excludeNodeID] = struct{}{}
	}

	ownerCache := make(map[string]UserModel)
	for i := range grants {
		g := &grants[i]
		if !g.IsActive(now) {
			continue
		}
		if _, dup := seenNodes[g.NodeID]; dup {
			continue
		}

		var sc ShareCodeModel
		if err := s.db.First(&sc, "id = ?", g.ShareCodeID).Error; err == nil {
			if sc.RevokedAt != nil || (sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt)) {
				continue
			}
		}

		var targetNode NodeModel
		if err := s.db.First(&targetNode, "id = ?", g.NodeID).Error; err != nil || targetNode.PendingApproval {
			continue
		}

		owner, cached := ownerCache[targetNode.OwnerUserID]
		if !cached {
			if err := s.db.First(&owner, "id = ?", targetNode.OwnerUserID).Error; err != nil {
				continue
			}
			ownerCache[targetNode.OwnerUserID] = owner
		}
		if owner.Disabled {
			continue
		}

		ticket, err := s.signGrantTicketForGrant(g, granteePubKeys, now)
		if err != nil {
			continue
		}

		info := targetNode.ToProto(owner.Username, s.signal.IsOnline(targetNode.ID))
		sp := g.SubnetPolicy()
		info.IsSharedWithMe = true
		info.GrantID = g.ID
		info.GrantTicket = ticket
		info.AllowHostMetrics = g.AllowHostMetrics
		info.AllowHostPTY = g.AllowHostPTY
		applyGrantHostSSHProjection(&info, &targetNode, g)
		info.SubnetPolicy = sp
		info.ActAsConnector = sp.Mode != "" && sp.Mode != proto.SubnetNone

		seenNodes[g.NodeID] = struct{}{}
		out = append(out, info)
	}

	return out
}

func (s *Server) effectiveRequireNodeApproval(user *UserModel) bool {
	if s.cfg.RequireNodeApproval {
		return true
	}
	return user != nil && user.RequireNodeApproval
}

func (s *Server) buildRevocationsForNode(nodeID string, now time.Time) ([]proto.RevocationRecord, []proto.RevocationRecord) {
	if strings.TrimSpace(nodeID) == "" {
		return nil, nil
	}
	const maxSnapshotRevocations = 1024
	nowUTC := now.UTC()
	nowUnix := nowUTC.Unix()
	cutoff := nowUTC.Add(-(proto.MaxGrantTicketTTL + proto.GrantTicketRevocationSkew))
	minExpiresAt := nowUTC.Add(-proto.GrantTicketRevocationSkew)

	var revokedGrantRows []ShareGrantModel
	if err := s.db.Select("id, revoked_at, expires_at").
		Where("node_id = ? AND revoked_at IS NOT NULL AND revoked_at >= ? AND (expires_at IS NULL OR expires_at >= ?)", nodeID, cutoff, minExpiresAt).
		Order("revoked_at DESC").
		Limit(maxSnapshotRevocations).
		Find(&revokedGrantRows).Error; err != nil {
		log.Printf("server: warning: query revoked grants for node %s: %v", nodeID, err)
	}
	var grants []proto.RevocationRecord
	for _, g := range revokedGrantRows {
		if g.RevokedAt == nil || strings.TrimSpace(g.ID) == "" {
			continue
		}
		expUnix := proto.RevocationExpiryUnix(*g.RevokedAt, g.ExpiresAt)
		if expUnix > 0 && nowUnix > expUnix {
			continue
		}
		grants = append(grants, proto.RevocationRecord{
			ID:        g.ID,
			ExpiresAt: expUnix,
		})
	}

	var revokedShareRows []ShareCodeModel
	if err := s.db.Select("id, revoked_at, expires_at").
		Where("node_id = ? AND revoked_at IS NOT NULL AND revoked_at >= ? AND (expires_at IS NULL OR expires_at >= ?)", nodeID, cutoff, minExpiresAt).
		Order("revoked_at DESC").
		Limit(maxSnapshotRevocations).
		Find(&revokedShareRows).Error; err != nil {
		log.Printf("server: warning: query revoked shares for node %s: %v", nodeID, err)
	}
	var shares []proto.RevocationRecord
	for _, sc := range revokedShareRows {
		if sc.RevokedAt == nil || strings.TrimSpace(sc.ID) == "" {
			continue
		}
		expUnix := proto.RevocationExpiryUnix(*sc.RevokedAt, sc.ExpiresAt)
		if expUnix > 0 && nowUnix > expUnix {
			continue
		}
		shares = append(shares, proto.RevocationRecord{
			ID:        sc.ID,
			ExpiresAt: expUnix,
		})
	}

	return grants, shares
}

func (s *Server) buildPeersSnapshotEnvelope(nodeID, ownerUserID string, pendingApproval bool, now time.Time) proto.SignalEnvelope {
	peers := []proto.NodeInfo{}
	var udpRelayPort int
	var udpRelayToken string
	var relayRegions []proto.RelayRegion
	revokedGrants, revokedShares := s.buildRevocationsForNode(nodeID, now)
	if !pendingApproval {
		peers = s.buildAuthorizedNodesForUser(ownerUserID, nodeID, false)
		relayRegions = s.EffectiveRelayRegions()
		udpRelayPort = s.UDPRelayPort()
		if udpRelayPort == 0 && len(relayRegions) > 0 {
			udpRelayPort = relayRegions[0].UDPRelayPort
		}
		if udpRelayPort > 0 || len(relayRegions) > 0 {
			udpRelayToken = s.IssueUDPRelayToken(nodeID, now)
		}
	}
	return proto.SignalEnvelope{
		Type:          "peers_snapshot",
		ToNodeID:      nodeID,
		Peers:         peers,
		RevokedGrants: revokedGrants,
		RevokedShares: revokedShares,
		UDPRelayPort:  udpRelayPort,
		UDPRelayToken: udpRelayToken,
		RelayRegions:  relayRegions,
		Timestamp:     now.Unix(),
	}
}

func (s *Server) broadcastOwnerPeersSnapshot(ownerUserID string) {
	if strings.TrimSpace(ownerUserID) == "" || s.signal == nil {
		return
	}
	now := time.Now().UTC()
	var ownerNodes []NodeModel
	_ = s.db.Where("owner_user_id = ? AND pending_approval = ?", ownerUserID, false).Find(&ownerNodes).Error
	for i := range ownerNodes {
		peerID := ownerNodes[i].ID
		if !s.signal.IsOnline(peerID) {
			continue
		}
		s.signal.SendToNode(peerID, s.buildPeersSnapshotEnvelope(peerID, ownerUserID, false, now))
	}
}

func (s *Server) broadcastPeerUpdate(nodeID string) {
	now := time.Now().UTC()
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		return
	}
	var owner UserModel
	if err := s.db.First(&owner, "id = ?", node.OwnerUserID).Error; err != nil || owner.Disabled {
		return
	}

	ownerView := node.ToProto(owner.Username, s.signal.IsOnline(node.ID))

	// 1. Same-owner online nodes (only push peer directory updates to approved sibling nodes)
	var siblingNodes []NodeModel
	_ = s.db.Where("owner_user_id = ? AND id <> ? AND pending_approval = ?", node.OwnerUserID, node.ID, false).Find(&siblingNodes).Error
	for i := range siblingNodes {
		peerID := siblingNodes[i].ID
		if !s.signal.IsOnline(peerID) {
			continue
		}
		viewCopy := ownerView
		s.signal.SendToNode(peerID, proto.SignalEnvelope{
			Type:        "peer_update",
			FromNodeID:  node.ID,
			ToNodeID:    peerID,
			NATType:     viewCopy.NATType,
			HomeRelayID: viewCopy.HomeRelayID,
			Endpoints:   viewCopy.Endpoints,
			LANSubnets:  viewCopy.LANSubnets,
			Node:        &viewCopy,
			Timestamp:   now.Unix(),
		})
	}

	// 2. Grantee online nodes with active grants to this node
	var grants []ShareGrantModel
	_ = s.db.Where("node_id = ? AND revoked_at IS NULL", node.ID).Order("created_at DESC").Find(&grants).Error
	notifiedGrantees := make(map[string]struct{})
	for i := range grants {
		g := &grants[i]
		if !g.IsActive(now) {
			continue
		}
		if _, done := notifiedGrantees[g.GranteeUserID]; done {
			continue
		}
		var sc ShareCodeModel
		if err := s.db.First(&sc, "id = ?", g.ShareCodeID).Error; err == nil {
			if sc.RevokedAt != nil || (sc.ExpiresAt != nil && !now.Before(*sc.ExpiresAt)) {
				continue
			}
		}
		notifiedGrantees[g.GranteeUserID] = struct{}{}

		var granteeNodes []NodeModel
		_ = s.db.Where("owner_user_id = ?", g.GranteeUserID).Find(&granteeNodes).Error
		if len(granteeNodes) == 0 {
			continue
		}
		pks := s.getUserNodePubKeys(g.GranteeUserID)
		ticket, err := s.signGrantTicketForGrant(g, pks, now)
		if err != nil {
			continue
		}
		sp := g.SubnetPolicy()
		granteeView := ownerView
		granteeView.IsSharedWithMe = true
		granteeView.GrantID = g.ID
		granteeView.GrantTicket = ticket
		granteeView.AllowHostMetrics = g.AllowHostMetrics
		granteeView.AllowHostPTY = g.AllowHostPTY
		applyGrantHostSSHProjection(&granteeView, &node, g)
		granteeView.SubnetPolicy = sp
		granteeView.ActAsConnector = sp.Mode != "" && sp.Mode != proto.SubnetNone

		for j := range granteeNodes {
			gnID := granteeNodes[j].ID
			if !s.signal.IsOnline(gnID) {
				continue
			}
			vc := granteeView
			s.signal.SendToNode(gnID, proto.SignalEnvelope{
				Type:        "peer_update",
				FromNodeID:  node.ID,
				ToNodeID:    gnID,
				NATType:     vc.NATType,
				HomeRelayID: vc.HomeRelayID,
				Endpoints:   vc.Endpoints,
				LANSubnets:  vc.LANSubnets,
				Node:        &vc,
				Timestamp:   now.Unix(),
			})
		}
	}
}
